export const meta = {
  name: 'super-board-wave',
  description: 'Drain one super-board wave: classify, then build → qa → review per card (lifecycles per run.md)',
  whenToUse: 'Launched by the super-board run-workflow backend with args from super-board-wave-plan.sh. Not for direct ad-hoc use.',
  phases: [
    { title: 'Pre-flight', detail: 'per Ready card: already done? in progress? file overlap? unclear? (run.md → Builder pre-flight)' },
    { title: 'Classify', detail: 'haiku router: kind (feature | bug | qa) + complexity per Ready card' },
    { title: 'Build', detail: 'Builder lifecycle (run.md): worktree, branch, draft PR' },
    { title: 'QA', detail: 'Tester lifecycle (run.md): test plan, evidence, screenshots' },
    { title: 'Review', detail: 'Reviewer lifecycle (run.md): gates, rerun tests, merge' },
  ],
}

// args = {
//   configPath: '.claude/super-board/configs/<slug>.json',
//   cards: [{ number, status, title, lane, labels }],  // output of super-board-wave-plan.sh
//     lane: 'build' | 'qa' | 'review' — a Ready card labelled `qa` has lane 'qa'
//     and skips the Builder; every other Ready card is built first (v3.0.0).
//   tier: 'low' | 'medium' | 'high' (optional, default 'medium'),  // run model ladder
//   operator: '<login>' (optional, fork F7) — who claimed this run; lanes write
//     @<login> wherever a template says @<operator>
//   host: '<name>', hostMode: 'multi' | 'takeover' (optional together, fork F9) —
//     the Host running this Board run. 'multi' = this run owns only cards
//     labelled host:<name>; 'takeover' = single-Host run that also owns unlabelled
//     cards. Absent = no Host, prompts unchanged.
//   adversarialReviewer: true | false (optional, fork F16) — the config's
//     adversarial_reviewer.enabled. true adds the Adversarial step (Gemini) to the
//     Review lane prompt; absent or false = prompts unchanged. A JSON boolean only.
//   adversarialBackend: 'agy-cli' | 't3' (optional, #45) — the config's
//     adversarial_reviewer.backend. 't3' (with adversarialReviewer: true) adds the
//     T3 child-task step after it; absent or 'agy-cli' = the CLI step alone.
//   adversarialCodex: true | false (optional, ADR-0008) — the config's
//     adversarial_reviewer.codex.enabled. true (with adversarialReviewer: true)
//     adds the Codex step: Codex as a second Adversarial reviewer. A JSON boolean only.
//   adversarialCodexBackend: 'codex-cli' | 't3' (optional, ADR-0008) — the config's
//     adversarial_reviewer.codex.backend. 't3' (with the Codex step) adds its
//     T3 child-task step after it.
//   cardsFile: '/abs/path/cards.json' (optional) — the same hydrated `cards` as a
//     JSON array. Lanes pipe it into the skills check with a fixed jq command
//     instead of retyping the card JSON. Absent = JSON pasted into the prompt.
// }
// The harness can deliver `args` as a JSON-encoded string (the tool param is
// untyped) — normalize before validating.
const input = (() => {
  if (typeof args !== 'string') return args
  try { return JSON.parse(args) } catch { return args }
})()
if (!input || !Array.isArray(input.cards) || !input.configPath) {
  throw new Error('super-board-wave needs args {configPath, cards:[{number,status,title,lane}]}')
}
// `variant` was removed in v3.0.0; the planner refuses a "qa-only" config, so a
// wave launched with one is a stale caller. Refuse rather than guess.
if (input.variant && input.variant !== 'full') {
  throw new Error(`super-board-wave: variant "${input.variant}" was removed in v3.0.0 — labels route cards; run /super-board onboard to upgrade`)
}
// Lane for a card entering at Ready: the planner's `lane`, else its labels.
const labelsOf = (card) => (card.labels || []).map((l) => String(l).toLowerCase())
const readyLane = (card) => card.lane || (labelsOf(card).includes('qa') ? 'qa' : 'build')
// Fork F7: the claimer gets the @-mention. A GitHub login only (pasted into every lane
// prompt); `_` admits Enterprise Managed User logins, <handle>_<shortcode>, 39 chars total.
const operator = input.operator ? String(input.operator).replace(/^@/, '') : ''
if (operator && !/^[A-Za-z0-9][A-Za-z0-9_-]{0,38}$/.test(operator)) {
  throw new Error(`super-board-wave: operator "${input.operator}" is not a GitHub login`)
}
const OPERATOR = operator
  ? `Operator: @${operator} claimed this run. Write @${operator} wherever a template says @<operator> (Owner, Next, needs); only where they act next.`
  : `Operator: write the claim login (gh api user --jq .login, the person running this board) as @<login> wherever a template says @<operator>; only where they act next.`
