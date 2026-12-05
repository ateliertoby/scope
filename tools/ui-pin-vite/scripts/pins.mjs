import fs from 'node:fs'
import path from 'node:path'

const root = process.cwd()
const file = path.join(root, '.ui', 'pins.jsonl')

function readPins() {
  if (!fs.existsSync(file)) return []
  return fs
    .readFileSync(file, 'utf8')
    .split('\n')
    .filter(Boolean)
    .map((line) => {
      try {
        return JSON.parse(line)
      } catch {
        return null
      }
    })
    .filter(Boolean)
}

function writePins(pins) {
  fs.writeFileSync(file, pins.map((p) => JSON.stringify(p)).join('\n') + '\n')
}

const [, , cmd, id, ...rest] = process.argv
const pins = readPins()

if (cmd === 'done' || cmd === 'wontfix') {
  const pin = pins.find((p) => p.id === id)
  if (!pin) {
    console.error(`冇 ${id} 呢條 pin`)
    process.exit(1)
  }
  pin.status = cmd
  pin.note = rest.join(' ') || pin.note || ''
  writePins(pins)
  console.log(`${id} → ${cmd}${pin.note ? ` · ${pin.note}` : ''}`)
  process.exit(0)
}

const open = pins.filter((p) => p.status === 'open')
if (open.length === 0) {
  console.log('冇待處理批註。')
  process.exit(0)
}

console.log(`待處理 ${open.length} 條：\n`)
for (const p of open) {
  console.log(`${p.id}  ${p.text}`)
  if (p.kind === 'region') {
    const rel = p.rel || {}
    const pct = (v) => `${Math.round((v || 0) * 100)}%`
    console.log(`     範圍  喺 ${p.anchor ? `${p.anchor.file}:${p.anchor.line}` : '（冇）'} 以內 · 左 ${pct(rel.x)} 闊 ${pct(rel.w)}`)
    for (const x of p.inside || []) console.log(`     · ${x.comp || '?'} ${x.file}:${x.line}${x.n > 1 ? ` ×${x.n}` : ''}`)
    if (p.styles) console.log(`     樣式  ${p.styles}`)
    if (p.shot) console.log(`     截圖  ${p.shot}`)
  } else {
    const box = p.box ? `${Math.round(p.box.w)}×${Math.round(p.box.h)}` : '—'
    const inst = p.total > 1 ? ` 第${(p.occ || 0) + 1}/${p.total}個` : ''
    console.log(`     ${p.file}:${p.line}:${p.col}  [${p.comp || '?'}] ${box}${inst}`)
    if (p.rowText) console.log(`     該筆：${p.rowText}`)
    console.log(`     ${p.selector}`)
  }
  console.log('')
}
