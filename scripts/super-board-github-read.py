#!/usr/bin/env python3
"""Bounded, read-only GitHub evidence. Exit 79 stops this repository's board run.

A logical read gets three total attempts. Success resets its own sequence; other
reads cannot reset it. Permanent query/auth errors stop on the first attempt.
The halt file is shared through the main checkout, including linked worktrees.
Only an explicit new run clears it with --resume after preserving the old reason.
Mutations never enter this retry helper. For the agent-facing kinds in FORMS, a
payload that fails its shape on every attempt is the caller's malformed read, not
an outage: that call exits 64 with the valid form and the run keeps going. Scripts
whose commands are fixed set SB_GITHUB_READ_STRICT=1 to keep halting on it.

Fork F3: the same holds, for any kind, for an unknown JSON field, a 404 or an
unresolvable PR/issue number, gh's refusal to print escape codes, `--slurp` with
`--jq`, and literal {owner}/{repo} inside a GraphQL query string. Auth,
permission, rate-limit and timeout failures still halt; STRICT halts on all of
them. A `pr diff` read allows escape sequences, and a metadata read pages a file
list over 100 from REST. A `pr diff` GitHub refuses as too big (HTTP 406) is built from
local git instead (the PR head against its merge base with the base branch) and validated
the same way; any other diff failure behaves as before (keystone #1524).

Fork F12 (keystone #808): a lane passes `--card <N>` on its reads and checks. A read that
fails for a lane-only cause (timeouts, server errors, a bad query, incomplete
evidence) writes `github-halt-card-<N>.json` beside the shared marker and exits 77:
that card stops, `--check --card <M>` for any other card still exits 0, and the
planner flags the card. Auth, permission and rate-limit failures, `--halt`, and any
SB_GITHUB_READ_STRICT=1 caller still write the board-wide marker and exit 79.
`--resume --card <N>` rechecks that card's failed read and archives only its marker;
`--card-halts` prints the live card markers as {"<N>": record}.
`--card <N> --prompt` prints the card-scope rule every lane prompt carries (fork F13, keystone #1003).

Fork F17 (keystone #1245): run from a folder that is not a git checkout (a lane's
temp folder), the helper falls back to the checkout it lives in, the real path behind
`.claude/bin/`. gh runs there and the halt markers land there, so the planner and
every other lane see them. gh refusing for lack of a repository fails that one call
(exit 64): retrying cannot fix where the helper was run from.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time

HALTED = 79
CARD_HALTED = 77
# The one card-scope rule for lane prompts (fork F13, keystone #1003). The legacy claude-p runner and
# the Codex lane print it with --prompt. The Workflow runtime cannot run a script,
# so super-board-wave.js CARD_READS repeats it; tests/test_lane_prompts.py keeps them equal.
CARD_SCOPE = ('Card scope: add --card {card} (before --kind) to every super-board-github-read.py read and --check '
              'for this card. Exit {card_halted} (from the helper or the merge gate) means only card #{card} halted: '
              'make no more GitHub calls for it, preserve worktree/card/approval/claims, and report status=failed '
              'with detail beginning "card-halt:" (never halted); the run continues. Exit {halted} still halts the run.')


class ReadHalted(Exception):
    pass


class CardHalted(ReadHalted):
    """One card's reads stopped; the board keeps running."""


class GitHubErrors(ValueError):
    """GitHub's own error payload: an outage, never the caller's shape."""


# Valid read per --kind, quoted back when a payload fails its shape.
FORMS = {
    'issue': 'issue view <N> --json number,title,body',
    'comments': 'api repos/{owner}/{repo}/issues/<N>/comments --paginate --slurp',
    'json': '<gh args> (JSON output; no --jq that prints a plain string)',
    'head': 'pr view <N> --json headRefName,headRefOid --jq \'"\\(.headRefName) \\(.headRefOid)"\'',
    'body': 'pr view <N> --json body,headRefOid',
    'metadata': 'pr view <N> --json files,labels,body,additions,deletions,changedFiles',
    # A lane that reads metadata, pushes, then reads the diff races its own head.
    'diff': ('pr diff <N> --repo <owner/repo>, with --meta <file> (before the --) from --kind metadata -- '
             'pr view <N> --json files,labels,body,additions,deletions,changedFiles > <file> taken right before; '
             'if you pushed in between, re-take the metadata'),
    'state': 'issue view <N> --json state --jq .state',
    'merge-state': 'pr view <N> --json state,headRefOid,mergeCommit',
    'checks': 'pr view <N> --json headRefOid,statusCheckRollup',
    'prs-open': 'pr list --state open --json number,title,body,url,headRefName,files',
    'prs-merged': 'pr list --state merged --json number,title,body,url',
    'issues-closed': 'issue list --state closed --json number,title,body,stateReason',
    'issues': ('api graphql --paginate --slurp -f query=\'query($owner:String!,$repo:String!,$endCursor:String){ '
               'repository(owner:$owner,name:$repo){ issues(states:OPEN,first:100,after:$endCursor){ '
               'pageInfo{ hasNextPage endCursor } nodes{ number title body state labels(first:30){ nodes{ name } } '
               'comments(last:8){ nodes{ body } } } } } }\' -F owner=<owner> -F repo=<repo> '
               '(see .claude/bin/super-board-deps.sh; not issue list)'),
}