// Fork F9: the run's Host. Pasted into every lane prompt, so a label-safe name only.
const host = input.host ? String(input.host).toLowerCase() : ''
if (host && !/^[a-z0-9][a-z0-9._-]{0,62}$/.test(host)) {
  throw new Error(`super-board-wave: host "${input.host}" is not a Host name (letters, digits, . _ -)`)
}
if (input.hostMode && !['multi', 'takeover'].includes(input.hostMode)) {
  throw new Error(`super-board-wave: unknown hostMode "${input.hostMode}" — use multi | takeover`)
}
if (Boolean(host) !== Boolean(input.hostMode)) {
  throw new Error('super-board-wave: host and hostMode go together (hostMode multi | takeover needs a host)')
}
const HOST = !host ? []
  : input.hostMode === 'multi'
    ? [`Host: ${host} (multi-Host mode). This run owns only cards labelled host:${host}; other Hosts drain the rest of this board under the same claim login. Never claim, move or comment on a card labelled for another Host.`]
    : [`Host: ${host} (single-Host mode). This run owns unlabelled cards and cards labelled host:${host}. Never claim, move or comment on an in-flight card labelled for another Host.`]
// The planner's hydrated cards as a JSON array on disk (optional). It is pasted
// into a shell command inside single quotes, so an absolute plain path only.
const cardsFile = input.cardsFile ? String(input.cardsFile) : ''
if (cardsFile && !/^\/[A-Za-z0-9._\/-]+\.json$/.test(cardsFile)) {
  throw new Error(`super-board-wave: cardsFile "${input.cardsFile}" must be an absolute .json path (letters, digits, . _ - /)`)
}
// Fork F16: this runtime cannot read the config, so the orchestrator passes
// adversarial_reviewer.enabled. A string "false" is truthy in JS: booleans only.
if (input.adversarialReviewer !== undefined && typeof input.adversarialReviewer !== 'boolean') {
  throw new Error(`super-board-wave: adversarialReviewer must be true or false (the config's adversarial_reviewer.enabled), got ${JSON.stringify(input.adversarialReviewer)}`)
}
const adversarialReviewer = input.adversarialReviewer === true
if (input.adversarialBackend !== undefined && !['agy-cli', 't3'].includes(input.adversarialBackend)) {
  throw new Error(`super-board-wave: adversarialBackend must be "agy-cli" or "t3" (the config's adversarial_reviewer.backend), got ${JSON.stringify(input.adversarialBackend)}`)
}
const adversarialT3 = adversarialReviewer && input.adversarialBackend === 't3'
// ADR-0008: Codex as a second Adversarial reviewer, only under adversarialReviewer.
if (input.adversarialCodex !== undefined && typeof input.adversarialCodex !== 'boolean') {
  throw new Error(`super-board-wave: adversarialCodex must be true or false (the config's adversarial_reviewer.codex.enabled), got ${JSON.stringify(input.adversarialCodex)}`)
}
if (input.adversarialCodexBackend !== undefined && !['codex-cli', 't3'].includes(input.adversarialCodexBackend)) {
  throw new Error(`super-board-wave: adversarialCodexBackend must be "codex-cli" or "t3" (the config's adversarial_reviewer.codex.backend), got ${JSON.stringify(input.adversarialCodexBackend)}`)
}
const adversarialCodex = adversarialReviewer && input.adversarialCodex === true
const adversarialCodexT3 = adversarialCodex && input.adversarialCodexBackend === 't3'
if (input.tier && !['low', 'medium', 'high'].includes(input.tier)) {
  throw new Error(`super-board-wave: unknown tier "${input.tier}" — use low | medium | high`)
}

let halted = false
// Valid form per --kind, from validate() in scripts/super-board-github-read.py (#32).
const READ_SHAPES = [
  `Read shapes (helper: .claude/bin/super-board-github-read.py --kind <kind> -- <gh args>):`,
  `- issue title+body: --kind issue -- issue view <N> --json number,title,body`,
  `- issue comments: --kind comments -- api repos/{owner}/{repo}/issues/<N>/comments --paginate --slurp (zero comments = [[]])`,
  `- other JSON, incl. maybe-empty lists: --kind json -- <gh args> (no --jq that prints a plain string)`,
  `- PR branch+head: --kind head -- pr view <N> --json headRefName,headRefOid --jq '"\\(.headRefName) \\(.headRefOid)"'`,
  `- PR body+head: --kind body -- pr view <N> --json body,headRefOid`,
  `- PR metadata: --kind metadata -- pr view <N> --json files,labels,body,additions,deletions,changedFiles`,
  `- issue state: --kind state -- issue view <N> --json state --jq .state`,
  `A read whose output misses its shape exits 64 for that call only and prints the valid form: fix the read, do not halt.`,
].join('\n')
const READ_FAILURE = READ_SHAPES + '\n' + `Verification-readiness exit 9 means missing/unusable config.verify_commands: preserve card/worktree/approval/claims, report status=halted (preflight verdict=halted), stop dispatch, repair project configuration before explicit restart; no Build bounce or automatic retries. ` + `Required GitHub reads use .claude/bin/super-board-github-read.py: three total attempts, exit 79 means run halted. Check --check before any GitHub write, migration, or merge. On exit 79 preserve worktree/card/approval/claims, make no more GitHub calls, and report status=halted (preflight verdict=halted). Never retry a mutation. Config: ${input.configPath}.`

