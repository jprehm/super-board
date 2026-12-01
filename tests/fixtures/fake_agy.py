#!/usr/bin/env python3
# Stubbed `agy` for the offline Adversarial review runner suite (fork F16).
# Output is shaped like the real agy 1.5.20 `--input-format stream-json --output-format stream-json`
# samples: an init event, step updates, then one terminal {"event":"result","result":{...}}.
# Behaviour is set by SB_AGY_TEST_* env vars; argv and stdin are logged to SB_AGY_TEST_LOG.
import json, os, sys, time
args = sys.argv[1:]
stdin = sys.stdin.read()
with open(os.environ['SB_AGY_TEST_LOG'], 'a') as log:
    log.write(json.dumps(dict(args=args, stdin=stdin)) + '\n')
mode = os.environ.get('SB_AGY_TEST_MODE', 'success')
conv = '00000000-0000-4000-8000-000000000000'
schema = None
if '--json-schema' in args:
    with open(args[args.index('--json-schema') + 1]) as f:
        schema = json.load(f)
usage = {'input_tokens': 11047, 'output_tokens': 813, 'thinking_tokens': 662, 'cache_read_tokens': 0, 'total_tokens': 11860}
print(json.dumps({'event': 'init', 'conversation_id': conv, 'init': {'model': args[args.index('--model') + 1] if '--model' in args else '', 'cwd': os.getcwd(), 'tools': ['run_command', 'view_file'], 'permission_mode': 'strict'}}))
print(json.dumps({'event': 'step_update', 'step_update': {'conversation_id': conv, 'step_index': 0, 'state': 'DONE', 'step_type': 'user_input'}}))
result = {'conversation_id': conv, 'status': 'SUCCESS', 'response': '', 'duration_seconds': 9.6, 'num_turns': 1}
code = 0
if mode == 'success':
    payload = os.environ.get('SB_AGY_TEST_PAYLOAD', '{"hypotheses":[],"rechecks":[],"findings":[]}')
    result['response'] = payload + '\n'
    try:
        result['structured_output'] = json.loads(payload)
    except ValueError:
        pass
elif mode == 'denied':  # a tool call was auto-denied: SUCCESS, empty response, no structured_output
    result['denied_actions'] = [{'action': 'command', 'display_name': 'Bash'}]
    print('jetski: no output produced — a tool required the "command" permission that headless mode cannot prompt for, so it was auto-denied.', file=sys.stderr)
elif mode == 'timeout':  # stream-json print timeout: exit 0, SUCCESS, finished_reason print_timeout
    result['duration_seconds'] = 0
    result['finished_reason'] = 'print_timeout'
    print('[agy] print timeout after 3s with turn in progress; returning partial output', file=sys.stderr)
elif mode == 'error':
    result.update(status='ERROR', error='model request failed', finished_reason='error')
elif mode == 'exit':
    result.update(status='ERROR', error='startup failed', finished_reason='error')
    code = 1
elif mode == 'noresult':
    code = 0
    result = None
elif mode == 'hang':
    time.sleep(60)
if result is not None:
    if schema is not None:
        result['json_schema'] = schema
    result['usage'] = usage
    print(json.dumps({'event': 'result', 'result': result}))
sys.exit(int(os.environ.get('SB_AGY_TEST_EXIT', code)))
