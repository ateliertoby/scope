import Foundation

/// M4 M3：`⌥⇧I` 注入的「指／框」批註 overlay。
///
/// 只在使用者按下快捷鍵時經 `evaluateJavaScript` 注入（不是每頁常駐的 user script），
/// 所有 UI 在 **closed Shadow DOM** 裡：頁面 CSS 碰不到它，它也不污染頁面。
///
/// 回程通道：`console.log('SCOPE:PIN:' + JSON)`（`ScopeBrowserView` 的 `OnConsoleMessage`
/// 認 `SCOPE:` 前綴）。送出前 overlay 先把自己藏起來、等兩個 animation frame，
/// 讓 Scope 拍到的是**沒有批註 UI** 的真實頁面；Scope 存好之後用 `syncExpression`
/// 把它叫回來（或 300ms 後自己回來）。
///
/// 送出的訊息有三種 `type`：`create`（新 pin）、`close`（使用者按 Esc／✕ 關掉）。
/// 每一條都帶開啟時 Scope 給的 `nonce`；Scope 只認目前批註模式的 nonce。
public enum PinOverlayScript {

    /// 頁面上要畫的 pin 標記（只帶畫圖需要的欄位，不帶 styles 之類的大字串）。
    public struct Badge: Codable, Sendable, Equatable {
        public let id: String
        public let status: PinStatus
        public let kind: PinKind
        public let text: String
        public let selector: String?
        public let anchorSelector: String?
        public let rel: PinRect?
        public let rect: PinRect?

        public init(_ pin: PinEntry) {
            id = pin.id
            status = pin.status
            kind = pin.kind
            text = String(pin.text.prefix(200))
            selector = pin.selector
            anchorSelector = pin.anchor?.selector
            rel = pin.rel
            rect = pin.cssRect
        }
    }

    /// 屬於這一頁的 pin（比對時去掉 `#fragment`）。
    public static func pins(_ pins: [PinEntry], forPage url: String) -> [PinEntry] {
        let page = PinStore.stripFragment(url)
        guard !page.isEmpty else { return [] }
        return pins.filter { PinStore.stripFragment($0.url) == page }
    }

    /// `[Badge]` 的 JSON（JS 陣列字面值）。
    public static func badgesJSON(_ pins: [PinEntry]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(pins.map(Badge.init)) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 任意字串 → JS 字串字面值（JSON 字串是 JS 字串的子集）。
    static func jsLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let array = String(data: data, encoding: .utf8),
              array.count >= 2
        else { return "\"\"" }
        return String(array.dropFirst().dropLast())
    }

    /// 開／關 overlay。回傳 `"on"` 或 `"off"`（`String(結果)`）。
    ///
    /// - `existingPinsJSON`：`badgesJSON(...)` 的輸出（這一頁已有的 pin）。
    /// - `nonce`：這一次批註模式的隨機值；overlay 送出的每條訊息都帶著它。
    public static func toggleExpression(existingPinsJSON: String, nonce: String = "") -> String {
        "(\(source))(\(existingPinsJSON), \(jsLiteral(nonce)), 'toggle')"
    }

    /// 只開（已開就只同步）。回傳 `"on"`。
    public static func openExpression(existingPinsJSON: String, nonce: String = "") -> String {
        "(\(source))(\(existingPinsJSON), \(jsLiteral(nonce)), 'open')"
    }

    /// 關掉（沒開就甚麼都不做）。回傳 `"off"`。
    public static let closeExpression = """
    (function(){var a=window.__scopePinApi;if(a){a.destroy();}var h=document.getElementById('__scope-pin-host');if(h){h.remove();}return 'off';})()
    """

    /// 原地更新標記（不重新掛載）。overlay 不在 → `"absent"`；否則 `"synced"`。
    /// 也負責把「為了截圖而藏起來」的 overlay 叫回來；`toast` 會短暫顯示一行字。
    public static func syncExpression(pinsJSON: String, toast: String? = nil) -> String {
        let toastLiteral = toast.map(jsLiteral) ?? "null"
        return """
        (function(pins,toast){var a=window.__scopePinApi;if(!a||!document.getElementById('__scope-pin-host')){return 'absent';}a.sync(pins,toast);return 'synced';})(\(pinsJSON), \(toastLiteral))
        """
    }