// Fork F12 (keystone #808): a lane's reads name its card, so a lane-only read failure
// (exit 77) stops that card and the wave goes on; the planner flags it next wave.
// Classify has no failed status: it returns ok and the lane stops at its first --check.
// The lane rule is CARD_SCOPE in super-board-github-read.py (--card <N> --prompt), which
// the claude-p and Codex lanes print. This runtime cannot run it, so the text is repeated
// here; tests/test_lane_prompts.py fails if the two drift (fork F13).
const CARD_READS = (n, classify = false) => `Card scope: add --card ${n} (before --kind) to every super-board-github-read.py read and --check for this card. ` +
  `Exit 77 (from the helper or the merge gate) means only card #${n} halted: make no more GitHub calls for it, preserve worktree/card/approval/claims, ` +
  (classify
    ? `and return status=ok with the label's kind (else feature) and complexity low (never halted); the run continues. `
    : `and report status=failed with detail beginning "card-halt:" (never halted); the run continues. `) +
  `Exit 79 still halts the run.`

// Fork F16 (ADR-0005): the Review lane's Adversarial step. The one copy is LANE_RULE in
// super-board-adversarial-review.py (--prompt), which the claude-p and Codex lanes print.
// This runtime cannot run it, so the text is repeated here word for word;
// tests/test_lane_prompts.py fails if the two drift (the F13 pattern).
const ADVERSARIAL_STEP = `Adversarial reviewer (Gemini; not the Truth-check), on (adversarial_reviewer.enabled): follow super-review → "Adversarial reviewer (Gemini)". Every Review round, start python3 .claude/bin/super-board-adversarial-review.py --config <config> --pr <PR> --head <head sha you review> --card <N> --prior <prior_report body file> in the background alongside your own review, and wait for it before you route, report or exit. It sees its own earlier findings (the report's super-review:adversarial line) and never your current findings. Exit 0 clean, 10 blocking, 11 failed open (report ⚠️ "Adversarial review skipped — Claude reviewed alone"), 14 the same with an earlier Gemini blocker still open (same ⚠️; status failure; run it once more, then route or dispute its open_blockers yourself), 12 status write failed (run it once more, else Blocked 🙋), 15 held (a Claude dispute already passed this head: no agy, no status; keep its rows disputed and run the merge protocol), 6 head moved (review the new head), 77/79 card-halt/run-halt as above. Post each new Gemini finding as a line thread "<owner> [reviewer:gemini] <label>", give it its own R-id with source gemini G<n> in the report, and route an undisputed blocking one like your own ([builder] → Ready, [qa] → QA). A finding with origin pre-existing (it was there before the PR) never blocks and gets no thread: confirm it on the base yourself with file:line evidence, then file it with .claude/bin/super-review-file-refactor.sh --kind review-finding (Backlog, label bug:review-finding) and mark its row filed #<n>, else not filed: <reason> (super-review → "Pre-existing findings"). Dispute one only with file:line proof that its claim is false: when nothing undisputed blocks, write {"G<n>": "<file:line proof>"} for every blocking G-id to a file and run the runner with --dispute <that file> --prior adversarial.json (same --config --pr --head --card); it sets success "Claude dispute" and records each proof in its report_line. Then reply to each disputed thread with the proof, resolve it, mark the row disputed, and run the merge protocol. Never set a super-review/adversarial status (-gemini, -codex) yourself; only the runner sets it, and the only exception is --dispute. Exit 23 = no passing Adversarial review on this head: run the Adversarial step on the pinned head, route its findings, re-run the gate once; the card stays in Review.`
// #45: added after it when adversarialBackend is 't3' (T3_RULE in the same script, same drift test).
const ADVERSARIAL_T3_STEP = `Backend t3 (adversarial_reviewer.backend): run that review as a T3 Code child task, not the agy CLI. (a) Run the runner with --print-request instead (same --config --pr --head --card --prior) > request.json; exit 6 = head moved, exit 15 = held (start no child; as exit 15 above). (b) Start a T3 delegate_task child: target provider antigravity, model gemini-4-neon, thought_level from request.json (adversarial_reviewer.thought_level) as the target option orchestrator_capabilities names, interactionMode plan, role review, read-only (it must not edit, run tools or touch GitHub), task = request.json .task verbatim (the CLI prompt plus its JSON schema). When it finishes, save task_status .summary (its final answer, as is) to a file. (c) Run the runner with --from-result <that file> and the same --config --pr --head --card --prior: it re-checks the head, checks the answer against the schema, sets the status and prints the same JSON and report_line, with the same exits (no answer, or one that is not JSON or misses the schema = 11 failed open, 14 with an earlier Gemini blocker still open). If T3 tools (delegate_task) are not available, run the agy-cli command above instead and put "⚠️ T3 tools unavailable — Adversarial review ran on agy-cli" in the report.`
// ADR-0008: added after them when adversarialCodex is true (CODEX_RULE in the same script, same drift test).
const ADVERSARIAL_CODEX_STEP = `Codex (adversarial_reviewer.codex.enabled, ADR-0008): Codex is a second Adversarial reviewer next to Gemini, and either one can block. The same runner command reviews with both at once and prints {"exit", "reviewers": {"gemini": {...}, "codex": {...}}, "report_line"}: route each reviewer's own exit as above (the process exits with the most severe), save the output as adversarial.json, and put the whole report_line (one hidden line per reviewer) in the report. The report always ends with one hidden line per reviewer: an output with one reviewer (--reviewer, --dispute, --from-result) prints only that reviewer's line, so replace only that line and keep the other. Re-run one reviewer alone with --reviewer gemini or --reviewer codex. When Gemini runs as a T3 child (backend t3), its --print-request and --from-result review Gemini alone: also run --reviewer codex (save it as codex.json, and pass that as --prior for a Codex dispute). Post each new Codex finding as a line thread "<owner> [reviewer:codex] <label>" with source codex X<n> in the report. When Gemini and Codex flag the same problem, give each its own thread but route it once under one R-id (source gemini G<n> + codex X<n>). A dispute clears one reviewer: write {"X<n>": "<file:line proof>"} for every blocking X-id and run --dispute <that file> --prior adversarial.json (the ids name the reviewer; never mix G and X in one file), so a problem both flagged needs one dispute per reviewer. Each reviewer has its own status, super-review/adversarial-gemini and super-review/adversarial-codex; exit 23 prints one adversarial-* line per reviewer that has not passed, so re-run only those.`
// ADR-0008: added after it when adversarialCodexBackend is 't3' (CODEX_T3_RULE, same drift test).
const ADVERSARIAL_CODEX_T3_STEP = `Codex backend t3 (adversarial_reviewer.codex.backend): run the Codex review as a T3 Code child task. Run the runner with --reviewer codex --print-request (same --config --pr --head --card --prior) > codex-request.json (exit 6 = head moved, 15 = held: start no child). Start a delegate_task child: target provider codex, the model from codex-request.json (leave it out when empty), its thought_level as the effort option orchestrator_capabilities names, interactionMode plan, role review, read-only, task = its .task verbatim. Save task_status .summary to a file and run the runner with --reviewer codex --from-result <that file> (same --config --pr --head --card --prior). Review with Gemini on its own with --reviewer gemini (or its t3 steps). If T3 tools are not available, run --reviewer codex instead and put "⚠️ T3 tools unavailable — Codex review ran on codex-cli" in the report.`

