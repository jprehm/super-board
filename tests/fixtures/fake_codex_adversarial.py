#!/usr/bin/env python3
# Stubbed `codex exec` for the offline Adversarial review runner suite (ADR-0008); the lane and
# wave suites use fake_codex.py. Like `codex exec ... -o <file> -`: reads the prompt on stdin and
# writes the final answer to the -o file. The runner scrubs Codex's environment, so behaviour comes
# from files next to this stub, not env vars: codex-mode (success | fenced | exit | noanswer | hang)
# and codex-payload. argv, stdin, cwd, the files it can see in cwd and the names of the env vars it
# got are logged to codex-calls.jsonl beside it.
import json, os, sys, time
here = os.path.dirname(os.path.abspath(__file__))
def setting(name, default):
    path = os.path.join(here, name)
    return open(path).read() if os.path.exists(path) else default
args = sys.argv[1:]
stdin = sys.stdin.read()
files = sorted(os.path.relpath(os.path.join(root, name), '.') for root, _, names in os.walk('.') for name in names)
with open(os.path.join(here, 'codex-calls.jsonl'), 'a') as log:
    log.write(json.dumps(dict(args=args, stdin=stdin, cwd=os.getcwd(), files=files, env=sorted(os.environ))) + '\n')
mode = setting('codex-mode', 'success').strip()
answer = args[args.index('-o') + 1] if '-o' in args else None
payload = setting('codex-payload', '{"hypotheses":[],"rechecks":[],"findings":[]}')
if mode == 'success':
    open(answer, 'w').write(payload)
elif mode == 'fenced':
    open(answer, 'w').write('Here is my review.\n```json\n' + payload + '\n```\n')
elif mode == 'exit':
    print('ERROR: model request failed', file=sys.stderr)
    sys.exit(1)
elif mode == 'hang':
    time.sleep(60)
print('codex: done', file=sys.stderr)