def checkout_root(path):
    """The top of the git checkout holding path, or None."""
    try:
        result = subprocess.run(['git', 'rev-parse', '--show-toplevel'], capture_output=True,
                                text=True, timeout=5, cwd=path)
    except (OSError, subprocess.SubprocessError):
        return None
    return Path(result.stdout.strip()) if result.returncode == 0 and result.stdout.strip() else None


def repo_path():
    """SB_REPO_PATH or the working folder; outside a checkout, the checkout this script lives in."""
    start = Path(os.environ.get('SB_REPO_PATH') or Path.cwd())
    if checkout_root(start):
        return start
    return checkout_root(Path(__file__).resolve().parent) or start


def halt_path():
    override = os.environ.get('SB_GITHUB_HALT_FILE')
    if override:
        return Path(override)
    cwd = repo_path()
    result = subprocess.run(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'],
                            capture_output=True, text=True, timeout=5, cwd=cwd)
    if result.returncode != 0:
        return cwd / '.claude/super-board/github-halt.json'
    # One repo, every worktree: <main checkout>/.claude/super-board/ when the common
    # dir is <root>/.git; a submodule's (.git/modules/<path>) is not, so keep it inside.
    common = Path(result.stdout.strip())
    state = common.parent / '.claude/super-board' if common.name == '.git' else common / 'super-board'
    return state / 'github-halt.json'


def card_halt_path(card):
    return halt_path().parent / f'github-halt-card-{card}.json'


CARD_MARKER = re.compile(r'github-halt-card-([1-9][0-9]*)\.json')


def card_halts():
    """Live card markers only; archived ones carry a timestamp suffix and never match."""
    folder = halt_path().parent
    if not folder.is_dir():
        return {}
    return {match[1]: json.loads(entry.read_text()) for entry in sorted(folder.iterdir())
            if (match := CARD_MARKER.fullmatch(entry.name))}


def check_halt(card=None):
    if halt_path().exists():
        raise ReadHalted('GitHub reads are halted; inspect the saved reason and explicitly restart the run')
    if card is not None and card_halt_path(card).exists():
        raise CardHalted(f'GitHub reads for card #{card} are halted; this card stops, the run continues. '
                         f'Fix the read, then --resume --card {card}')


def halt(reason, attempts, operation=None, card=None, board=True):
    """Board-wide unless a lenient lane read for one card failed for a lane-only cause."""
    scoped = card is not None and not board and lenient()
    path = card_halt_path(card) if scoped else halt_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    # Exclusive creation keeps the first failure's evidence when workers trip together.
    try:
        with path.open('x') as stream:
            json.dump({'reason': reason, 'attempts': attempts, 'at': int(time.time()), 'operation': operation,
                       **({'card': card} if scoped else {})}, stream)
    except FileExistsError:
        pass
    raise (CardHalted if scoped else ReadHalted)(reason)


PLACED_QUERY = ('query($url:URI!){resource(url:$url){... on Issue{projectItems(first:100){nodes{id project{id} '
                'fieldValueByName(name:"Status"){... on ProjectV2ItemFieldSingleSelectValue{name}}}}}}}')


def placement_operation(url, project_id):
    """The read-only check a Placement halt records: --resume replays it, so the halt clears
    only once the issue is on this project with a Status. --resume never repairs placement."""
    return {'args': ['api', 'graphql', '-f', f'url={url}', '-f', f'query={PLACED_QUERY}'],
            'kind': 'placed', 'meta': {'project_id': project_id}}


def read_only(args):
    if len(args) < 2:
        return False
    if args[0] in ('pr', 'issue', 'project', 'repo'):
        return args[1] in ('view', 'list', 'diff', 'checks', 'item-list', 'field-list')
    if args[0] != 'api':
        return False
    if any(a == '--input' or a.startswith('--input=') for a in args):
        return False
    if 'graphql' in args:
        # GraphQL queries use POST, but only a literal query may be retried.
        queries = [arg[6:] for arg in args if arg.startswith('query=')]
        return (len(queries) == 1 and re.match(r'\s*query\b', queries[0]) is not None
                and re.search(r'\b(?:mutation|subscription)\b', queries[0]) is None
                and not any(a.startswith('operationName=') for a in args))
    for i, arg in enumerate(args):
        if arg in ('-X', '--method') and (i + 1 == len(args) or args[i + 1] != 'GET'):
            return False
        if arg.startswith('-X') and arg not in ('-X', '-XGET'):
            return False
        if arg.startswith(('-f', '-F')):
            return False
        if arg.startswith('--method=') and arg != '--method=GET':
            return False
        if arg in ('-f', '-F', '--field', '--raw-field', '--input') or arg.startswith(('--field=', '--raw-field=', '--input=')):
            return False
    return True