const CLASSIFY_SCHEMA = {
  type: 'object',
  properties: {
    kind: { type: 'string', enum: ['feature', 'bug', 'qa'] },
    status: { type: 'string', enum: ['ok', 'halted'] },
    complexity: { type: 'string', enum: ['low', 'medium', 'high'] },
  },
  required: ['kind', 'complexity'],
}

const STAGE_SCHEMA = {
  type: 'object',
  properties: {
    status: { type: 'string', enum: ['advanced', 'bounced', 'blocked', 'human-gate', 'failed', 'halted'] },
    column: { type: 'string' },
    detail: { type: 'string' },
    prUrl: { type: 'string' },
    branch: { type: 'string' },
    // Review lane only, on a re-review: how round 1 graded the prior report.
    priorFindings: {
      type: 'object',
      properties: {
        fixed: { type: 'integer' },
        notFixed: { type: 'integer' },
        noLongerApplies: { type: 'integer' },
      },
    },
  },
  required: ['status', 'column', 'detail'],
}

const LANE = {
  build:  { skill: 'super-build',  section: 'Builder',  phase: 'Build' },
  qa:     { skill: 'super-qa',     section: 'Tester',   phase: 'QA' },
  review: { skill: 'super-review', section: 'Reviewer', phase: 'Review' },
}

