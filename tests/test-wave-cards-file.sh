#!/usr/bin/env bash
# Lanes read their skills-check cards from `cardsFile` (wuit-ea-wusm/wusm-elentra-1x-api#969). With a valid
# absolute .json path every lane prompt carries one fixed jq command for that lane's
# card numbers, piped into the skills-ready check; any other path is refused. Without
# `cardsFile` the card JSON is pasted into the prompt as before. Exit 64 retries once.
set -euo pipefail
cd "$(dirname "$0")"
node - ../workflows/super-board-wave.js ../skills/super-board/references/run-workflow.md <<'JS'
const fs = require('fs')
const source = fs.readFileSync(process.argv[2], 'utf8').replace(/^export const meta/m, 'const meta')
const doc = fs.readFileSync(process.argv[3], 'utf8')
const AsyncFunction = (async () => {}).constructor
async function run(extra) {
  const prompts = {}
  const agent = async (prompt, options) => {
    prompts[options.label] = prompt
    if (options.label.startsWith('preflight:')) return { verdicts: [{ number: 1, verdict: 'proceed', detail: 'ok' }, { number: 3, verdict: 'proceed', detail: 'ok' }] }
    if (options.label.startsWith('classify:')) return { kind: 'feature', complexity: 'low', status: 'ok' }
    return { status: 'advanced', column: 'QA', detail: 'ok' }
  }
  const pipeline = async (items, ...stages) => {
    const out = []
    for (const item of items) { let r = await stages[0](item); for (const s of stages.slice(1)) r = await s(r, item); out.push(r) }
    return out
  }
  const cards = [{ number: 1, title: 'Task', status: 'Ready', labels: ['feature'] }, { number: 2, title: 'Fix', status: 'Review', labels: ['bug'] }, { number: 3, title: 'Check', status: 'Ready', labels: ['feature'] }]
  await new AsyncFunction('args', 'agent', 'pipeline', 'log', source)({ configPath: 'fixture.json', cards, ...extra }, agent, pipeline, () => {})
  return prompts
}
const refused = async (extra) => { try { await run(extra) } catch (e) { return /cardsFile/.test(e.message) } return false }
const CHECK = 'python3 .claude/bin/super-board-skills-ready.py --root "$PWD" --host claude --cards - --hydrate'
;(async () => {
  const file = '/repo/.claude/super-board/inflight/wave-cards-20261128T104422.json'
  const withFile = await run({ cardsFile: file })
  const expect = {
    'build:#1': `jq -c '[.[] | select(.number as $n | [1] | index($n))]' '${file}' | ${CHECK} --lane build`,
    'build:#3': `jq -c '[.[] | select(.number as $n | [3] | index($n))]' '${file}' | ${CHECK} --lane build`,
    'review:#2': `jq -c '[.[] | select(.number as $n | [2] | index($n))]' '${file}' | ${CHECK} --lane review`,
  }
  for (const [l, cmd] of Object.entries(expect)) {
    const p = withFile[l]
    if (!p || !p.includes(cmd)) throw Error(l + ' must carry the fixed jq command: ' + (p || '').slice(0, 400))
    if (/"title":"(Task|Fix|Check)"/.test(p)) throw Error(l + ' must not paste card JSON when cardsFile is set')
  }
  const pre = withFile['preflight:#1,#3']
  if (!pre || !pre.includes(`'${file}' | ${CHECK}`) || !pre.includes(`[1,3] | index($n))]' '${file}' | ${CHECK}\n`)) throw Error('preflight must select all wave cards from the file: ' + (pre || '').slice(0, 400))
  for (const p of Object.keys(expect).map((l) => withFile[l])) {
    if (!/Exit 64[^\n]*rerun the exact command above once/.test(p) || !/second exit 64[^\n]*halts/.test(p)) throw Error('exit-64 wording must say retry once: ' + p.slice(0, 600))
  }
  const none = await run({})
  const b = none['build:#1']
  if (!b.includes(`run ${CHECK} --lane build,`) || !b.includes(JSON.stringify([{ number: 1, title: 'Task', status: 'Ready', labels: ['feature'] }]))) throw Error('without cardsFile the card JSON is pasted as before: ' + b.slice(0, 400))
  if (b.includes('jq -c')) throw Error('without cardsFile there is no jq command')
  for (const bad of ['cards.json', 'tmp/cards.json', '/tmp/cards.txt', '/tmp/cards', "/tmp/it's.json", '/tmp/a b.json', '/tmp/$(rm).json', '/tmp/a;b.json']) {
    if (!(await refused({ cardsFile: bad }))) throw Error('cardsFile must be refused: ' + bad)
  }
  if (!/cardsFile/.test(doc) || !/inflight\/wave-cards-[^\n]*\.json/.test(doc) || !/Delete it at reconcile/.test(doc)) throw Error('run-workflow.md must say the cards file is written under inflight/ at launch and deleted at reconcile')
  console.log('PASS: test-wave-cards-file.sh (5 scenarios)')
})().catch(e => { console.error(e); process.exit(1) })
JS
