import { useCallback, useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { toPng } from 'html-to-image'
import './overlay.css'

const API = '/api'
const ROOT_CLASS = 'ui-overlay-root'
const BOX_PROPS = [
  'display',
  'gap',
  'grid-template-columns',
  'flex-direction',
  'padding',
  'margin',
  'width',
  'height',
  'font-size',
  'font-weight',
  'color',
  'background-color',
  'border-radius',
]

function parseSrc(el) {
  const raw = el && el.getAttribute && el.getAttribute('data-src')
  if (!raw) return null
  const match = raw.match(/^(.*):(\d+):(\d+)$/)
  if (!match) return null
  return { raw, file: match[1], line: Number(match[2]), col: Number(match[3]), comp: el.getAttribute('data-c') || '' }
}

function occurrenceOf(el, raw) {
  const all = Array.from(document.querySelectorAll(`[data-src="${raw}"]`))
  return Math.max(0, all.indexOf(el))
}

function resolve(raw, occ) {
  const all = document.querySelectorAll(`[data-src="${raw}"]`)
  return all[Math.min(occ || 0, all.length - 1)] || null
}

function pick(x, y) {
  const stack = document.elementsFromPoint(x, y)
  for (const el of stack) {
    if (el.closest && el.closest(`.${ROOT_CLASS}`)) continue
    const host = el.closest && el.closest('[data-src]')
    if (host) return host
  }
  return null
}

function cssPath(el) {
  const parts = []
  let node = el
  let guard = 0
  while (node && node.nodeType === 1 && guard < 4) {
    guard += 1
    let seg = node.tagName.toLowerCase()
    if (node.classList.length) seg += '.' + Array.from(node.classList).slice(0, 2).join('.')
    parts.unshift(seg)
    const parent = node.parentElement
    if (!parent || !parent.closest('[data-src]')) break
    node = parent
  }
  return parts.join(' > ')
}

function crumbsOf(el) {
  const out = []
  let node = el
  let guard = 0
  while (node && node.closest && guard < 5) {
    guard += 1
    const host = node.closest('[data-src]')
    if (!host) break
    const src = parseSrc(host)
    if (src) out.push({ el: host, ...src })
    node = host.parentElement
  }
  const labelled = out.map((c, i) => {
    const innerComp = i > 0 ? out[i - 1].comp : null
    const tag = c.el.tagName.toLowerCase()
    return { ...c, label: innerComp && innerComp === c.comp ? tag : c.comp || tag }
  })
  return labelled.slice(0, 5)
}

function styleSnapshot(el) {
  const cs = getComputedStyle(el)
  return BOX_PROPS.map((k) => `${k}:${cs.getPropertyValue(k)}`).join('; ')
}

function normalizeRect(a, b) {
  return {
    x: Math.min(a.x, b.x),
    y: Math.min(a.y, b.y),
    w: Math.abs(a.x - b.x),
    h: Math.abs(a.y - b.y),
  }
}

function intersects(r, rect) {
  return r.left < rect.x + rect.w && r.right > rect.x && r.top < rect.y + rect.h && r.bottom > rect.y
}

function regionOf(rect) {
  const nodes = Array.from(document.querySelectorAll('[data-src]')).filter((el) => {
    const r = el.getBoundingClientRect()
    return r.width > 0 && r.height > 0
  })

  let anchorEl = null
  let anchorArea = Infinity
  for (const el of nodes) {
    const r = el.getBoundingClientRect()
    const holds = r.left <= rect.x + 1 && r.top <= rect.y + 1 && r.right >= rect.x + rect.w - 1 && r.bottom >= rect.y + rect.h - 1
    if (!holds) continue
    const area = r.width * r.height
    if (area < anchorArea) {
      anchorArea = area
      anchorEl = el
    }
  }

  if (!anchorEl) {
    let bestOverlap = 0
    for (const el of nodes) {
      const r = el.getBoundingClientRect()
      const ox = Math.max(0, Math.min(r.right, rect.x + rect.w) - Math.max(r.left, rect.x))
      const oy = Math.max(0, Math.min(r.bottom, rect.y + rect.h) - Math.max(r.top, rect.y))
      const overlap = ox * oy
      if (overlap > bestOverlap) {
        bestOverlap = overlap
        anchorEl = el
      }
    }
  }

  const inside = []
  const seen = new Map()
  if (anchorEl) {
    const queue = Array.from(anchorEl.children)
    let guard = 0
    while (queue.length && guard < 500) {
      guard += 1
      const el = queue.shift()
      if (!el.getAttribute || !el.getAttribute('data-src')) {
        queue.push(...Array.from(el.children))
        continue
      }
      const r = el.getBoundingClientRect()
      if (r.width === 0 && r.height === 0) continue
      if (!intersects(r, rect)) {
        queue.push(...Array.from(el.children))
        continue
      }
      const src = parseSrc(el)
      if (!src) continue
      if (seen.has(src.raw)) {
        seen.get(src.raw).n += 1
        continue
      }
      const entry = {
        raw: src.raw,
        file: src.file,
        line: src.line,
        col: src.col,
        comp: src.comp,
        occ: occurrenceOf(el, src.raw),
        n: 1,
        el,
        box: { x: r.left, y: r.top, w: r.width, h: r.height },
      }
      seen.set(src.raw, entry)
      inside.push(entry)
    }
  }

  const anchorRect = anchorEl ? anchorEl.getBoundingClientRect() : null
  const rel = anchorRect && anchorRect.width && anchorRect.height
    ? {
        x: (rect.x - anchorRect.left) / anchorRect.width,
        y: (rect.y - anchorRect.top) / anchorRect.height,
        w: rect.w / anchorRect.width,
        h: rect.h / anchorRect.height,
      }
    : { x: 0, y: 0, w: 1, h: 1 }

  return {
    anchorEl,
    anchorSrc: anchorEl ? parseSrc(anchorEl) : null,
    anchorOcc: anchorEl && parseSrc(anchorEl) ? occurrenceOf(anchorEl, parseSrc(anchorEl).raw) : 0,
    inside: inside.slice(0, 10),
    insideTotal: inside.length,
    rel,
    styles: anchorEl ? styleSnapshot(anchorEl) : '',
  }
}

async function renderShot(anchorEl, rel, badges) {
  if (!anchorEl) return null
  const ar = anchorEl.getBoundingClientRect()
  if (!ar.width || !ar.height) return null

  const dataUrl = await toPng(anchorEl, { skipFonts: true, backgroundColor: '#f7f7f5', pixelRatio: 2 })
  const img = new Image()
  await new Promise((resolve, reject) => {
    img.onload = resolve
    img.onerror = reject
    img.src = dataUrl
  })

  const maxW = 2400
  const scaleDown = Math.min(1, maxW / img.width)
  const canvas = document.createElement('canvas')
  canvas.width = Math.round(img.width * scaleDown)
  canvas.height = Math.round(img.height * scaleDown)
  const ctx = canvas.getContext('2d')
  ctx.drawImage(img, 0, 0, canvas.width, canvas.height)

  const p = canvas.width / ar.width
  ctx.save()
  ctx.strokeStyle = '#185FA5'
  ctx.lineWidth = Math.max(2, 3 * scaleDown)
  ctx.setLineDash([10, 6])
  ctx.strokeRect(rel.x * ar.width * p, rel.y * ar.height * p, rel.w * ar.width * p, rel.h * ar.height * p)
  ctx.restore()

  badges.forEach((b, i) => {
    const px = (b.box.x - ar.left) * p
    const py = (b.box.y - ar.top) * p
    ctx.beginPath()
    ctx.arc(px + 12, py + 12, 11, 0, Math.PI * 2)
    ctx.fillStyle = '#D4537E'
    ctx.fill()
    ctx.fillStyle = '#fff'
    ctx.font = '600 12px ui-monospace, monospace'
    ctx.textAlign = 'center'
    ctx.textBaseline = 'middle'
    ctx.fillText(String(i + 1), px + 12, py + 13)
  })

  return canvas.toDataURL('image/png')
}

function Overlay() {
  const [on, setOn] = useState(false)
  const [locked, setLocked] = useState(null)
  const [pins, setPins] = useState([])
  const [text, setText] = useState('')
  const [code, setCode] = useState(null)
  const [side, setSide] = useState('right')
  const [shot, setShot] = useState(null)
  const [shotBusy, setShotBusy] = useState(false)
  const [toast, setToast] = useState('')
  const [busy, setBusy] = useState(false)

  const boxRef = useRef(null)
  const labelRef = useRef(null)
  const marqueeRef = useRef(null)
  const pinRefs = useRef({})
  const lockedRef = useRef(null)
  const inputRef = useRef(null)
  const dragRef = useRef(null)
  const movedRef = useRef(false)
  const toastTimer = useRef(0)

  const flash = (msg) => {
    setToast(msg)
    window.clearTimeout(toastTimer.current)
    toastTimer.current = window.setTimeout(() => setToast(''), 2800)
  }

  const place = useCallback((box, label, x, y, w, h, labelText, isLocked, isRegion) => {
    if (!box) return
    box.style.display = 'block'
    box.style.left = `${x}px`
    box.style.top = `${y}px`
    box.style.width = `${w}px`
    box.style.height = `${h}px`
    box.classList.toggle('is-region', Boolean(isRegion))
    if (label) {
      label.style.display = labelText ? 'block' : 'none'
      label.className = isLocked ? 'ui-box-label locked' : 'ui-box-label'
      label.textContent = labelText
    }
  }, [])

  const drawBox = useCallback(
    (el, isLocked) => {
      const box = boxRef.current
      const label = labelRef.current
      if (!el) {
        if (box) box.style.display = 'none'
        return
      }
      const r = el.getBoundingClientRect()
      const src = parseSrc(el)
      place(
        box,
        label,
        r.left,
        r.top,
        r.width,
        r.height,
        src ? `${src.comp || '?'} · ${src.file.split('/').pop()}:${src.line}` : '',
        isLocked,
      )
    },
    [place],
  )

  const drawFrame = useCallback(
    (anchorEl, rel) => {
      const box = boxRef.current
      const label = labelRef.current
      if (!anchorEl) return
      const a = anchorEl.getBoundingClientRect()
      const src = parseSrc(anchorEl)
      place(
        box,
        label,
        a.left + rel.x * a.width,
        a.top + rel.y * a.height,
        rel.w * a.width,
        rel.h * a.height,
        src ? `範圍 · 屬於 ${src.comp || '?'} ${src.file.split('/').pop()}:${src.line}` : '範圍',
        true,
        true,
      )
    },
    [place],
  )

  const loadPins = useCallback(async () => {
    try {
      const res = await fetch(`${API}/pins`)
      const data = await res.json()
      setPins(data.pins || [])
    } catch {
      /* bridge 未起 */
    }
  }, [])

  useEffect(() => {
    loadPins()
    const timer = window.setInterval(loadPins, 2500)
    return () => window.clearInterval(timer)
  }, [loadPins])

  const openPanel = useCallback(
    async (next) => {
      lockedRef.current = next
      setLocked(next)
      setText('')
      setShot(null)
      const box = next.kind === 'region' ? next.area : next.el.getBoundingClientRect()
      setSide(box.x + box.w / 2 > window.innerWidth / 2 ? 'left' : 'right')
      if (next.kind === 'region') drawFrame(next.anchorEl, next.rel)
      else drawBox(next.el, true)
      inputRef.current && inputRef.current.focus()

      const src = next.kind === 'region' ? next.anchorSrc : next.src
      if (!src) {
        setCode(null)
        return
      }
      try {
        const res = await fetch(`${API}/source?file=${encodeURIComponent(src.file)}&line=${src.line}&pad=3`)
        setCode(res.ok ? await res.json() : null)
      } catch {
        setCode(null)
      }
    },
    [drawBox, drawFrame],
  )

  const lock = useCallback(
    (el) => {
      const src = parseSrc(el)
      if (!src) return
      const occ = occurrenceOf(el, src.raw)
      const sameSrc = document.querySelectorAll(`[data-src="${src.raw}"]`)
      const row = el.closest('tr, li, article, [role="row"]')
      const cellText =
        row && row.children.length > 1
          ? Array.from(row.children)
              .map((c) => (c.textContent || '').replace(/\s+/g, ' ').trim())
              .filter(Boolean)
              .join(' · ')
          : ''
      openPanel({
        kind: 'element',
        el,
        src,
        occ,
        total: sameSrc.length,
        elText: (el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 60),
        rowText: (cellText || (row ? row.textContent : '') || '').replace(/\s+/g, ' ').trim().slice(0, 120),
        selector: cssPath(el),
      })
    },
    [openPanel],
  )

  const lockRegion = useCallback(
    (area) => {
      if (area.w < 12 || area.h < 12) return
      const info = regionOf(area)
      openPanel({
        kind: 'region',
        area,
        anchorEl: info.anchorEl,
        anchorSrc: info.anchorSrc,
        anchorOcc: info.anchorOcc,
        inside: info.inside,
        insideTotal: info.insideTotal,
        rel: info.rel,
        styles: info.styles,
      })
    },
    [openPanel],
  )

  const unlock = useCallback(() => {
    lockedRef.current = null
    setLocked(null)
    setCode(null)
    setShot(null)
    if (boxRef.current) boxRef.current.classList.remove('is-region')
    drawBox(null, false)
    if (marqueeRef.current) marqueeRef.current.style.display = 'none'
  }, [drawBox])

  useEffect(() => {
    const onKey = (e) => {
      if (e.altKey && e.shiftKey && (e.key === 'I' || e.key === 'i')) {
        e.preventDefault()
        setOn((v) => !v)
      }
      if (e.key === 'Escape') unlock()
      if ((e.key === 's' || e.key === 'S') && !e.metaKey && !e.ctrlKey) {
        const cur = lockedRef.current
        const typing = e.target && ['TEXTAREA', 'INPUT'].includes(e.target.tagName)
        if (!typing && cur && cur.kind === 'region') {
          e.preventDefault()
          takeShot()
        }
      }
    }
    window.addEventListener('keydown', onKey, true)
    return () => window.removeEventListener('keydown', onKey, true)
  })

  useEffect(() => {
    document.documentElement.style.cursor = on ? 'crosshair' : ''
    return () => {
      document.documentElement.style.cursor = ''
    }
  }, [on])

  useEffect(() => {
    if (!on) return

    const onMove = (e) => {
      const start = dragRef.current
      if (start) {
        const dx = e.clientX - start.x
        const dy = e.clientY - start.y
        if (!movedRef.current && Math.hypot(dx, dy) > 6) {
          movedRef.current = true
          if (boxRef.current) boxRef.current.style.display = 'none'
        }
        if (movedRef.current) {
          const rect = normalizeRect(start, { x: e.clientX, y: e.clientY })
          const mq = marqueeRef.current
          if (mq) {
            mq.style.display = 'block'
            mq.style.left = `${rect.x}px`
            mq.style.top = `${rect.y}px`
            mq.style.width = `${rect.w}px`
            mq.style.height = `${rect.h}px`
          }
          return
        }
      }
      if (lockedRef.current) return
      drawBox(pick(e.clientX, e.clientY), false)
    }

    const onDown = (e) => {
      if (e.target && e.target.closest && e.target.closest(`.${ROOT_CLASS}`)) return
      if (e.button !== 0) return
      dragRef.current = { x: e.clientX, y: e.clientY }
      movedRef.current = false
    }

    const onUp = (e) => {
      const start = dragRef.current
      dragRef.current = null
      if (!start || !movedRef.current) return
      const rect = normalizeRect(start, { x: e.clientX, y: e.clientY })
      if (marqueeRef.current) marqueeRef.current.style.display = 'none'
      lockRegion(rect)
    }

    const onClick = (e) => {
      if (e.target && e.target.closest && e.target.closest(`.${ROOT_CLASS}`)) return
      if (movedRef.current) {
        movedRef.current = false
        e.preventDefault()
        e.stopPropagation()
        return
      }
      const el = pick(e.clientX, e.clientY)
      if (!el) return
      e.preventDefault()
      e.stopPropagation()
      lock(el)
    }

    window.addEventListener('mousedown', onDown, true)
    window.addEventListener('mousemove', onMove, true)
    window.addEventListener('mouseup', onUp, true)
    window.addEventListener('click', onClick, true)
    return () => {
      window.removeEventListener('mousedown', onDown, true)
      window.removeEventListener('mousemove', onMove, true)
      window.removeEventListener('mouseup', onUp, true)
      window.removeEventListener('click', onClick, true)
    }
  }, [on, drawBox, lock, lockRegion])

  useEffect(() => {
    const tick = () => {
      const cur = lockedRef.current
      if (cur) {
        if (cur.kind === 'region') {
          const a = document.body.contains(cur.anchorEl) ? cur.anchorEl : cur.anchorSrc ? resolve(cur.anchorSrc.raw, cur.anchorOcc) : null
          if (a) drawFrame(a, cur.rel)
        } else {
          const el = document.body.contains(cur.el) ? cur.el : resolve(cur.src.raw, cur.occ)
          if (el) drawBox(el, true)
        }
      }
      pins.forEach((pin) => {
        const marker = pinRefs.current[pin.id]
        if (!marker) return
        if (pin.kind === 'region' && pin.anchor) {
          const a = resolve(pin.anchor.raw, pin.anchor.occ)
          if (!a || !pin.rel) {
            marker.style.display = 'none'
            return
          }
          const r = a.getBoundingClientRect()
          marker.style.display = 'block'
          marker.style.left = `${r.left + pin.rel.x * r.width}px`
          marker.style.top = `${r.top + pin.rel.y * r.height}px`
          marker.style.width = `${pin.rel.w * r.width}px`
          marker.style.height = `${pin.rel.h * r.height}px`
          return
        }
        const el = resolve(pin.raw, pin.occ)
        if (!el) {
          marker.style.display = 'none'
          return
        }
        const r = el.getBoundingClientRect()
        marker.style.display = 'block'
        marker.style.left = `${r.right - 6}px`
        marker.style.top = `${r.top + 6}px`
      })
    }
    tick()
    const timer = window.setInterval(tick, 350)
    return () => window.clearInterval(timer)
  }, [pins, drawBox, drawFrame])

  const takeShot = async () => {
    const cur = lockedRef.current
    if (!cur || cur.kind !== 'region' || shotBusy) return
    setShotBusy(true)
    try {
      const url = await renderShot(cur.anchorEl, cur.rel, cur.inside.slice(0, 10))
      if (url) {
        setShot(url)
        flash('已影低近似截圖 · 送出時會一齊交俾 agent')
      }
    } catch {
      flash('影唔到，可能係字體或圖片跨網域')
    } finally {
      setShotBusy(false)
    }
  }

  const send = async () => {
    const cur = lockedRef.current
    if (!cur || !text.trim()) return
    setBusy(true)
    try {
      const payload =
        cur.kind === 'region'
          ? {
              kind: 'region',
              text: text.trim(),
              anchor: cur.anchorSrc
                ? {
                    raw: cur.anchorSrc.raw,
                    file: cur.anchorSrc.file,
                    line: cur.anchorSrc.line,
                    col: cur.anchorSrc.col,
                    comp: cur.anchorSrc.comp,
                    occ: cur.anchorOcc,
                  }
                : null,
              inside: cur.inside.map((x) => ({ file: x.file, line: x.line, col: x.col, comp: x.comp, n: x.n })),
              area: cur.area,
              rel: cur.rel,
              styles: cur.styles,
              shot: shot || null,
              viewport: `${window.innerWidth}×${window.innerHeight}`,
              page: location.pathname,
            }
          : {
              kind: 'element',
              text: text.trim(),
              raw: cur.src.raw,
              occ: cur.occ,
              file: cur.src.file,
              line: cur.src.line,
              col: cur.src.col,
              comp: cur.src.comp,
              total: cur.total,
              elText: cur.elText,
              rowText: cur.rowText,
              selector: cur.selector,
              box: (() => {
                const r = cur.el.getBoundingClientRect()
                return { x: r.left, y: r.top, w: r.width, h: r.height }
              })(),
              viewport: `${window.innerWidth}×${window.innerHeight}`,
              page: location.pathname,
            }

      const res = await fetch(`${API}/pins`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
      })
      if (!res.ok) throw new Error('bad')
      await loadPins()
      setText('')
      unlock()
      flash('已寫入 .ui/pins.jsonl · 同 agent 講「睇 pins」就得')
    } catch {
      flash('送唔出，bridge 冇回應')
    } finally {
      setBusy(false)
    }
  }

  const crumbs = locked ? crumbsOf(locked.kind === 'region' ? locked.anchorEl || document.body : locked.el) : []
  const openCount = pins.filter((p) => p.status === 'open').length

  return (
    <div className={ROOT_CLASS}>
      <div ref={boxRef} className="ui-box" style={{ display: 'none' }}>
        <div ref={labelRef} className="ui-box-label" />
      </div>
      <div ref={marqueeRef} className="ui-marquee" style={{ display: 'none' }} />

      {pins.map((pin, i) => (
        <div
          key={pin.id}
          ref={(node) => {
            pinRefs.current[pin.id] = node
          }}
          className={
            pin.kind === 'region'
              ? pin.status === 'open'
                ? 'ui-region'
                : 'ui-region is-done'
              : pin.status === 'open'
                ? 'ui-pin'
                : 'ui-pin is-done'
          }
          title={`${pin.id} · ${pin.text}`}
          onClick={() => {
            const el = pin.kind === 'region' ? resolve(pin.anchor.raw, pin.anchor.occ) : resolve(pin.raw, pin.occ)
            if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' })
          }}
        >
          {pin.kind === 'region' ? <span className="ui-region-tag">{i + 1}</span> : i + 1}
        </div>
      ))}

      {on && !locked && <div className="ui-hint">指 = 點 element · 拖 = 框一個範圍 · Esc 離開</div>}

      <button className={on ? 'ui-fab is-on' : 'ui-fab'} onClick={() => setOn((v) => !v)}>
        <span>{on ? '● 指模式' : '○ 指'}</span>
        <kbd>⌥⇧I</kbd>
        {openCount > 0 && <span>· {openCount} 條批註</span>}
      </button>

      {locked && (
        <div className={side === 'left' ? 'ui-panel side-left' : 'ui-panel'}>
          <div className="ui-panel-head">
            <div>
              <p className="ui-panel-title">
                {locked.kind === 'region' ? '範圍批註' : locked.src.comp || '未知元件'}
              </p>
              <p className="ui-src">
                {locked.kind === 'region'
                  ? locked.anchorSrc
                    ? `${locked.anchorSrc.file}:${locked.anchorSrc.line}:${locked.anchorSrc.col}`
                    : '範圍內冇帶 data-src 嘅元素'
                  : `${locked.src.file}:${locked.src.line}:${locked.src.col}`}
              </p>
            </div>
            <button className="ui-x" onClick={unlock}>
              ×
            </button>
          </div>

          {locked.kind === 'region' ? (
            <>
              <div className="ui-inst">
                <span className="ui-tag">
                  範圍 {Math.round(locked.area.w)}×{Math.round(locked.area.h)}
                </span>
                <span className="ui-inst-text">
                  內含 {locked.inside.reduce((a, b) => a + b.n, 0)} 個元素（{locked.inside.length} 種）
                </span>
              </div>

              <div className="ui-inside">
                {locked.inside.length === 0 && <div className="ui-inside-empty">框內冇偵測到元素，會當「講空間」處理</div>}
                {locked.inside.map((item, i) => (
                  <div key={`${item.raw}-${i}`} className="ui-inside-row">
                    <span className="ui-inside-n">{i + 1}</span>
                    <span className="ui-inside-comp">{item.comp || '?'}</span>
                    <span className="ui-inside-file">
                      {item.file.split('/').pop()}:{item.line}
                    </span>
                    {item.n > 1 && <span className="ui-inside-x">×{item.n}</span>}
                  </div>
                ))}
              </div>

              {locked.styles && <div className="ui-styles">{locked.styles}</div>}
            </>
          ) : (
            <>
              {locked.total > 1 && (
                <div className="ui-inst">
                  <span className="ui-tag">
                    第 {locked.occ + 1} / {locked.total} 個
                  </span>
                  <span className="ui-inst-text">{locked.rowText || locked.elText}</span>
                </div>
              )}

              <div className="ui-crumbs">
                {crumbs
                  .slice()
                  .reverse()
                  .map((c, i) => (
                    <button
                      key={`${c.raw}-${i}`}
                      className={i === crumbs.length - 1 ? 'ui-crumb is-self' : 'ui-crumb'}
                      onClick={() => lock(c.el)}
                    >
                      {c.label}
                    </button>
                  ))}
              </div>
            </>
          )}

          {code && (
            <pre className="ui-code">
              {code.rows.map((row) => (
                <div key={row.n} className={row.n === code.line ? 'ui-code-row hit' : 'ui-code-row'}>
                  <span className="ui-code-n">{row.n}</span>
                  <span>{row.text.replace(/\t/g, '  ')}</span>
                </div>
              ))}
            </pre>
          )}

          {locked.kind === 'element' && locked.total > 1 && (
            <div className="ui-note">
              呢行原始碼只寫一次，畫面渲染咗 {locked.total} 個。改咗會一齊變；只想改呢個，要喺 map 入面加條件。
            </div>
          )}

          <div className="ui-body">
            <span className="ui-label">你想點改？</span>
            <textarea
              ref={inputRef}
              className="ui-input"
              placeholder="例：呢兩張卡之間空隙太大；或者：整塊區域太擠"
              value={text}
              onChange={(e) => setText(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter' && !e.shiftKey) {
                  e.preventDefault()
                  send()
                }
              }}
            />
            {locked.kind === 'element' && <div className="ui-meta">{locked.selector}</div>}

            {locked.kind === 'region' && (
              <div className="ui-shot">
                <button className="ui-shot-btn" onClick={takeShot} disabled={shotBusy}>
                  {shotBusy ? '影緊…' : shot ? '再影一次' : '影張圖（S）'}
                </button>
                <span className="ui-shot-note">近似圖，只作視覺參考</span>
              </div>
            )}

            {shot && <img className="ui-shot-img" src={shot} alt="範圍截圖" />}

            <button className="ui-send" disabled={!text.trim() || busy} onClick={send}>
              {busy ? '送出中…' : '送出批註'}
            </button>
          </div>

          <div className="ui-list">
            <div className="ui-list-head">批註紀錄 · {pins.length} 條（agent 會讀 .ui/TASK.md）</div>
            {pins
              .slice()
              .reverse()
              .map((pin) => (
                <div key={pin.id} className="ui-item">
                  <span className="ui-item-id">{pin.id}</span>
                  <span>
                    <span className="ui-item-text">{pin.text}</span>
                    <br />
                    <span className="ui-item-file">
                      {pin.kind === 'region'
                        ? `範圍 · ${pin.anchor ? `${pin.anchor.file.split('/').pop()}:${pin.anchor.line}` : '—'}`
                        : `${pin.file}:${pin.line}`}{' '}
                      · {pin.status}
                    </span>
                  </span>
                </div>
              ))}
          </div>
        </div>
      )}

      {toast && <div className="ui-toast">{toast}</div>}
    </div>
  )
}

const mount = document.createElement('div')
document.body.appendChild(mount)
createRoot(mount).render(<Overlay />)
