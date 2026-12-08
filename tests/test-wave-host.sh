#!/usr/bin/env bash
# Fork F9: the wave carries the run's Host. `host` (a Host name) and `hostMode`
# ("multi" | "takeover") reach every lane prompt; a malformed name, an unknown mode
# or a mode without a Host is refused. Without `host` the prompts are unchanged.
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
const refused = async (extra, re) => { try { await run(extra) } catch (e) { return re.test(e.message) } return false }
;(async () => {
  const labels = ['preflight:#1', 'build:#1', 'review:#2']
  const multi = await run({ host: 'mac-mini', hostMode: 'multi' })
  for (const l of labels) {
    const p = multi[l]
    if (!p || !p.includes('Host: mac-mini') || !p.includes('host:mac-mini') || !/multi-Host/.test(p)) throw Error(l + ' must name the Host and mode: ' + (p || '').slice(0, 300))
  }
  const mixed = await run({ host: 'Mac-Mini', hostMode: 'multi' })
  if (!mixed['review:#2'].includes('--host mac-mini ') || mixed['review:#2'].includes('Mac-Mini')) throw Error('the merge-gate line must carry the lower-cased Host: ' + mixed['review:#2'].slice(0, 300))
  if (multi['build:#1'].includes('--host mac-mini')) throw Error('only the Reviewer is told to pass --host to the merge gate')
  const take = await run({ host: 'ironman', hostMode: 'takeover' })
  if (!/single-Host/.test(take['build:#1']) || !take['build:#1'].includes('host:ironman')) throw Error('takeover prompt must say single-Host')
  if (take['review:#2'].includes('--host ironman')) throw Error('a takeover run keeps the local merge lock only')
  const none = await run({})
  for (const l of labels) if (/Host: |host:[a-z]/.test(none[l])) throw Error(l + ' must not mention a Host without one: ' + none[l].slice(0, 300))
  if (!(await refused({ host: 'bad name; rm', hostMode: 'multi' }, /host/))) throw Error('a malformed Host name must be refused')
  if (!(await refused({ host: 'a', hostMode: 'both' }, /hostMode/))) throw Error('an unknown hostMode must be refused')
  if (!(await refused({ hostMode: 'multi' }, /hostMode/))) throw Error('hostMode without host must be refused')
  if (!(await refused({ host: 'a' }, /hostMode/))) throw Error('host without hostMode must be refused')
  console.log('PASS: test-wave-host.sh (8 scenarios)')
})().catch(e => { console.error(e); process.exit(1) })
JS
