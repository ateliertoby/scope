import Foundation

/// 兩個要問頁面的守衛：有沒有媒體在播、有沒有未提交的使用者輸入。
///
/// 盲點（會誤報安全）：跨來源 iframe，以及由 WebAudio 直接播放的聲音。
/// 表單用 `input`／`change` 監聽器標記，不比對 `defaultValue`：框架以程式設值會大量誤報。
/// 監聽器裝上之前已輸入的內容看不到。
public enum GuardScripts {

    /// 正在播的 `<video>`／`<audio>` 數目；靜音的不算。同源 iframe 最多走訪兩層，避免自我嵌套的無限遞歸。
    public static let mediaExpression = """
    (function(){
      var n = 0;
      function scan(doc, depth) {
        try {
          var list = doc.querySelectorAll('video,audio');
          for (var i = 0; i < list.length; i++) {
            var m = list[i];
            if (!m.paused && !m.ended && m.readyState > 2 && !m.muted) { n++; }
          }
          if (depth < 2) {
            var frames = doc.querySelectorAll('iframe');
            for (var j = 0; j < frames.length; j++) {
              try {
                if (frames[j].contentDocument) { scan(frames[j].contentDocument, depth + 1); }
              } catch (e) {}
            }
          }
        } catch (e) {}
      }
      scan(document, 0);
      return 'playing:' + n;
    })()
    """

    /// 使用者動過、而且仍然有內容的欄位數目。**有副作用**：同時補裝監聽器。
    public static let formExpression = """
    (function(){
      function install(doc) {
        if (!doc || doc.__scopeFormWatch) { return; }
        doc.__scopeFormWatch = 1;
        var mark = function (e) {
          var t = e.target;
          if (t) { t.__scopeDirty = 1; }
          // 內容編輯器的 `input` 事件 target 可能就是編輯區本身（已經處理），
          // 也可能是它裡面的節點 —— 往上找最近的可編輯祖先。
          var p = t;
          while (p && p !== doc) {
            if (p.isContentEditable) { p.__scopeDirty = 1; break; }
            p = p.parentNode;
          }
        };
        try {
          doc.addEventListener('input', mark, true);
          doc.addEventListener('change', mark, true);
        } catch (e) {}
      }

      function meaningful(el) {
        var tag = el.tagName;
        if (tag === 'INPUT') {
          var t = (el.type || 'text').toLowerCase();
          if (t === 'checkbox' || t === 'radio') { return el.checked !== el.defaultChecked; }
          if (t === 'range' || t === 'color' || t === 'file' || t === 'hidden'
              || t === 'submit' || t === 'button' || t === 'reset' || t === 'image') { return false; }
          return (el.value || '').trim() !== '';
        }
        if (tag === 'TEXTAREA') { return (el.value || '').trim() !== ''; }
        if (tag === 'SELECT') {
          var d = 0;
          for (var i = 0; i < el.options.length; i++) {
            if (el.options[i].defaultSelected) { d = i; break; }
          }
          return el.selectedIndex !== d;
        }
        if (el.isContentEditable) {
          return ((el.innerText || el.textContent || '').trim()) !== '';
        }
        return false;
      }

      var n = 0;
      function scan(doc, depth) {
        try {
          install(doc);
          var list = doc.querySelectorAll('input,textarea,select,[contenteditable]');
          for (var i = 0; i < list.length; i++) {
            var el = list[i];
            if (el.__scopeDirty && meaningful(el)) { n++; }
          }
          if (depth < 2) {
            var frames = doc.querySelectorAll('iframe');
            for (var j = 0; j < frames.length; j++) {
              try {
                if (frames[j].contentDocument) { scan(frames[j].contentDocument, depth + 1); }
              } catch (e) {}
            }
          }
        } catch (e) {}
      }
      scan(document, 0);
      return 'form:' + n;
    })()
    """

    /// **看不懂就回 `.unknown`，不回 `.safe`。**
    public static func parseMedia(_ raw: String?) -> GuardVerdict {
        guard let count = count(raw, prefix: "playing:") else { return .unknown }
        return count > 0 ? .unsafe : .safe
    }

    public static func parseForm(_ raw: String?) -> GuardVerdict {
        guard let count = count(raw, prefix: "form:") else { return .unknown }
        return count > 0 ? .unsafe : .safe
    }

    /// 由 `prefix<整數>` 取出非負整數。任何其他形狀 → nil。
    static func count(_ raw: String?, prefix: String) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let digits = trimmed.dropFirst(prefix.count)
        // `Int("+12")` 也會成功，所以逐字檢查。
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }), let value = Int(digits) else {
            return nil
        }
        return value
    }
}