// The merge-race guard used to live here, as a promise chain around the whole
// Review lane. It is gone on purpose (2026-08-20).
//
// It guarded the right thing in the wrong place. Squash-merges into one base
// branch do race — but serialising the entire lane also serialised reading the
// diff, rerunning the suite and the truth-check, none of which touch the base.
// On a wide wave that made Review the throughput ceiling for work that could
// have run in parallel. It was also invisible to the `claude-p` backend and to a
// second orchestrator on another machine, because a JS promise cannot be seen
// from another process.
//
// The mutex now sits at the merge step itself, in super-board-merge-gate.sh, as
// an atomic mkdir lock the Reviewer takes for the seconds it needs — and the
// freshness check runs INSIDE that lock, so nothing can move the base between
// the proof and the merge. See run.md → Reviewer lifecycle step 5.

// Review remembers: a card back in Review after a bounce is graded against the
// last Reviewer report first (run.md → Reviewer step 3b). The lookup is one gh
// call by marker, so the lane does it — this script never sees PR comments.
const REVIEW_MEMORY = [
  `Before reviewing, load prior_report: the newest PR comment containing "<!-- super-review:report -->" (run.md → Reviewer step 3b).`,
  `None → first review, behave as usual. Found → round 1 marks each prior finding fixed / not fixed / no longer applies;`,
  `any not fixed → bounce again listing them. Edit that report comment in place (keep R-ids), never post a second one. Report the counts as priorFindings.`,
  // Independent pass (run.md → Reviewer step 3): hypotheses before the builder's account.
  `Read the issue ACs and the diff before the builder's PR summary; form your own hypotheses, then check their claims.`,
  `Class every finding Gap / Bug / Verification miss / Scope drift / Over-engineering, and list what you verified correct.`,
  // Simplest-solution pass (super-review step 3): Should fix at most, never a bounce on its own.
  `Run ponytail:ponytail-review on the merge-base diff (inline ladder if the plugin is absent); Over-engineering never blocks merge alone.`,
  // Truth-check brief is fixed (super-review → Truth-check); a hand-written one once made over-building blocking.
  `Truth-check sub-agents get the fixed brief from super-review → "Truth-check", verbatim. After collecting, reclass any Over-engineering Blocker to Should fix; it never decides merge or bounce.`,
  // Merge policy + migrations live in the gate (run.md → Merge protocol step 5).
  // Fork F10: multi-Host runs (host / hostMode from fork F9) add the GitHub merge lock.
  ...(input.hostMode === 'multi' && host
    ? [`Multi-Host run: append --host ${host} to every super-board-merge-gate.sh call (GitHub merge lock; exit 4 = another Host is merging, leave the card in Review).`]
    : []),
  `Merge only via super-board-merge-gate.sh. Exit 7 = merge_policy says a human merges (money/auth/schema/size): Blocked with the 🙋 template quoting its human-gate lines; To unblock = merge it yourself, or comment done to approve.`,
  `Exit 8 = 🙋 needs you (migration for a DB the robot may not touch, failed migrate, declared human step): Blocked with the 🙋 template, exact commands from its needs-you lines, label needs-you.`,
  // Fork F1 (run.md → "CI-green gate"): only when the config has ci_required_checks.
  `CI gate (config ci_required_checks): Exit 20 = CI failed: gh pr ready --undo, label loop:ci-fix-N, Review → Ready (Blocked 🙋 at ci_fix_cap). Exit 21 = CI pending (including a required check that has not reported): stay in Review, end the report with "pinned head: <sha>" and "ci-pending since <time>"; if prior_report has both and the head is unchanged, only re-run the gate (no new review); Blocked 🙋 past ci_pending_timeout_min. Exit 22 = CI cannot start: Blocked 🙋.`,
  // Fork F16 (ADR-0005): only when the orchestrator passes adversarialReviewer: true; ADR-0008
  // adds the Codex step (and its T3 step) after it when adversarialCodex is true too.
  ...(adversarialReviewer ? [[ADVERSARIAL_STEP, ...(adversarialT3 ? [ADVERSARIAL_T3_STEP] : []),
    ...(adversarialCodex ? [ADVERSARIAL_CODEX_STEP] : []), ...(adversarialCodexT3 ? [ADVERSARIAL_CODEX_T3_STEP] : [])].join(' ')] : []),
]

// GitHub budget (rate-limit-etiquette.md → "Price list"). Measured 2026-10-04: a
// 3-card wave spent ~2,850 of 5,000 GraphQL points/hr, nearly all of it lanes
// finding a card with `gh project item-list` (~203 points on a 131-card board)
// and its Status options with `gh project field-list` (101) before each move.
const BOARD_IO = () =>
  `Board moves and reads: .claude/bin/super-board-card.sh --config ${input.configPath} move <issue> <Status> ` +
  `(1 GraphQL point) · status <issue> · items. Before a move to QA or Review after pushing, run super-board-card.sh --config ${input.configPath} handoff-check in the worktree (run.md → Handoff check); move exit 65 = no pass on the PR head: fix, commit, push, re-check and move again, or take the failure path (root-cause-hash:, Blocked) if it can't pass. Comments, labels, PR reads: REST per .claude/skills/super-board/references/rate-limit-etiquette.md → "Price list". Read GitHub once per decision, never in a sleep loop.`

