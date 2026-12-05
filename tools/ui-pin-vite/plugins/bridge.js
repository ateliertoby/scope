import fs from 'node:fs'
import path from 'node:path'

function send(res, status, body) {
  res.statusCode = status
  res.setHeader('content-type', 'application/json; charset=utf-8')
  res.end(JSON.stringify(body))
}

function readBody(req) {
  return new Promise((resolve) => {
    let raw = ''
    req.on('data', (chunk) => {
      raw += chunk
      if (raw.length > 12e6) req.destroy()
    })
    req.on('end', () => {
      try {
        resolve(JSON.parse(raw || '{}'))
      } catch {
        resolve(null)
      }
    })
  })
}

function ensureDir(dir) {
  fs.mkdirSync(dir, { recursive: true })
}

function readPins(file) {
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

function writePins(file, pins) {
  fs.writeFileSync(file, pins.map((p) => JSON.stringify(p)).join('\n') + (pins.length ? '\n' : ''))
}

function toTaskMarkdown(pins) {
  const open = pins.filter((p) => p.status === 'open')
  const done = pins.filter((p) => p.status !== 'open')
  const fmt = (p) => {
    if (p.kind === 'region') {
      const pct = (v) => `${Math.round((v || 0) * 100)}%`
      const rel = p.rel || {}
      const insideLines = (p.inside || []).map(
        (x, i) => `  ${i + 1}. ${x.comp || '?'} \`${x.file}:${x.line}\`${x.n > 1 ? ` ×${x.n}` : ''}`,
      )
      return [
        `### ${p.id} · ${p.status} · 範圍`,
        `- 要求：${p.text}`,
        p.anchor
          ? `- 範圍底：\`${p.anchor.file}:${p.anchor.line}:${p.anchor.col}\`${p.anchor.comp ? ` （元件 ${p.anchor.comp}）` : ''}`
          : '- 範圍底：（框內冇帶 data-src 嘅元素，只知座標）',
        `- 相對位置：左 ${pct(rel.x)} · 上 ${pct(rel.y)} · 闊 ${pct(rel.w)} · 高 ${pct(rel.h)}`,
        p.area ? `- 實際大小：${Math.round(p.area.w)}×${Math.round(p.area.h)} CSS px` : null,
        (p.inside || []).length
          ? `- 範圍內元素（${p.inside.length} 種）：\n${insideLines.join('\n')}`
          : '- 範圍內元素：（冇，當「講空間關係」處理）',
        p.styles ? `- 範圍底容器樣式：${p.styles}` : null,
        p.shot ? `- 截圖：\`${p.shot}\`（近似圖，只作視覺參考，唔可以量 pixel）` : null,
        p.note ? `- 處理記錄：${p.note}` : null,
        '',
      ]
        .filter((x) => x !== null)
        .join('\n')
    }
    const box = p.box ? `${Math.round(p.box.w)}×${Math.round(p.box.h)} @ (${Math.round(p.box.x)},${Math.round(p.box.y)})` : '—'
    return [
      `### ${p.id} · ${p.status}`,
      `- 要求：${p.text}`,
      `- 位置：\`${p.file}:${p.line}:${p.col}\`${p.comp ? ` （元件 ${p.comp}）` : ''}`,
      p.total > 1 ? `- 實例：第 ${(p.occ || 0) + 1} / ${p.total} 個（同一行渲染多個，改咗會一齊變）` : null,
      p.rowText ? `- 該筆資料：${p.rowText}` : null,
      `- 選擇器：\`${p.selector}\``,
      `- 尺寸：${box} · 頁面 ${p.viewport || '—'}`,
      p.note ? `- 處理記錄：${p.note}` : null,
      '',
    ]
      .filter((x) => x !== null)
      .join('\n')
  }
  const lines = [
    '# UI 批註 · 待處理',
    '',
    `> 由 UI 批註工具自動產生（${new Date().toISOString()}）。原始資料在 \`.ui/pins.jsonl\`，唔好手改本檔。`,
    '',
    `## 待處理（${open.length}）`,
    '',
  ]
  if (open.length === 0) lines.push('（暫時冇）', '')
  else open.forEach((p) => lines.push(fmt(p)))
  if (done.length) {
    lines.push(`## 已完成（${done.length}）`, '')
    done.forEach((p) => {
      const where = p.kind === 'region' ? `${p.anchor ? p.anchor.file : '—'}:${p.anchor ? p.anchor.line : ''}` : `${p.file}:${p.line}`
      lines.push(`- ${p.id} · \`${where}\` · ${p.text}${p.note ? ` → ${p.note}` : ''}`)
    })
    lines.push('')
  }
  return lines.join('\n')
}

export function bridge({ root = process.cwd() } = {}) {
  const dir = path.join(root, '.ui')
  const pinFile = path.join(dir, 'pins.jsonl')
  const taskFile = path.join(dir, 'TASK.md')
  const shotsDir = path.join(dir, 'shots')

  const flush = (pins) => {
    ensureDir(dir)
    writePins(pinFile, pins)
    fs.writeFileSync(taskFile, toTaskMarkdown(pins))
  }

  return {
    name: 'ui-bridge',
    apply: 'serve',
    configureServer(server) {
      server.middlewares.use('/api', async (req, res) => {
        const url = new URL(req.url || '/', 'http://localhost')
        const route = url.pathname

        if (route === '/pins' && req.method === 'GET') {
          return send(res, 200, { pins: readPins(pinFile) })
        }

        if (route === '/pins' && req.method === 'POST') {
          const body = await readBody(req)
          const isRegion = body && body.kind === 'region'
          if (!body || !body.text) return send(res, 400, { error: 'text 一定要有' })
          if (!isRegion && !body.file) return send(res, 400, { error: 'element pin 要有 file' })
          if (isRegion && !body.anchor) return send(res, 400, { error: 'region pin 要有 anchor' })

          const pins = readPins(pinFile)
          const id = `p${String(pins.length + 1).padStart(3, '0')}`
          const base = {
            id,
            status: 'open',
            kind: isRegion ? 'region' : 'element',
            text: String(body.text).slice(0, 2000),
            viewport: body.viewport || '',
            page: body.page || '/',
            createdAt: new Date().toISOString(),
          }

          let pin
          if (isRegion) {
            pin = {
              ...base,
              anchor: {
                raw: body.anchor.raw || '',
                file: body.anchor.file || '',
                line: Number(body.anchor.line) || 0,
                col: Number(body.anchor.col) || 0,
                comp: body.anchor.comp || '',
                occ: Number(body.anchor.occ) || 0,
              },
              inside: Array.isArray(body.inside) ? body.inside.slice(0, 10) : [],
              area: body.area || null,
              rel: body.rel || null,
              styles: body.styles || '',
            }
            if (body.shot && String(body.shot).startsWith('data:image/png;base64,')) {
              const buf = Buffer.from(String(body.shot).split(',')[1], 'base64')
              if (buf.length > 0 && buf.length < 8 * 1024 * 1024) {
                ensureDir(shotsDir)
                fs.writeFileSync(path.join(shotsDir, `${id}.png`), buf)
                pin.shot = `.ui/shots/${id}.png`
              }
            }
          } else {
            pin = {
              ...base,
              raw: body.raw || '',
              occ: Number(body.occ) || 0,
              file: body.file,
              line: Number(body.line) || 0,
              col: Number(body.col) || 0,
              comp: body.comp || '',
              total: Number(body.total) || 1,
              elText: body.elText || '',
              rowText: body.rowText || '',
              selector: body.selector || '',
              box: body.box || null,
            }
          }

          pins.push(pin)
          flush(pins)
          server.config.logger.info(
            `  pin ${id} (${pin.kind}) → ${isRegion ? `${pin.anchor.file}:${pin.anchor.line}` : `${pin.file}:${pin.line}`} 「${pin.text.slice(0, 40)}」`,
          )
          return send(res, 200, { ok: true, pin })
        }

        const statusMatch = route.match(/^\/pins\/([\w-]+)$/)
        if (statusMatch && (req.method === 'PATCH' || req.method === 'POST')) {
          const body = await readBody(req)
          const pins = readPins(pinFile)
          const pin = pins.find((p) => p.id === statusMatch[1])
          if (!pin) return send(res, 404, { error: '冇呢個 pin' })
          if (body && body.status) pin.status = body.status
          if (body && body.note) pin.note = body.note
          flush(pins)
          return send(res, 200, { ok: true, pin })
        }

        if (route === '/source' && req.method === 'GET') {
          const file = url.searchParams.get('file') || ''
          const line = Number(url.searchParams.get('line')) || 1
          const pad = Math.min(Number(url.searchParams.get('pad')) || 3, 12)
          const abs = path.resolve(root, file)
          if (!abs.startsWith(root) || !fs.existsSync(abs)) return send(res, 404, { error: '找唔到檔案' })
          const all = fs.readFileSync(abs, 'utf8').split('\n')
          const start = Math.max(1, line - pad)
          const end = Math.min(all.length, line + pad)
          const rows = []
          for (let n = start; n <= end; n += 1) rows.push({ n, text: all[n - 1] ?? '' })
          return send(res, 200, { file, line, rows })
        }

        return send(res, 404, { error: 'unknown route' })
      })
    },
  }
}