def rate_limited(text):
    return re.search(r'rate limit|secondary rate|HTTP 429', text, re.I) is not None


def access_error(text):
    """Every lane fails the same way on these, so they always halt the board."""
    return re.search(r'HTTP 40[13]|Bad credentials|requires authentication|Resource not accessible|'
                     r'missing required scopes', text, re.I) is not None


def permanent_error(text):
    if rate_limited(text):
        return False
    return re.search(r'Cannot query field|Unknown (?:argument|type)|Syntax Error|Parse error on|'
                     r'GRAPHQL_VALIDATION_FAILED|undefinedField|variableRequiresValidType|'
                     r'HTTP 40[134]|Bad credentials|requires authentication|Resource not accessible|'
                     r'Could not resolve to (?:a|an) |missing required scopes', text, re.I) is not None


def lenient():
    """Agent reads fail per call; scripts with fixed commands set SB_GITHUB_READ_STRICT=1 to halt."""
    return not os.environ.get('SB_GITHUB_READ_STRICT')


def valid_form(kind):
    return FORMS.get(kind, '<gh args> whose output matches this --kind')


GRAPHQL_FORM = ("api graphql -F owner='{owner}' -F name='{repo}' -f query='query($owner:String!,$name:String!)"
                "{repository(owner:$owner,name:$name){...}}' (gh fills {owner}/{repo} in -F values, never inside the query text)")


def slurp_with_formatter(args):
    """gh rejects `--slurp` with `--jq`/`--template` before any request: a caller bug, never an outage."""
    if '--slurp' not in args:
        return False
    return any(a in ('--jq', '-q', '--template', '-t') or a.startswith(('--jq=', '--template='))
               for a in args)


def literal_placeholders(args):
    queries = [arg[6:] for arg in args if arg.startswith('query=')] if 'graphql' in args else []
    return any(re.search(r'\{(?:owner|repo|branch)\}', q) for q in queries)


UNKNOWN_FIELD = 'Unknown JSON field'


NO_REPO = re.compile(r'not a git repository|no git remotes found|none of the git remotes configured')


def soft_failure(stderr, diagnostic, kind):
    """The message for a failed read that is the caller's answer, not an outage; None otherwise."""
    if UNKNOWN_FIELD in stderr:
        return f'{stderr.strip()[:1500]}\nThis call failed, the run continues. Valid form: --kind {kind} -- {valid_form(kind)}'
    if re.search(r'HTTP 404|Could not resolve to (?:a|an) \w+ with the number of', diagnostic):
        return (f'{diagnostic.strip()[:1500]}\nNot found: this call failed, the run continues. '
                'Check the number is a PR (pr view) or an issue (issue view).')
    if 'terminal escape sequences' in stderr:
        return (f'{stderr.strip()[:500]}\nThis call failed, the run continues. Plain-text output (job logs) '
                'is not JSON evidence: read it with plain gh outside this helper.')
    if NO_REPO.search(stderr):
        return (f'{stderr.strip()[:500]}\nThis call failed, the run continues. gh could not tell which '
                'repository to read: run the helper from a checkout, or pass --repo <owner/repo>.')
    return None


def repo_flag(args):
    for i, arg in enumerate(args):
        if arg in ('--repo', '-R') and i + 1 < len(args):
            return args[i + 1]
        if arg.startswith('--repo='):
            return arg[len('--repo='):]
    return '{owner}/{repo}'


def complete_pr_files(args, text, recovering=False, card=None):
    """`gh pr view --json files` stops at 100 files; page the rest from REST (pulls/<N>/files).

    The paging call is a read like any other: same halt check, retries and halt.
    """
    if args[:2] != ['pr', 'view'] or len(args) < 3:
        return text
    try:
        value = json.loads(text)
    except ValueError:
        return text
    if (not isinstance(value, dict) or not isinstance(value.get('files'), list)
            or type(value.get('changedFiles')) is not int or value['changedFiles'] <= len(value['files'])):
        return text
    match = re.fullmatch(r'#?([1-9][0-9]*)|https://[^/]+/[^/]+/[^/]+/pull/([1-9][0-9]*)/?', args[2])
    if match is None:
        return text
    _, pages = read(['api', f'repos/{repo_flag(args)}/pulls/{match[1] or match[2]}/files?per_page=100',
                     '--paginate', '--slurp'], kind='array', recovering=recovering, card=card)
    value['files'] = [{'path': f['filename'], 'additions': f['additions'], 'deletions': f['deletions']}
                      for page in pages for f in page]
    return json.dumps(value)


def require(condition, why):
    if not condition:
        raise ValueError(why)


def no_errors(value):
    pages = value if isinstance(value, list) else [value]
    if any(isinstance(p, dict) and p.get('errors') for p in pages):
        raise GitHubErrors('GraphQL returned errors with incomplete data')