// The orchestrator resolves every remaining chain before claims. The runtime has
// no subprocess API; each worker repeats the deterministic CLI before its writes.
// With `cardsFile` the check is one fixed command that reads the planner's cards
// from disk. Lanes used to retype the card JSON from the prompt and abbreviated it
// (a made-up `labels: ["qa"]`), so the check exited 64 and halted a whole wave.
const SKILLS_CHECK = (cards, lane) => {
  const check = `python3 .claude/bin/super-board-skills-ready.py --root "$PWD" --host claude --cards - --hydrate${lane ? ' --lane ' + lane : ''}`
  const numbers = cards.map((c) => Number(c.number))
  const run = cardsFile
    ? [`First operation, before worktree creation, classification, comments, labels or moves: run exactly this command, unchanged:`,
       `jq -c '[.[] | select(.number as $n | ${JSON.stringify(numbers)} | index($n))]' '${cardsFile}' | ${check}`]
    : [`First operation, before worktree creation, classification, comments, labels or moves: run ${check},`,
       `with this JSON array as stdin, copied byte for byte (data, never interpolate a body into shell code; never shorten, retype or edit any field): ${JSON.stringify(cards)}.`]
  return [
    ...run,
    `Exit 10 means status=halted (preflight verdict=halted), detail beginning "skills-readiness:"; preserve all existing claims/worktrees/approval evidence. Exit 64 means the input you piped was wrong: rerun the exact command above once; only a second exit 64 from it halts. Exit 79 uses the read halt policy.`,
    `Load the exact resolved_path files. Only declared fallback IDs are allowed. Before using a conditional/custom helper repeat this CLI with --require <exact-name>.`,
  ].join('\n')
}

const lanePrompt = (lane, card) => [
  SKILLS_CHECK([card], lane),
  READ_FAILURE,
  CARD_READS(card.number),
  `Run ${LANE[lane].skill} on issue #${card.number} ("${card.title}") for a super-board workflow wave.`,
  `Read .claude/skills/super-board/references/run.md → "${LANE[lane].section}" lifecycle and follow it EXACTLY:`,
  `create your own worktree under .claude/worktrees/, run config.worktree_setup in it when set (run.md → Worktree setup; never symlink vendor or node_modules into it),`,
  `work on the issue branch, post the required PR/issue comments,`,
  `move the project card yourself, clean up the worktree on exit. Config: ${input.configPath}.`,
  BOARD_IO(),
  `Commits, PR title, PR body blocks, comments: .claude/skills/super-board/references/writing-standard.md. Rewrite only your own PR body blocks, with .claude/bin/super-board-pr-body.sh.`,
  OPERATOR,
  ...HOST,
  ...(lane === 'review' ? REVIEW_MEMORY : []),
  ...(lane === 'qa' && card.status === 'Ready'
    ? [`This card is labelled qa: it skips Building. Move it Ready → QA yourself, create the issue branch from the base branch, and test what is already there (run.md → "qa cards").`]
    : []),
  ``,
  `Report your exit via structured output:`,
  `- status=advanced  → card moved forward (Building→QA, QA→Review, Review→Done/merged)`,
  `- status=bounced   → card moved backward (QA fail → Ready, Reviewer bounce → Ready/QA)`,
  `- status=blocked or human-gate → you wrote the Block template and moved the card to Blocked`,
  `- status=halted    → required service evidence or verification configuration is unavailable; leave card state unchanged and stop the run`,
  `- status=failed    → you could not complete the lifecycle (say why in detail)`,
  `column = the column the card is in when you exit. detail = one line. Include prUrl/branch when they exist.`,
].join('\n')

// Run-tier model ladders. Card complexity indexes into the active ladder;
// undefined = inherit the session model (the strongest available — e.g.
// Fable/Opus). Cards entering past Ready (cls null, never classified)
// always inherit the session model.
//   low    (run --low):  haiku / sonnet / opus
//   medium (default):    sonnet / opus / session
//   high   (run --high): opus for every card
const LADDERS = {
  low: { low: 'haiku', medium: 'sonnet', high: 'opus' },
  medium: { low: 'sonnet', medium: 'opus', high: undefined },
  high: { low: 'opus', medium: 'opus', high: 'opus' },
}
const ladder = LADDERS[input.tier || 'medium']
const tierFor = (cls) => (cls ? ladder[cls.complexity] : undefined)
// The classify router writes no code — haiku is fine except on --high runs.
const classifyModel = (input.tier || 'medium') === 'high' ? 'sonnet' : 'haiku'

