#!/usr/bin/env bash
# Fork F7: lanes @-mention the person who claimed the run, not a hardcoded name.
# The orchestrator passes the claim login as the wave's `operator` arg; every lane
# and pre-flight prompt carries it, and a malformed login is refused.
set -euo pipefail
cd "$(dirname "$0")"
node - ../workflows/super-board-wave.js <<'JS'
const fs = require('fs')
const source = fs.readFileSync(process.argv[2], 'utf8').replace(/^export const meta/m, 'const meta')
const AsyncFunction = (async () => {}).constructor
async function run(extra) {
  const prompts = {}
  const agent = async (prompt, options) => {
    prompts[options.label] = prompt
    if (options.label.startsWith('preflight:')) return { verdicts: [{ number: 1, verdict: 'proceed', detail: 'ok' }] }
    if (options.label.startsWith('classify:')) return { kind: 'feature', complexity: 'low', status: 'ok' }
    return { status: 'advanced', column: 'QA', detail: 'ok' }
  }
  const pipeline = async (items, ...stages) => {
    const out = []
    for (const item of items) { let r = await stages[0](item); for (const s of stages.slice(1)) r = await s(r, item); out.push(r) }
    return out
  }
  const cards = [{ number: 1, title: 'Task', status: 'Ready' }, { number: 2, title: 'Fix', status: 'Review' }]
  await new AsyncFunction('args', 'agent', 'pipeline', 'log', source)({ configPath: 'fixture.json', cards, ...extra }, agent, pipeline, () => {})
  return prompts
}
;(async () => {
  const prompts = await run({ operator: '@octo-cat' })
  for (const label of ['preflight:#1', 'build:#1', 'review:#2']) {
    const p = prompts[label]
    if (!p) throw Error('no prompt for ' + label + ': ' + Object.keys(prompts))
    if (!p.includes('@octo-cat') || !p.includes('@<operator>')) throw Error(label + ' must name the operator: ' + p.slice(0, 200))
  }
  const emu = await run({ operator: 'octo-cat_acme' })
  if (!emu['build:#1'].includes('@octo-cat_acme')) throw Error('an Enterprise Managed User login must be accepted')
  const none = await run({})
  if (!none['build:#1'].includes('gh api user')) throw Error('without operator a lane must resolve the claim login itself')
  let refused = false
  try { await run({ operator: 'bad login; rm -rf' }) } catch (e) { refused = /operator/.test(e.message) }
  if (!refused) throw Error('a malformed operator login must be refused')
  console.log('PASS: test-wave-operator.sh (4 scenarios)')
})().catch(e => { console.error(e); process.exit(1) })
JS

# The templates lanes copy name the operator, never a hardcoded person.
for f in ../skills/super-board/references/{block-template,writing-standard,run,run-workflow}.md \
         ../skills/super-build/SKILL.md ../skills/super-review/SKILL.md; do
  if grep -nE '(Owner|Next|needs|owner)[: ]+<?Eric\b|`Eric`|→ Eric' "$f"; then
    echo "FAIL: $f still names Eric where the operator acts" >&2; exit 1
  fi
done
grep -q '@<operator>' ../skills/super-board/references/block-template.md || { echo 'FAIL: block-template must use @<operator>' >&2; exit 1; }
echo 'PASS: test-wave-operator.sh (templates)'