def validate(text, kind, meta=None):
    if kind == 'scalar':
        require(bool(text.strip()), 'required value missing')
        return text
    if kind == 'issue-number':
        require(not text.strip() or re.fullmatch(r'[1-9][0-9]*', text.strip()), 'invalid issue lookup result')
        return text
    if kind == 'head':
        require(re.fullmatch(r'\S+ [0-9a-f]{40}\s*', text) is not None, 'missing PR branch or full head')
        return text
    if kind == 'state':
        require(text.strip() in ('OPEN', 'CLOSED'), 'missing issue state')
        return text
    if kind == 'diff':
        require(isinstance(meta, dict), 'diff metadata missing')
        files = meta['files']
        if not files:
            require(not text.strip() and meta['additions'] == meta['deletions'] == 0, 'diff and file list disagree')
            return text
        # Split on \n only: splitlines() also breaks on VT, FF, U+2028 and friends,
        # which can sit inside a changed line and look like missing hunk data.
        lines = text.split('\n')
        require(sum(line.startswith('diff --git ') for line in lines) == len(files), 'diff file list incomplete')
        added = removed = 0
        old_left = new_left = 0
        for line in lines:
            if line.startswith('@@ '):
                require(old_left == new_left == 0, 'diff hunk truncated')
                hunk = re.match(r'@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@', line)
                require(hunk is not None, 'diff hunk malformed')
                old_left = int(hunk[2] or 1)
                new_left = int(hunk[4] or 1)
            elif old_left or new_left:
                if line.startswith('\\ No newline'):
                    continue
                require(bool(line) and line[0] in ' +-', 'diff hunk data missing')
                if line[0] != '+': old_left -= 1
                if line[0] != '-': new_left -= 1
                if line[0] == '+': added += 1
                if line[0] == '-': removed += 1
                require(old_left >= 0 and new_left >= 0, 'diff hunk length disagrees')
            elif line and not line.startswith(('diff --git ', 'index ', '--- ', '+++ ',
                    'new file mode ', 'deleted file mode ', 'old mode ', 'new mode ',
                    'similarity index ', 'dissimilarity index ', 'rename from ', 'rename to ',
                    'copy from ', 'copy to ', 'Binary files ', '\\ No newline')):
                raise ValueError('unexpected content outside diff hunks')
        require(old_left == new_left == 0, 'diff hunk truncated')
        require(added == meta['additions'] and removed == meta['deletions'], 'diff line counts incomplete')
        return text
    value = json.loads(text)
    no_errors(value)
    if kind == 'metadata':
        require(isinstance(value, dict), 'PR metadata is not an object')
        require(isinstance(value.get('files'), list) and isinstance(value.get('labels'), list)
                and isinstance(value.get('body'), str), 'PR policy fields missing')
        require(all(type(value.get(k)) is int and value[k] >= 0 for k in ('additions', 'deletions', 'changedFiles')), 'PR counts missing')
        require(value['changedFiles'] == len(value['files']), 'PR file list truncated')
        require(all(isinstance(f, dict) and isinstance(f.get('path'), str) and f['path'] for f in value['files']), 'PR paths missing')
        require(all(isinstance(l, dict) and isinstance(l.get('name'), str) for l in value['labels']), 'PR labels missing')
    elif kind == 'items':
        require(isinstance(value, dict) and isinstance(value.get('items'), list), 'board items missing')
        require(type(value.get('totalCount')) is int and value['totalCount'] == len(value['items']), 'board item list incomplete')
        require(all(isinstance(i, dict) and isinstance(i.get('id'), str) and i['id'] and isinstance(i.get('content'), dict) for i in value['items']), 'board item data missing')
        for item in value['items']:
            content = item['content']
            require(content.get('type') in ('Issue', 'PullRequest', 'DraftIssue') and isinstance(content.get('title'), str), 'board content identity missing')
            if content['type'] != 'DraftIssue':
                require(type(content.get('number')) is int and content['number'] > 0, 'board issue number missing')
    elif kind == 'issues':
        require(isinstance(value, list) and bool(value), 'dependency pages missing')
        seen = set()
        for index, page in enumerate(value):
            connection = page['data']['repository']['issues']
            nodes, info = connection['nodes'], connection['pageInfo']
            require(isinstance(nodes, list) and type(info['hasNextPage']) is bool, 'dependency page malformed')
            require(info['hasNextPage'] == (index < len(value) - 1), 'dependency pagination incomplete')
            if info['hasNextPage']:
                require(isinstance(info.get('endCursor'), str) and info['endCursor'] and info['endCursor'] not in seen, 'dependency cursor repeated or missing')
                seen.add(info['endCursor'])
            require(all(isinstance(n, dict) and type(n.get('number')) is int and isinstance(n.get('body'), str)
                        and isinstance(n.get('title'), str) and n.get('state') == 'OPEN'
                        and isinstance(n.get('comments', {}).get('nodes'), list)
                        and isinstance(n.get('labels', {}).get('nodes'), list) for n in nodes), 'dependency issue fields missing')
    elif kind == 'issue-history':
        require(isinstance(value, list) and bool(value), 'issue history pages missing')
        numbers, cursors, total = set(), set(), None
        for index, page in enumerate(value):
            connection = page['data']['repository']['issues']
            nodes, info, count = connection['nodes'], connection['pageInfo'], connection['totalCount']
            require(type(count) is int and count >= 0 and (total is None or total == count), 'issue count changed during pagination')
            total = count
            require(isinstance(nodes, list) and type(info['hasNextPage']) is bool, 'issue history page malformed')
            require(info['hasNextPage'] == (index < len(value) - 1), 'issue history pagination incomplete')
            if info['hasNextPage']:
                cursor = info.get('endCursor')
                require(isinstance(cursor, str) and cursor and cursor not in cursors, 'issue history cursor repeated/missing')
                cursors.add(cursor)
            for node in nodes:
                require(isinstance(node, dict) and type(node.get('number')) is int and node['number'] > 0
                        and node['number'] not in numbers and node.get('state') in ('OPEN', 'CLOSED')
                        and isinstance(node.get('body'), str), 'issue history fields missing/duplicate')
                numbers.add(node['number'])
        require(len(numbers) == total, 'issue history count incomplete')
    elif kind == 'quota':
        resources = value['resources']
        for bucket in ('graphql', 'core'):
            require(all(type(resources[bucket].get(k)) is int and resources[bucket][k] >= 0
                        for k in ('remaining', 'reset')), 'quota data missing')
    elif kind == 'projects':
        require(isinstance(value.get('projects'), list), 'project list missing')
    elif kind == 'project':
        require(isinstance(value, dict) and isinstance(value.get('id'), str) and value['id'], 'project ID missing')
    elif kind == 'fields':
        require(isinstance(value.get('fields'), list) and any(isinstance(f, dict) and f.get('name') == 'Status' and f.get('id') and isinstance(f.get('options'), list) for f in value['fields']), 'Status field missing')
        status = next(f for f in value['fields'] if f.get('name') == 'Status')
        require(all(isinstance(o, dict) and isinstance(o.get('id'), str) and o['id']
                    and isinstance(o.get('name'), str) and o['name'] for o in status['options']), 'Status option identity missing')
    elif kind == 'status-field':
        data = value['data']
        owner = data.get('user') or data.get('organization')
        field = owner['projectV2']['field']
        require(isinstance(field.get('id'), str) and field['id'] and isinstance(field.get('options'), list)
                and all(isinstance(o, dict) and o.get('id') and o.get('name') for o in field['options']), 'Status field missing')
    elif kind == 'permission':
        require(value.get('permission') in ('none', 'read', 'triage', 'write', 'maintain', 'admin'), 'collaborator permission missing')
    elif kind == 'comments':
        require(isinstance(value, list) and bool(value) and all(isinstance(p, list) for p in value), 'comment pages missing')
        require(all(isinstance(c, dict) and type(c.get('id')) is int and isinstance(c.get('body'), str)
                    and isinstance(c.get('user'), dict) and c.get('created_at') and c.get('updated_at')
                    for page in value for c in page), 'comment fields missing')
    elif kind == 'approval':
        require(isinstance(value, list) and bool(value), 'approval pages missing')
        heads = set()
        for i, page in enumerate(value):
            pr = page['data']['repository']['pullRequest']
            require(re.fullmatch(r'[0-9a-f]{40}', pr['headRefOid']) and pr['state'] in ('OPEN', 'CLOSED', 'MERGED'), 'PR identity missing')
            heads.add(pr['headRefOid'])
            links = pr['closingIssuesReferences']
            require(type(links['pageInfo']['hasNextPage']) is bool and links['pageInfo']['hasNextPage'] == (i < len(value) - 1), 'approval pagination incomplete')
            require(isinstance(links['nodes'], list), 'linked issues missing')
        require(len(heads) == 1, 'PR changed during approval read')
    elif kind == 'merge-state':
        require(value.get('state') in ('OPEN', 'CLOSED', 'MERGED') and re.fullmatch(r'[0-9a-f]{40}', value.get('headRefOid', '')), 'merge outcome unreadable')
        if value['state'] == 'MERGED':
            require(re.fullmatch(r'[0-9a-f]{40}', (value.get('mergeCommit') or {}).get('oid', '')), 'merged commit missing')
    elif kind == 'checks':
        require(re.fullmatch(r'[0-9a-f]{40}', value.get('headRefOid', '')) and isinstance(value.get('statusCheckRollup'), list), 'check rollup/head unreadable')
    elif kind == 'body':
        require(isinstance(value.get('body'), str) and re.fullmatch(r'[0-9a-f]{40}', value.get('headRefOid', '')), 'PR body/head missing')
    elif kind == 'dedupe':
        require(isinstance(value, list) and len(value) < 200, 'dedupe list missing or capped; fetch complete issue history before creating')
        require(all(isinstance(i, dict) and type(i.get('number')) is int and i['number'] > 0 and isinstance(i.get('body'), str) for i in value), 'dedupe issue fields missing')
    elif kind in ('prs-open', 'prs-merged', 'issues-closed', 'issue'):
        entries = [value] if kind == 'issue' else value
        require(isinstance(entries, list), 'required issue/PR list missing')
        for entry in entries:
            require(isinstance(entry, dict) and type(entry.get('number')) is int and entry['number'] > 0
                    and isinstance(entry.get('title'), str) and isinstance(entry.get('body'), str), 'issue/PR identity or body missing')
            if kind.startswith('prs-'):
                require(isinstance(entry.get('url'), str), 'PR URL missing')
            if kind == 'prs-open':
                require(isinstance(entry.get('headRefName'), str) and entry['headRefName'] and isinstance(entry.get('files'), list)
                        and all(isinstance(f, dict) and isinstance(f.get('path'), str) and f['path'] for f in entry['files']), 'open PR branch/files missing')
            if kind == 'issues-closed':
                require(entry.get('stateReason') in ('COMPLETED', 'NOT_PLANNED', 'REOPENED', None) and 'stateReason' in entry, 'closed issue reason missing')
    elif kind == 'object':
        require(isinstance(value, dict) and bool(value), 'required object missing')
    elif kind == 'placed':
        require(isinstance(meta, dict) and meta.get('project_id'), 'placed check needs meta project_id')
        nodes = ((((value.get('data') or {}).get('resource') or {}).get('projectItems') or {}).get('nodes')) or []
        status = [((n.get('fieldValueByName') or {}).get('name')) for n in nodes
                  if (n.get('project') or {}).get('id') == meta['project_id']]
        require(any(status), 'issue is not Placed: not on this project, or no Status')
    elif kind == 'array':
        require(isinstance(value, list), 'required list missing')
    return value