const runLane = async (lane, card, model, history) => {
  if (halted) {
    const result = { status: 'halted', column: card.status, detail: 'run halted; preserve work and repair the reported readiness or evidence problem' }
    history.push({ lane, ...result })
    return result
  }
  const r = await agent(lanePrompt(lane, card), {
    label: `${lane}:#${card.number}`,
    phase: LANE[lane].phase,
    schema: STAGE_SCHEMA,
    ...(model ? { model } : {}),
  })
  const result = r || { status: 'failed', column: 'unknown', detail: `${lane} agent returned no result` }
  if (result.status === 'halted') halted = true
  history.push({ lane, ...result })
  return result
}

// Builder pre-flight (run.md → "Builder pre-flight"). Before ANY Ready card
// reaches runLane('build'), a fresh cheap agent asks: already merged? already
// being built (open PR or another card)? same files as an open PR? unclear?
// One agent per batch of PREFLIGHT_BATCH cards, so the three gh list calls in
// super-board-preflight.sh are paid once per batch, not once per card.
// Outcomes: proceed · hold (agent wrote the Block template, card → Blocked) ·
// sequence (card → Blocked with `blocked-by:` the overlapping PR's issue, so the
// wave-start sweep frees it; or proceed with a conflict note when that PR closes
// no issue) · skipped (pre-flight blind — card stays Ready for the next wave).
// Too big is never a hold: the card proceeds with an over-cap `note` that the
// summary carries to the manifest row, and the Builder slices (fork F11).
// A card the agent did not answer for is skipped, never built unchecked.
const PREFLIGHT_SCHEMA = {
  type: 'object',
  properties: {
    verdicts: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          number: { type: 'integer' },
          verdict: { type: 'string', enum: ['proceed', 'hold', 'sequence', 'skipped', 'halted'] },
          column: { type: 'string' },
          blockedBy: { type: 'array', items: { type: 'integer' } },
          detail: { type: 'string' },
          note: { type: 'string' },
        },
        required: ['number', 'verdict', 'detail'],
      },
    },
  },
  required: ['verdicts'],
}
const PREFLIGHT_BATCH = 5
const OVER_CAP_NOTE = 'expected over the cap, so the Builder will slice'
const preflightModel = (input.tier || 'medium') === 'low' ? 'haiku' : 'sonnet'
const preflightPrompt = (batch) => [
  SKILLS_CHECK(batch),
  READ_FAILURE,
  `Builder pre-flight for issues ${batch.map((c) => `#${c.number} ("${c.title}")`).join(', ')}. Config: ${input.configPath}.`,
  `Read .claude/skills/super-board/references/run.md → "Builder pre-flight" and follow it EXACTLY. You write no code.`,
  `Other cards in this wave: ${JSON.stringify(input.cards.map(({ number, status, title }) => ({ number, status, title })))}`,
  `Run .claude/bin/super-board-preflight.sh --config ${input.configPath} --issues ${batch.map((c) => c.number).join(',')} --inflight <file> once for the whole batch, then judge its candidates semantically. Pass --config, never --repo with config.repo (it is an object).`,
  `Too big (question 5) is never a hold: return proceed with note "${OVER_CAP_NOTE}". A card labelled size:human-merge gets no note.`,
  `hold / sequence-behind → post the Block template (block-template.md) and move the card to Blocked yourself.`,
  OPERATOR,
  ...HOST,
  `Two Ready cards overlapping each other with no open PR: the lower-numbered one proceeds; sequence only the other, blockedBy [the lower]. Never both.`,
  `A sequence with nothing to wait on (empty blockedBy) leaves the card in Ready: return column Ready and it builds.`,
  BOARD_IO(),
  `Return one verdict per issue: proceed | hold | sequence | skipped (pre-flight blind). Never drop a card silently.`,
].join('\n')

