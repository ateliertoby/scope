import Foundation

/// 兩個要問頁面的守衛：有沒有媒體在播、有沒有使用者打了字但未提交的表單。
///
/// **為甚麼要一個獨立檔案**：這兩段 JS 是字串，而字串最容易「看起來對」。
/// 把它們與解析分開之後，「頁面回了甚麼」與「我們怎麼理解它」各自可以釘在
/// 測試裡 —— 而真機那一半只需要驗「頁面真的答得出這幾句」。
///
/// ## 為甚麼媒體要逐個 `<video>` 看，而不是問「有沒有 audio 輸出」
///
/// CEF 沒有「這個分頁正在發聲」的 API（`CefBrowserHost` 只有 `IsAudioMuted`）。
/// 所以只能問 DOM。而問 DOM 有兩個無法避免的盲點，兩者都寫在這裡而不是留給
/// 日後的人猜：
///
/// - **跨來源 iframe 看不到。** `contentDocument` 對跨來源是 null。YouTube
///   嵌入、廣告位那類播放器在 OOPIF 裡，這一支看不到它們 → 會回「冇嘢播」。
///   那是**不安全的方向**，所以 `HibernationGuard.playingMedia` 的判定必須
///   保守；目前的補救是同一頁的其他跡象（載入中、下載中）與門檻 15 分鐘。
/// - **聲音由 `AudioContext`／WebAudio 直接播的頁面看不到。** 遊戲、某些
///   音樂站是這樣。同樣是不安全的方向。
///
/// ## 為甚麼表單要「裝監聽器」而不是比對 `defaultValue`
///
/// 第一版比對 `el.value !== el.defaultValue`。它在真網站上會大量誤報：
/// React 這類框架用 `node.value = x` 填值（不是 `setAttribute`），而
/// `defaultValue` 反映的是 **HTML 屬性** —— 於是「搜尋框預先填了查詢字」
/// 會被當成「使用者打了字」，那個分頁永遠不會休眠（Google、YouTube、
/// GitHub 全部中招）。
///
/// 改成在文件上裝一個 capture 階段的 `input`／`change` 監聽器：**只有真正
/// 的使用者輸入**會令元素被標記 `__scopeDirty`。程式設值不會。這是唯一
/// 分得開「框架寫的」與「人寫的」的辦法。
///
/// 監聽器在頁面載入完成時裝一次（`BrowserWindowController.wakeDidFinishLoading`
/// 與一般載入那條路都走 `installFormWatch`），探測時順手補裝 —— 兩者都是
/// 同一段 `formExpression`，所以不存在「兩份要同步」的問題。
///
/// 盲點：載入之後才被建立的 iframe、以及**在監聽器裝上之前**就已經打好的字
/// 看不到。前者由探測時補裝解決（探測會走訪 iframe），後者最多損失一個
/// 掃描週期（30 秒）。
public enum GuardScripts {

    /// 有幾個 `<video>`／`<audio>` 正在播（未暫停、未結束、有足夠資料、未靜音）。
    ///
    /// 靜音的不算：靜音的循環背景影片（推廣頁最常見）如果也算「在播」，
    /// 那些頁面永遠不會休眠，而使用者根本沒有在「看」它。代價是喚醒之後
    /// 影片由頭播 —— Chrome 的分頁丟棄也是這樣。
    ///
    /// 走訪兩層同源 iframe。深度 2 是刻意的上限：一個頁面可以嵌自己，
    /// 遞歸會變成無限迴圈。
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

    /// 有幾個欄位是「使用者動過而且現在仍然有內容」。
    ///
    /// 同時負責**裝監聽器**（見上面的說明）。所以它是一個有副作用的探針，
    /// 這一點在檔案開頭已經寫明 —— 純粹的查詢做不到這件事。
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

    /// 媒體那一段的回覆 → 守衛答案。
    ///
    /// **看不懂就回 `.unknown`，不回 `.safe`。** 一個頁面回
    /// `undefined`（`document` 還沒有 body、回覆被別的 console.log 蓋掉）
    /// 與「真的一個 `<video>` 都沒有」在字串上長得不一樣，而兩者的後果差很遠：
    /// 前者休眠下去可能丟掉一段正在播的影片。
    public static func parseMedia(_ raw: String?) -> GuardVerdict {
        guard let count = count(raw, prefix: "playing:") else { return .unknown }
        return count > 0 ? .unsafe : .safe
    }

    /// 表單那一段的回覆 → 守衛答案。
    public static func parseForm(_ raw: String?) -> GuardVerdict {
        guard let count = count(raw, prefix: "form:") else { return .unknown }
        return count > 0 ? .unsafe : .safe
    }

    /// 由 `prefix<整數>` 取出整數。任何其他形狀 → nil。
    ///
    /// 負數也回 nil：這兩個計數器不可能為負，出現負數代表我們讀到的不是
    /// 自己那個回覆（例如頁面自己印了一段同格式的 log）。
    static func count(_ raw: String?, prefix: String) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let digits = trimmed.dropFirst(prefix.count)
        // `Int("12abc")` 是 nil，但 `Int("+12")` 是 12；`+` 不可能是我們寫的。
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }), let value = Int(digits) else {
            return nil
        }
        return value
    }
}