TOO_BIG = re.compile(r'HTTP 406')


def git(*args):
    """stdout of a git command run in the checkout; ValueError carries git's own complaint."""
    try:
        result = subprocess.run(['git', *args], capture_output=True, stdin=subprocess.DEVNULL, timeout=300, cwd=repo_path(),
                                env={**os.environ, 'GIT_TERMINAL_PROMPT': '0'})
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError(f'git {args[0]} could not run: {error}')
    if result.returncode:
        raise ValueError(f'git {args[0]} failed: {result.stderr.decode("utf-8", "replace").strip()[:300]}')
    return result.stdout.decode('utf-8', 'replace')


def remote_for(repo):
    """The local remote that fetches owner/name, else its GitHub URL; origin when no --repo."""
    if repo == '{owner}/{repo}':
        return 'origin'
    for line in git('remote', '-v').splitlines():
        name, url, use = (line.split() + ['', '', ''])[:3]
        if use == '(fetch)' and re.search(r'[/:]' + re.escape(repo) + r'(?:\.git)?/?$', url, re.I):
            return name
    return f'https://github.com/{repo}.git'


def local_pr_diff(args, recovering=False, card=None):
    """The diff `gh pr diff` would print, built from local git: GitHub refuses (HTTP 406) a diff
    too big for its endpoint. Same as GitHub's: the PR head against its merge base with the base
    branch. A head that moved since GitHub named it fails, never a diff of another head."""
    target = re.fullmatch(r'#?([1-9][0-9]*)|https://[^/]+/([^/]+/[^/]+)/pull/([1-9][0-9]*)/?', args[2] if len(args) > 2 else '')
    require(target is not None, 'pr diff needs a PR number for the local fallback')
    number = target[1] or target[3]
    repo = repo_flag(args)
    if repo == '{owner}/{repo}' and target[2]:
        repo = target[2]
    view = ['pr', 'view', number, '--json', 'baseRefName,headRefOid'] + (['--repo', repo] if repo != '{owner}/{repo}' else [])
    _, pr = read(view, 'object', recovering=recovering, card=card)
    base, head = pr['baseRefName'], pr['headRefOid']
    require(isinstance(base, str) and re.fullmatch(r'[0-9a-f]{40}', str(head)) is not None, 'PR base or head missing')
    refs = f'refs/super-board/diff/{number}/{os.getpid()}-{secrets.token_hex(4)}'
    try:
        git('fetch', '--no-tags', '--quiet', remote_for(repo),
            f'+refs/heads/{base}:{refs}/base', f'+refs/pull/{number}/head:{refs}/head')
        require(git('rev-parse', f'{refs}/head').strip() == head, 'PR head moved while building the local diff')
        return git('-c', 'core.quotePath=false', 'diff', '--no-color', '--no-ext-diff', '--no-textconv',
                   '--find-renames', '--src-prefix=a/', '--dst-prefix=b/', f'{refs}/base...{head}')
    finally:
        for side in ('base', 'head'):
            subprocess.run(['git', 'update-ref', '-d', f'{refs}/{side}'], capture_output=True, cwd=repo_path())