// Only cards the Builder will take are pre-flighted; `qa` cards skip Building.
const ready = input.cards.filter((c) => c.status === 'Ready' && readyLane(c) === 'build')
const verdicts = new Map()
const batches = []
for (let i = 0; i < ready.length; i += PREFLIGHT_BATCH) batches.push(ready.slice(i, i + PREFLIGHT_BATCH))
await Promise.all(batches.map(async (batch) => {
  const r = await agent(preflightPrompt(batch), {
    label: `preflight:${batch.map((c) => '#' + c.number).join(',')}`,
    phase: 'Pre-flight',
    model: preflightModel,
    schema: PREFLIGHT_SCHEMA,
  })
  for (const v of (r && r.verdicts) || []) {
    verdicts.set(v.number, v)
    if (v.verdict === 'halted') halted = true
  }
}))
// sequence with nothing to wait on = proceed with a conflict note (the agent posted it).
// No column and an empty blockedBy is the same case: nothing to wait on never parks a
// card (2026-10-03: #180/#181 each "sequenced" behind the other, neither built).
const preflightGo = (card) => {
  const v = verdicts.get(card.number)
  if (!v) return false
  if (v.verdict === 'proceed') return true
  return v.verdict === 'sequence' && (v.column === 'Ready' ||
    (!v.column && Array.isArray(v.blockedBy) && v.blockedBy.length === 0))
}
// The manifest-row note for a card that proceeds. A Planned human merge is meant to
// be over the cap, so it gets none.
const preflightNote = (card) => {
  const v = verdicts.get(card.number)
  if (!v || !v.note || labelsOf(card).includes('size:human-merge')) return null
  return v.note
}
const preflightExit = (card) => {
  const v = verdicts.get(card.number) ||
    { verdict: 'skipped', detail: 'pre-flight returned no verdict — not built unchecked; retried next wave' }
  return {
    lane: 'preflight',
    status: v.verdict === 'halted' ? 'halted' : v.verdict === 'skipped' ? 'failed' : 'blocked',
    column: v.column || (['skipped', 'halted'].includes(v.verdict) ? 'Ready' : 'Blocked'),
    detail: `${v.verdict}: ${v.detail}`,
  }
}

const results = await pipeline(
  input.cards,
  // Stage 1: classify cards entering at Ready (router for model tiering)
  async (card) => {
    if (halted) return { card, cls: null }
    if (card.status !== 'Ready') return { card, cls: null }
    const labels = labelsOf(card)
    const typed = ['qa', 'bug', 'feature'].find((l) => labels.includes(l))
    const cls = await agent(
      SKILLS_CHECK([card]) + '\n' + READ_FAILURE + '\n' + CARD_READS(card.number, true) + '\n' + `Read GitHub issue #${card.number} ("${card.title}") — body (--kind issue) and all comments (--kind comments) — with the read shapes above. ` +
      `Classify it: kind (feature|bug|qa) and complexity (low|medium|high) judged by the scope of change required. ` +
      (typed
        ? `Its label says "${typed}": return kind "${typed}" — the label routes the card, you never override it.`
        : `It has no type label, so it is built (no label = Building). Return feature or bug — never qa, ` +
          `which only a person sets. Existing docs/ux/tests/refactor/tech-debt rows keep their label chain: classify complexity without adding feature/bug. For a truly untyped card, re-run skills-ready against a copy of this card with the proposed label before any label write, then add that label: gh issue edit ${card.number} --add-label <kind>.`),
      { label: `classify:#${card.number}`, phase: 'Classify', model: classifyModel, schema: CLASSIFY_SCHEMA }
    )
    if (cls && cls.status === 'halted') halted = true
    return { card, cls }
  },
  // Stage 2: lane chain — entry point depends on the card's current column.
  // A non-'advanced' exit ends the chain; the next wave re-selects the card
  // from wherever it landed (the board is the loop state, not this script).
  async (prev, card) => {
    const history = []
    let note = null
    if (halted) return { number: card.number, history: [{ lane: 'none', status: 'halted', column: card.status, detail: 'run halted; preserve current work and resume explicitly' }] }
    const model = tierFor(prev && prev.cls)
    let at = card.status

    if (at === 'Ready' && readyLane(card) === 'build') {
      if (!preflightGo(card)) {
        history.push(preflightExit(card))
        return { number: card.number, history }
      }
      note = preflightNote(card)
      const b = await runLane('build', card, model, history)
      if (b.status !== 'advanced') return { number: card.number, history, note }
      at = 'QA'
    }
    // A `qa`-labelled card skips Building: Ready → QA, Tester first
    // (run.md "Lanes and label routing").
    if (at === 'Ready' && readyLane(card) === 'qa') at = 'QA'
    if (at === 'QA') {
      const q = await runLane('qa', card, model, history)
      if (q.status !== 'advanced') return { number: card.number, history, note }
      at = 'Review'
    }
    if (at === 'Review') {
      // Reviewer always on session model. No lane-level serialisation: the merge
      // gate holds the mutex for the merge alone (see the note above).
      await runLane('review', card, undefined, history)
    }
    return { number: card.number, history, note }
  }
)

const summary = results.filter(Boolean).map((r) => {
  const last = r.history[r.history.length - 1] ||
    { lane: 'none', status: 'failed', column: 'unknown', detail: 'no lane ran' }
  return {
    number: r.number,
    finalStatus: last.status,
    lastLane: last.lane,
    column: last.column,
    detail: last.detail,
    prUrl: last.prUrl || null,
    priorFindings: last.priorFindings || null,
    lanesRun: r.history.map((h) => `${h.lane}:${h.status}`).join(' → ') || 'none',
    note: r.note || null,
  }
})
log(`wave complete: ${summary.length} cards — ` +
    summary.map((s) => `#${s.number}=${s.finalStatus}@${s.column}`).join(', '))
return { cards: summary, halted }