    /// overlay 本體：`function (pins, nonce, action) { ... return 'on' | 'off' }`。
    ///
    /// 刻意只用 ES2017（沒有 `?.`、沒有 class fields）：測試用 JavaScriptCore 做語法檢查。
    public static let source: String = #"""
    function (initialPins, NONCE, action) {
      'use strict';
      var HOST_ID = '__scope-pin-host';
      var prev = window.__scopePinApi;
      if (prev && document.getElementById(HOST_ID)) {
        if (action === 'open') { prev.sync(initialPins, null); return 'on'; }
        prev.destroy();
        return 'off';
      }
      if (prev) { try { prev.destroy(); } catch (e) {} }
      var stale = document.getElementById(HOST_ID);
      if (stale) { stale.remove(); }

      var log = console.log.bind(console);
      var STYLE_PROPS = ['display', 'position', 'box-sizing', 'width', 'height', 'margin', 'padding',
        'gap', 'grid-template-columns', 'flex-direction', 'justify-content', 'align-items',
        'font-family', 'font-size', 'font-weight', 'line-height', 'color', 'background-color',
        'border', 'border-radius', 'box-shadow', 'opacity'];
      var hasDataSrc = !!document.querySelector('[data-src]');

      // ---------- DOM ----------
      var host = document.createElement('div');
      host.id = HOST_ID;
      host.setAttribute('style', 'all: initial; position: fixed; inset: 0; pointer-events: none; z-index: 2147483647; display: block;');
      var root = host.attachShadow({ mode: 'closed' });
      root.innerHTML = [
        '<style>',
        ':host { all: initial; }',
        '* { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "PingFang TC", "Helvetica Neue", sans-serif; }',
        '.catcher { position: fixed; inset: 0; pointer-events: auto; cursor: crosshair; background: transparent; }',
        '.catcher.off { pointer-events: none; }',
        '.hl { position: fixed; pointer-events: none; border: 2px solid #2f6feb; background: rgba(47,111,235,.10); border-radius: 3px; display: none; }',
        '.tip { position: fixed; pointer-events: none; background: #1f2328; color: #fff; font-size: 11px; line-height: 1.4; padding: 3px 7px; border-radius: 5px; white-space: nowrap; max-width: 60vw; overflow: hidden; text-overflow: ellipsis; display: none; }',
        '.sel { position: fixed; pointer-events: none; border: 2px dashed #d63384; background: rgba(214,51,132,.08); display: none; }',
        '.bar { position: fixed; right: 16px; bottom: 16px; pointer-events: auto; display: flex; align-items: center; gap: 4px; padding: 4px; background: rgba(31,35,40,.92); color: #fff; border-radius: 999px; box-shadow: 0 4px 16px rgba(0,0,0,.25); font-size: 12px; user-select: none; }',
        '.bar button { all: unset; cursor: pointer; padding: 4px 10px; border-radius: 999px; color: #d0d7de; font-size: 12px; }',
        '.bar button:hover { background: rgba(255,255,255,.12); color: #fff; }',
        '.bar button.on { background: #2f6feb; color: #fff; }',
        '.bar .count { padding: 2px 8px; border-radius: 999px; background: rgba(255,255,255,.14); font-variant-numeric: tabular-nums; }',
        '.note { position: fixed; pointer-events: auto; width: 300px; background: #fff; color: #1f2328; border-radius: 8px; box-shadow: 0 8px 28px rgba(0,0,0,.28); padding: 8px; display: none; }',
        '.note .what { font-size: 11px; color: #57606a; margin: 0 0 6px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }',
        '.note textarea { all: unset; display: block; width: 100%; min-height: 54px; max-height: 160px; font-size: 13px; line-height: 1.45; color: #1f2328; background: #f6f8fa; border: 1px solid #d0d7de; border-radius: 6px; padding: 6px 8px; white-space: pre-wrap; overflow: auto; }',
        '.note textarea:focus { border-color: #2f6feb; }',
        '.note .hint { font-size: 10px; color: #8c959f; margin-top: 4px; }',
        '.badge { position: fixed; pointer-events: auto; font-size: 10px; font-weight: 600; line-height: 1; padding: 3px 5px; border-radius: 999px; background: #d63384; color: #fff; box-shadow: 0 1px 4px rgba(0,0,0,.3); transform: translate(-40%, -60%); cursor: default; transition: opacity .6s, background .3s; }',
        '.badge.done { background: #1a7f37; }',
        '.badge.fade { opacity: 0; }',
        '.toast { position: fixed; right: 16px; bottom: 56px; pointer-events: none; background: rgba(31,35,40,.92); color: #fff; font-size: 12px; padding: 6px 10px; border-radius: 6px; opacity: 0; transition: opacity .2s; }',
        '.toast.show { opacity: 1; }',
        '</style>',
        '<div class="badges"></div>',
        '<div class="catcher"></div>',
        '<div class="hl"></div><div class="sel"></div><div class="tip"></div>',
        '<div class="note"><p class="what"></p><textarea rows="2" placeholder="想點改？（Enter 送出）"></textarea>',
        '<div class="hint">Enter 送出 · Shift+Enter 換行 · Esc 取消</div></div>',
        '<div class="toast"></div>',
        '<div class="bar"><button data-m="element">○ 指</button><button data-m="region">□ 框</button>',
        '<span class="count" title="這一頁未處理的批註">0</span><button data-x="1" title="關閉批註模式（Esc）">Esc ✕</button></div>'
      ].join('');
      var $ = function (s) { return root.querySelector(s); };
      var catcher = $('.catcher'), hl = $('.hl'), sel = $('.sel'), tip = $('.tip');
      var note = $('.note'), noteWhat = $('.note .what'), textarea = $('.note textarea');
      var bar = $('.bar'), countEl = $('.bar .count'), badgeLayer = $('.badges'), toastEl = $('.toast');
      (document.documentElement || document.body).appendChild(host);

      // ---------- 狀態 ----------
      var mode = 'element';
      var hovered = null;
      var drag = null;
      var pending = null;
      var swallowClick = false;
      var hiddenForShot = false;
      var restoreTimer = 0;
      var toastTimer = 0;
      var pins = [];
      var known = {};
      var flashing = {};
      var raf = 0;
      var listeners = [];

      function on(target, type, fn, opts) {
        target.addEventListener(type, fn, opts);
        listeners.push([target, type, fn, opts]);
      }

      // ---------- 工具 ----------
      function clean(text, limit) {
        return String(text || '').replace(/\s+/g, ' ').trim().slice(0, limit);
      }
      function rectOf(el) {
        var r = el.getBoundingClientRect();
        return { x: r.left, y: r.top, w: r.width, h: r.height };
      }
      function round(r) {
        return { x: Math.round(r.x * 10) / 10, y: Math.round(r.y * 10) / 10, w: Math.round(r.w * 10) / 10, h: Math.round(r.h * 10) / 10 };
      }
      function parseSrc(el) {
        var raw = el && el.getAttribute && el.getAttribute('data-src');
        if (!raw) { return null; }
        var m = raw.match(/^(.*):(\d+):(\d+)$/);
        if (!m) { return null; }
        return { raw: raw, file: m[1], line: Number(m[2]), col: Number(m[3]), comp: el.getAttribute('data-c') || '' };
      }
      function sameSrc(raw) {
        try { return Array.prototype.slice.call(document.querySelectorAll('[data-src="' + CSS.escape(raw) + '"]')); }
        catch (e) { return []; }
      }
      function unique(selector) {
        try { return document.querySelectorAll(selector).length === 1; } catch (e) { return false; }
      }
      function cssPath(el) {
        if (!el || el.nodeType !== 1) { return ''; }
        var parts = [];
        var node = el;
        for (var depth = 0; node && node.nodeType === 1 && node !== document.documentElement && depth < 7; depth += 1) {
          var tag = node.tagName.toLowerCase();
          if (node.id && node.id.length < 64 && !/^\d/.test(node.id)) {
            var idSel = tag + '#' + CSS.escape(node.id);
            if (unique(idSel)) { parts.unshift(idSel); return parts.join(' > '); }
          }
          var seg = tag;
          var classes = Array.prototype.slice.call(node.classList || []).filter(function (c) {
            return /^[A-Za-z_][\w-]*$/.test(c) && c.length < 40;
          }).slice(0, 2);
          if (classes.length) { seg += '.' + classes.join('.'); }
          var parent = node.parentElement;
          if (parent) {
            var siblings = Array.prototype.filter.call(parent.children, function (c) { return c.tagName === node.tagName; });
            if (siblings.length > 1) { seg += ':nth-of-type(' + (siblings.indexOf(node) + 1) + ')'; }
          }
          parts.unshift(seg);
          if (unique(parts.join(' > '))) { break; }
          node = parent;
        }
        return parts.join(' > ');
      }
      function label(el) {
        var src = parseSrc(el);
        if (src) { return (src.comp ? src.comp + ' · ' : '') + src.file + ':' + src.line; }
        var text = el.tagName.toLowerCase();
        if (el.id) { text += '#' + el.id; }
        var classes = Array.prototype.slice.call(el.classList || []).slice(0, 2);
        if (classes.length) { text += '.' + classes.join('.'); }
        return text;
      }
      function styleSnapshot(el) {
        try {
          var cs = getComputedStyle(el);
          return STYLE_PROPS.map(function (k) { return k + ':' + cs.getPropertyValue(k); })
            .filter(function (s) { return !/:(\s*|none|normal|auto|0px)$/.test(s); }).join('; ').slice(0, 1800);
        } catch (e) { return ''; }
      }
      function nearestText(el) {
        var row = el.closest && el.closest('tr, li, article, [role="row"]');
        if (row && row.children.length > 1) {
          var cells = Array.prototype.map.call(row.children, function (c) { return clean(c.textContent, 80); })
            .filter(Boolean).join(' · ');
          if (cells) { return clean(cells, 200); }
        }
        var node = row || el;
        for (var i = 0; node && i < 4; i += 1) {
          var t = clean(node.innerText || node.textContent, 200);
          if (t) { return t; }
          node = node.parentElement;
        }
        return '';
      }
      function pick(x, y) {
        var stack = document.elementsFromPoint(x, y);
        for (var i = 0; i < stack.length; i += 1) {
          var el = stack[i];
          if (el === host || el === document.documentElement) { continue; }
          if (hasDataSrc) {
            var stamped = el.closest('[data-src]');
            if (stamped) { return stamped; }
          }
          return el;
        }
        return null;
      }
      function placeBox(box, r) {
        box.style.display = 'block';
        box.style.left = r.x + 'px';
        box.style.top = r.y + 'px';
        box.style.width = Math.max(0, r.w) + 'px';
        box.style.height = Math.max(0, r.h) + 'px';
      }
      function placeTip(text, r) {
        tip.textContent = text;
        tip.style.display = 'block';
        var top = r.y - 22;
        if (top < 4) { top = r.y + r.h + 4; }
        tip.style.left = Math.max(4, Math.min(r.x, innerWidth - 240)) + 'px';
        tip.style.top = Math.max(4, Math.min(top, innerHeight - 24)) + 'px';
      }
      function showToast(text) {
        if (!text) { return; }
        toastEl.textContent = text;
        toastEl.classList.add('show');
        clearTimeout(toastTimer);
        toastTimer = setTimeout(function () { toastEl.classList.remove('show'); }, 1800);
      }
      function emit(message) {
        message.nonce = NONCE;
        log('SCOPE:PIN:' + JSON.stringify(message));
      }

      // ---------- 模式 ----------
      function setMode(next) {
        mode = next;
        cancelNote();
        hl.style.display = 'none';
        tip.style.display = 'none';
        sel.style.display = 'none';
        Array.prototype.forEach.call(bar.querySelectorAll('button[data-m]'), function (b) {
          b.classList.toggle('on', b.getAttribute('data-m') === mode);
        });
      }

      // ---------- 批註輸入 ----------
      function openNote(target, r, what) {
        pending = target;
        hovered = null;
        noteWhat.textContent = what;
        note.style.display = 'block';
        var w = 300, h = note.offsetHeight || 110;
        var left = Math.max(8, Math.min(r.x, innerWidth - w - 8));
        var top = r.y + r.h + 8;
        if (top + h > innerHeight - 8) { top = r.y - h - 8; }
        if (top < 8) { top = Math.max(8, Math.min(innerHeight - h - 8, r.y + 8)); }
        note.style.left = left + 'px';
        note.style.top = top + 'px';
        textarea.value = '';
        setTimeout(function () { textarea.focus(); }, 0);
      }
      function cancelNote() {
        pending = null;
        note.style.display = 'none';
        textarea.value = '';
        sel.style.display = 'none';
      }
      function common() {
        return {
          type: 'create',
          url: location.href,
          page: location.pathname,
          viewport: innerWidth + '×' + innerHeight,
          viewportW: innerWidth,
          viewportH: innerHeight
        };
      }
      function elementPayload(el) {
        var p = common();
        p.kind = 'element';
        var src = parseSrc(el);
        if (src) {
          var same = sameSrc(src.raw);
          p.file = src.file; p.line = src.line; p.col = src.col;
          if (src.comp) { p.comp = src.comp; }
          p.occ = Math.max(0, same.indexOf(el));
          p.total = Math.max(1, same.length);
        }
        p.selector = cssPath(el);
        p.rowText = nearestText(el);
        p.box = round(rectOf(el));
        p.styles = styleSnapshot(el);
        return p;
      }
      function regionPayload(rect) {
        var p = common();
        p.kind = 'region';
        p.area = round(rect);
        // 範圍底：由框中心那個元素往上找，第一個完全包住框的（容忍 1px）。
        var cx = rect.x + rect.w / 2, cy = rect.y + rect.h / 2;
        var start = pick(cx, cy) || document.body;
        var anchorEl = null;
        for (var node = start; node && node.nodeType === 1; node = node.parentElement) {
          var r = node.getBoundingClientRect();
          if (r.left <= rect.x + 1 && r.top <= rect.y + 1 && r.right >= rect.x + rect.w - 1 && r.bottom >= rect.y + rect.h - 1) {
            anchorEl = node;
            break;
          }
        }
        if (anchorEl && hasDataSrc && !parseSrc(anchorEl)) {
          anchorEl = anchorEl.closest('[data-src]') || anchorEl;
        }
        if (!anchorEl) { anchorEl = document.body || document.documentElement; }
        var anchorSrc = parseSrc(anchorEl);
        p.anchor = { selector: cssPath(anchorEl), tag: anchorEl.tagName.toLowerCase() };
        if (anchorSrc) {
          p.anchor.file = anchorSrc.file; p.anchor.line = anchorSrc.line; p.anchor.col = anchorSrc.col;
          if (anchorSrc.comp) { p.anchor.comp = anchorSrc.comp; }
          p.anchor.occ = Math.max(0, sameSrc(anchorSrc.raw).indexOf(anchorEl));
        }
        // 框內：最淺一層、大部分落在框內的元素，同類合併成 n。
        var inside = [];
        var groups = {};
        var queue = Array.prototype.slice.call(anchorEl.children);
        for (var guard = 0; queue.length && guard < 800; guard += 1) {
          var el = queue.shift();
          if (el === host) { continue; }
          var b = el.getBoundingClientRect();
          if (b.width === 0 && b.height === 0) { queue.push.apply(queue, el.children); continue; }
          var ox = Math.max(0, Math.min(b.right, rect.x + rect.w) - Math.max(b.left, rect.x));
          var oy = Math.max(0, Math.min(b.bottom, rect.y + rect.h) - Math.max(b.top, rect.y));
          if (ox * oy === 0) { continue; }
          var src = parseSrc(el);
          var mostlyIn = ox * oy >= 0.6 * b.width * b.height;
          if (!mostlyIn || (hasDataSrc && !src)) { queue.push.apply(queue, el.children); continue; }
          var key = src ? src.raw : (el.tagName + '.' + Array.prototype.slice.call(el.classList || []).slice(0, 2).join('.'));
          if (groups[key]) { groups[key].n += 1; continue; }
          var item = { n: 1, selector: cssPath(el) };
          if (src) { item.file = src.file; item.line = src.line; if (src.comp) { item.comp = src.comp; } }
          else { item.comp = label(el); }
          groups[key] = item;
          inside.push(item);
        }
        p.inside = inside.slice(0, 10);
        var ar = anchorEl.getBoundingClientRect();
        p.rel = ar.width && ar.height
          ? { x: (rect.x - ar.left) / ar.width, y: (rect.y - ar.top) / ar.height, w: rect.w / ar.width, h: rect.h / ar.height }
          : { x: 0, y: 0, w: 1, h: 1 };
        p.styles = styleSnapshot(anchorEl);
        return p;
      }
      function submit() {
        var text = textarea.value.trim();
        if (!pending || !text) { return; }
        var payload;
        try {
          payload = pending.kind === 'region' ? regionPayload(pending.rect) : elementPayload(pending.el);
        } catch (e) {
          showToast('讀唔到呢個位置：' + e);
          return;
        }
        payload.text = text.slice(0, 2000);
        cancelNote();
        hl.style.display = 'none';
        tip.style.display = 'none';
        // 藏起整個 overlay，等畫面真的換了一格（兩個 rAF）才通知 Scope 截圖。
        hiddenForShot = true;
        host.style.display = 'none';
        requestAnimationFrame(function () {
          requestAnimationFrame(function () {
            emit(payload);
            clearTimeout(restoreTimer);
            restoreTimer = setTimeout(restore, 300);
          });
        });
      }
      function restore() {
        clearTimeout(restoreTimer);
        if (hiddenForShot) {
          hiddenForShot = false;
          host.style.display = 'block';
        }
      }

      // ---------- 標記 ----------
      function resolveSelector(s) {
        if (!s) { return null; }
        try { return document.querySelector(s); } catch (e) { return null; }
      }
      function badgePoint(pin) {
        if (pin.kind === 'region') {
          var a = resolveSelector(pin.anchorSelector);
          if (a && pin.rel) {
            var ar = a.getBoundingClientRect();
            return { x: ar.left + pin.rel.x * ar.width, y: ar.top + pin.rel.y * ar.height };
          }
        } else {
          var el = resolveSelector(pin.selector);
          if (el) { var r = el.getBoundingClientRect(); return { x: r.left, y: r.top }; }
        }
        return pin.rect ? { x: pin.rect.x, y: pin.rect.y } : null;
      }
      function drawBadges() {
        raf = 0;
        badgeLayer.textContent = '';
        var open = 0;
        pins.forEach(function (pin) {
          var isOpen = pin.status === 'open';
          if (isOpen) { open += 1; }
          var flash = flashing[pin.id];
          if (!isOpen && !flash) { return; }
          var pt = badgePoint(pin);
          if (!pt || pt.x < -40 || pt.y < -40 || pt.x > innerWidth + 40 || pt.y > innerHeight + 40) { return; }
          var b = document.createElement('div');
          b.className = 'badge' + (isOpen ? '' : ' done') + (flash === 'fade' ? ' fade' : '');
          b.textContent = (isOpen ? '' : '✓ ') + pin.id;
          b.title = pin.id + ' · ' + pin.status + '\n' + pin.text;
          b.style.left = Math.max(4, pt.x) + 'px';
          b.style.top = Math.max(10, pt.y) + 'px';
          badgeLayer.appendChild(b);
        });
        countEl.textContent = String(open);
      }
      function schedule() {
        if (!raf) { raf = requestAnimationFrame(drawBadges); }
      }
      function sync(next, toast) {
        var list = Array.isArray(next) ? next : [];
        list.forEach(function (pin) {
          var before = known[pin.id];
          if (before === 'open' && pin.status !== 'open') {
            flashing[pin.id] = 'show';
            setTimeout(function () { flashing[pin.id] = 'fade'; schedule(); }, 2200);
            setTimeout(function () { delete flashing[pin.id]; schedule(); }, 3000);
          }
          known[pin.id] = pin.status;
        });
        pins = list;
        restore();
        showToast(toast);
        schedule();
      }

      // ---------- 事件 ----------
      on(catcher, 'mousemove', function (e) {
        if (pending) { return; }
        if (mode === 'element') {
          var el = pick(e.clientX, e.clientY);
          hovered = el;
          if (!el) { hl.style.display = 'none'; tip.style.display = 'none'; return; }
          var r = rectOf(el);
          placeBox(hl, r);
          placeTip(label(el), r);
        } else if (drag) {
          var x = Math.min(drag.x, e.clientX), y = Math.min(drag.y, e.clientY);
          drag.rect = { x: x, y: y, w: Math.abs(e.clientX - drag.x), h: Math.abs(e.clientY - drag.y) };
          placeBox(sel, drag.rect);
        }
      });
      on(catcher, 'mouseleave', function () {
        if (mode === 'element' && !pending) { hl.style.display = 'none'; tip.style.display = 'none'; }
      });
      on(catcher, 'mousedown', function (e) {
        e.preventDefault();
        e.stopPropagation();
        // 點外面 = 取消輸入；接著那一下 click 不可以又開一個新的。
        if (pending) { cancelNote(); hl.style.display = 'none'; tip.style.display = 'none'; swallowClick = true; return; }
        swallowClick = false;
        if (mode === 'region' && e.button === 0) {
          drag = { x: e.clientX, y: e.clientY, rect: null };
        }
      });
      on(catcher, 'mouseup', function (e) {
        e.preventDefault();
        e.stopPropagation();
        if (mode !== 'region' || !drag) { return; }
        var rect = drag.rect;
        drag = null;
        if (!rect || rect.w < 6 || rect.h < 6) { sel.style.display = 'none'; return; }
        openNote({ kind: 'region', rect: rect }, rect, '範圍 ' + Math.round(rect.w) + '×' + Math.round(rect.h));
        sel.style.display = 'block';
      });
      on(catcher, 'click', function (e) {
        e.preventDefault();
        e.stopPropagation();
        if (swallowClick) { swallowClick = false; return; }
        if (mode !== 'element' || pending) { return; }
        var el = hovered || pick(e.clientX, e.clientY);
        if (!el) { return; }
        var r = rectOf(el);
        placeBox(hl, r);
        tip.style.display = 'none';
        openNote({ kind: 'element', el: el }, r, label(el));
      });
      on(bar, 'click', function (e) {
        var t = e.target;
        if (!t || !t.getAttribute) { return; }
        if (t.getAttribute('data-x')) { close(); return; }
        var m = t.getAttribute('data-m');
        if (m) { setMode(m); }
      });
      on(note, 'mousedown', function (e) { e.stopPropagation(); });
      on(note, 'keydown', function (e) {
        e.stopPropagation();
        if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); submit(); }
        else if (e.key === 'Escape') { e.preventDefault(); cancelNote(); hl.style.display = 'none'; }
      });
      on(note, 'keyup', function (e) { e.stopPropagation(); });
      on(note, 'keypress', function (e) { e.stopPropagation(); });
      on(window, 'keydown', function (e) {
        if (e.key !== 'Escape' || e.isComposing) { return; }
        if (pending) { cancelNote(); hl.style.display = 'none'; }
        else { close(); }
        e.preventDefault();
        e.stopPropagation();
      }, true);
      on(window, 'scroll', schedule, true);
      on(window, 'resize', schedule);

      function destroy() {
        clearTimeout(restoreTimer);
        clearTimeout(toastTimer);
        if (raf) { cancelAnimationFrame(raf); }
        listeners.forEach(function (l) { l[0].removeEventListener(l[1], l[2], l[3]); });
        listeners = [];
        host.remove();
        if (window.__scopePinApi === api) { delete window.__scopePinApi; }
      }
      function close() {
        destroy();
        emit({ type: 'close' });
      }

      var api = { sync: sync, destroy: destroy, mode: function () { return mode; } };
      Object.defineProperty(window, '__scopePinApi', { value: api, configurable: true, writable: true, enumerable: false });
      setMode('element');
      sync(initialPins, null);
      return 'on';
    }
    """#
}