def read(args, kind='json', meta=None, recovering=False, card=None, halt_operation=None):
    if not read_only(args):
        raise ValueError('retry helper accepts read-only GitHub commands only')
    # A diff read with no meta is the caller's malformed read, not missing evidence:
    # fail this call (exit 64), never retry or halt.
    if kind == 'diff' and not isinstance(meta, dict):
        raise ValueError(f'--kind diff needs --meta; this call failed, the run continues. Valid form: first '
                         f'--kind metadata -- {FORMS["metadata"]} > <file>, then --kind diff --meta <file> -- pr diff <N>')
    if slurp_with_formatter(args):
        raise ValueError('gh does not support --slurp with --jq or --template; this call failed, the run continues. '
                         'Drop --jq and filter the slurped JSON afterwards')
    if lenient() and literal_placeholders(args):
        raise ValueError('{owner}/{repo} inside a GraphQL query string is sent literally; this call failed, '
                         f'the run continues. Valid form: {GRAPHQL_FORM}')
    if not recovering:
        check_halt(card)
    # A placement lookup that fails halts as a Placement halt, so --resume checks the outcome.
    operation = halt_operation or {'args': args, 'kind': kind, 'meta': meta}
    board = False  # some attempt failed for a cause every lane shares
    last = 'GitHub read failed'
    shape_only = True  # every attempt reached GitHub and got a payload of the wrong shape
    delay = float(os.environ.get('SB_GITHUB_RETRY_DELAY', '1'))
    for attempt in range(1, 4):
        if not recovering:
            check_halt(card)
        try:
            command = list(args)
            # gh refuses to pipe a diff whose committed logs hold terminal escape codes.
            if command[:2] == ['pr', 'diff'] and '--allow-escape-sequences' not in command:
                command.append('--allow-escape-sequences')
            result = subprocess.run(['gh', *command], capture_output=True, timeout=30, cwd=repo_path())
            # Decode by hand: text=True turns a lone \r inside a diff line into \n.
            result.stdout = result.stdout.decode('utf-8', 'replace')
            result.stderr = result.stderr.decode('utf-8', 'replace')
            diagnostic = result.stderr
            if result.returncode:
                diagnostic += result.stdout
            elif kind != 'diff':
                try:
                    payload = json.loads(result.stdout)
                    diagnostic += json.dumps([p.get('errors', []) for p in (payload if isinstance(payload, list) else [payload]) if isinstance(p, dict)])
                except ValueError:
                    pass
            if result.returncode and kind == 'diff' and command[:2] == ['pr', 'diff'] and TOO_BIG.search(result.stderr):
                try:
                    text = local_pr_diff(command, recovering, card)
                    validate(text, kind, meta)
                except (ValueError, KeyError, TypeError) as error:
                    halt(f'GitHub refused the diff as too big (HTTP 406) and the local git diff failed: {error}',
                         attempt, operation, card, board)
                print('[github-read] GitHub refused the diff as too big (HTTP 406); built it from local git',
                      file=sys.stderr)
                return text, text
            soft = soft_failure(result.stderr, diagnostic, kind) if result.returncode else None
            if soft and lenient():
                raise ValueError(soft)
            if soft and UNKNOWN_FIELD in result.stderr:
                halt('GitHub rejected a required read (unknown JSON field); fix it before restarting', attempt, operation)
            if permanent_error(diagnostic):
                halt('GitHub rejected a required read (query, authentication, or permission error); fix it before restarting',
                     attempt, operation, card, board=access_error(diagnostic))
            board = board or rate_limited(diagnostic) or access_error(diagnostic)
            if result.returncode:
                shape_only = False
                status = re.search(r'HTTP [0-9]{3}', result.stderr)
                last = 'GitHub required read failed' + (f' ({status[0]})' if status else '')
            else:
                try:
                    if kind == 'metadata':
                        result.stdout = complete_pr_files(command, result.stdout, recovering, card)
                    value = validate(result.stdout, kind, meta)
                    if not recovering:
                        check_halt(card)
                    return result.stdout, value
                except (ValueError, KeyError, TypeError, AttributeError, IndexError) as error:
                    last = f'GitHub required read returned incomplete evidence: {error}'
                    shape_only = shape_only and not isinstance(error, GitHubErrors)
        except (OSError, subprocess.SubprocessError):
            shape_only = False
            last = 'GitHub required read timed out or could not start'
        if attempt < 3:
            print(f'[github-read] {last}; retry {attempt + 1}/3', file=sys.stderr)
            time.sleep(max(0, delay) * attempt)
    if shape_only and kind in FORMS and not os.environ.get('SB_GITHUB_READ_STRICT'):
        raise ValueError(f'{last}; this call failed, the run continues. Valid form: --kind {kind} -- {FORMS[kind]}')
    halt(f'{last}; stopped after 3 failed attempts', 3, operation, card, board)


def hold_card(card, reason):
    """Mark one card as held by a human-only step. The first reason stays; `--resume --card`
    rechecks the quota (the operation saved here) and archives the marker."""
    path = card_halt_path(card)
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        with path.open('x') as stream:
            json.dump({'reason': reason, 'attempts': 0, 'at': int(time.time()), 'card': card,
                       'operation': {'args': ['api', 'rate_limit'], 'kind': 'quota'}}, stream)
    except FileExistsError:
        pass


def resume(path, command, kind, meta_file, card=None):
    """Recheck the saved failed read (or its correction), then archive the marker.

    A card's failed recheck keeps only that card's marker; it never halts the board.
    """
    if not path.exists():
        return
    record = json.loads(path.read_text())
    operation = record.get('operation')
    if not isinstance(operation, dict):
        raise ReadHalted('saved failure needs manual outcome reconciliation before restart')
    if command:
        if kind != operation['kind']:
            raise ValueError('replacement recovery read must validate the same evidence kind')
        meta = json.loads(Path(meta_file).read_text()) if meta_file else operation.get('meta')
        if kind == 'diff':
            validate(json.dumps(meta), 'metadata')
        read(command, kind, meta, recovering=True, card=card)
    else:
        read(operation['args'], operation['kind'], operation.get('meta'), recovering=True, card=card)
    read(['api', 'rate_limit'], 'quota', recovering=True, card=card)
    path.replace(path.with_name(f'{path.stem}-{time.time_ns()}.json'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--kind', choices=('json','scalar','issue-number','head','state','diff','metadata','items','issues','issue-history','quota','projects','project','fields','status-field','permission','comments','approval','merge-state','body','dedupe','prs-open','prs-merged','issues-closed','issue','object','array','checks','placed'))
    parser.add_argument('--issue-history', help='complete paginated all-state issue history for owner/name')
    parser.add_argument('--meta')
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--halt', help='record an unresolved mutation outcome and stop; never retry it')
    parser.add_argument('--resume', action='store_true')
    parser.add_argument('--placement', metavar='ISSUE_URL', help='with --halt or a read: halt as a Placement halt for this issue')
    parser.add_argument('--project-id', help='the project node id --placement checks')
    parser.add_argument('--card', type=int, help='issue this lane works; a lane-only read failure halts just this card')
    parser.add_argument('--card-halts', action='store_true', help='print live card markers as JSON')
    parser.add_argument('--hold-card', type=int, help='stop this card with --reason, as a card marker; --resume --card clears it')
    parser.add_argument('--reason', help='why --hold-card holds the card')
    parser.add_argument('--prompt', action='store_true', help='print the card-scope rule lane prompts carry for --card <N>')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ['--'] else args.command
    if args.card is not None and args.card < 1:
        parser.error('--card needs a positive issue number')
    if bool(args.placement) != bool(args.project_id):
        parser.error('--placement and --project-id go together')
    placement = placement_operation(args.placement, args.project_id) if args.placement else None
    if args.hold_card is not None:
        if args.hold_card < 1 or not args.reason:
            parser.error('--hold-card needs a positive issue number and --reason')
        hold_card(args.hold_card, args.reason)
        return 0
    if args.prompt:
        if args.card is None:
            parser.error('--prompt needs --card <N>')
        print(CARD_SCOPE.format(card=args.card, card_halted=CARD_HALTED, halted=HALTED))
        return 0
    try:
        if args.halt:
            halt(args.halt, 1, placement)
        if args.card_halts:
            print(json.dumps(card_halts()))
            return 0
        if args.resume:
            # --card clears only that card's marker; without it, only the board's.
            resume(card_halt_path(args.card) if args.card else halt_path(), command, args.kind, args.meta, args.card)
            return 0
        if args.check:
            check_halt(args.card)
            return 0
        if args.issue_history:
            require(re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', args.issue_history) is not None, 'issue history requires owner/name')
            owner, repo = args.issue_history.split('/')
            query = 'query($owner:String!,$repo:String!,$endCursor:String){repository(owner:$owner,name:$repo){issues(first:100,after:$endCursor,states:[OPEN,CLOSED]){totalCount pageInfo{hasNextPage endCursor} nodes{number state body}}}}'
            _, pages = read(['api','graphql','--paginate','--slurp','-f','query='+query,'-F','owner='+owner,'-F','repo='+repo], 'issue-history')
            print(json.dumps([n for page in pages for n in page['data']['repository']['issues']['nodes']]))
            return 0
        meta = json.loads(Path(args.meta).read_text()) if args.meta else None
        output, _ = read(command, args.kind or 'json', meta, card=args.card, halt_operation=placement)
        sys.stdout.write(output)
        return 0
    except CardHalted as error:
        print(f'[github-read] CARD HALT: {error}. Saved at {card_halt_path(args.card)}', file=sys.stderr)
        return CARD_HALTED
    except ReadHalted as error:
        print(f'[github-read] HALT: {error}. Saved at {halt_path()}', file=sys.stderr)
        return HALTED
    except (ValueError, OSError) as error:
        print(f'[github-read] {error}', file=sys.stderr)
        return 64


if __name__ == '__main__':
    sys.exit(main())
