#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// CEF 引擎的生命週期。
///
/// 這一層是 Swift 與 CEF 之間唯一的介面。Swift 看不到任何 CEF 型別、
/// 看不到 C++、也看不到 `CefRefPtr` 的記憶體模型 —— 那些全部留在
/// `ScopeEngine.mm` 裡面。
///
/// 為什麼不用 Swift 直接呼叫 CEF 的 C API：做得到，但會把 ref-counting
/// 與 callback 的執行緒假設帶進 Swift，換來的是更難查的 crash。
@interface ScopeEngine : NSObject

/// 載入 framework 並呼叫 `CefInitialize`。
///
/// 必須在主執行緒、`NSApplication` 已建立、且尚未進入 `app.run()` 之前呼叫。
/// 若回傳 YES，之後必須在程式結束前呼叫 `+shutdown`。
+ (BOOL)startWithCachePath:(NSString *)cachePath
                    locale:(nullable NSString *)locale;

/// 跑 CEF 的訊息泵，阻塞到 app 結束。
///
/// 這**不是** `[NSApp run]` 的等價品：CEF 的文件寫明「用它取代 app 自己提供的
/// 訊息泵」。實測差別是決定性的 —— 用 `[NSApp run]` 時 `CreateBrowser` 回 true，
/// 但 `OnAfterCreated` 永遠不會來（工作排在 CEF 的 UI thread 佇列上，沒有人抽）；
/// 改用這個之後 browser 正常建立。
///
/// macOS 上它內部會驅動 Cocoa 的 run loop，所以視窗、選單、事件都照常運作。
+ (void)runMessageLoop;

/// 呼叫 `CefShutdown`。必須在主執行緒，且 app 即將結束時。
+ (void)shutdown;

+ (BOOL)isRunning;

/// 診斷用：把「編譯期版本（標頭）」與「執行期版本（framework）」並列。
///
/// 兩個版本必須一致。不一致代表 vendor/cef 換過但 wrapper 沒重編，
/// 這種情況下 CEF 會用 API hash 檢查直接 crash，而且在 crash 之前
/// 完全看不出原因。
+ (NSString *)versionString;

/// CEF 自己的 log（含子進程啟動失敗的訊息）。用於診斷。
+ (NSString *)logPath;

/// 由啟動到現在，renderer 進程非正常結束的次數（`OnRenderProcessTerminated`）。
///
/// 為什麼需要這個：主進程活著不代表沒有問題。renderer 崩了之後 CEF 會顯示
/// 「Aw, Snap!」或自動重載，主進程一切正常 —— 只看「app 有冇死」會漏掉這一整類
/// 失敗。長時間 soak 必須把這個數字算進驗收，否則「30 分鐘無 crash」可能只是
/// 「30 分鐘內主進程冇死」。
///
/// 這是 monotonic 計數，不會歸零。
+ (NSInteger)rendererTerminationCount;

@end

#pragma mark - 瀏覽器視圖

@class ScopeBrowserView;

/// 右鍵選單情境的鍵。
///
/// 用常數而不是字串字面值：同一個鍵會在 ObjC++ 寫入、在 Swift 讀取，
/// 兩邊各寫一次字串就一定會有一天打錯，而打錯的症狀是「情境永遠是空的，
/// 選單永遠不出現連結項目」—— 看起來像 CEF 沒有把網址給我們。
extern NSString *const ScopeContextMenuKeyLinkURL;
extern NSString *const ScopeContextMenuKeyImageURL;
/// 右鍵位置（view 座標，NSNumber）。「檢查元素」用它決定要檢查哪個節點。
extern NSString *const ScopeContextMenuKeyX;
extern NSString *const ScopeContextMenuKeyY;

/// 從 CEF 回報給殼層的事件。
///
/// 全部在主執行緒回報。CEF 的 browser process UI thread 在 macOS 上就是
/// 主執行緒，所以不需要再 hop 一次 —— 但這也意味著這些方法裡面不可以做
/// 任何慢操作，否則會直接卡住整個 Web 引擎。
/// 全部方法都是 @required（沒有 @optional）。
///
/// 理由：ObjC 呼叫 @optional 方法前必須自己 `respondsToSelector:`，忘了寫就是
/// `unrecognized selector` 直接拋例外 —— 實測在 `OnAfterCreated` 上撞過一次。
/// 兩邊都是我們的程式碼，與其依賴執行期檢查，不如讓編譯器要求全部實作。
@protocol ScopeBrowserViewDelegate <NSObject>
- (void)scopeBrowserDidStartLoading:(ScopeBrowserView *)view;
- (void)scopeBrowserDidFinishLoading:(ScopeBrowserView *)view;
- (void)scopeBrowser:(ScopeBrowserView *)view didChangeTitle:(nullable NSString *)title;
- (void)scopeBrowser:(ScopeBrowserView *)view didChangeURL:(nullable NSString *)url;
- (void)scopeBrowser:(ScopeBrowserView *)view didFailLoadWithMessage:(NSString *)message;
/// 瀏覽器真的建立完成（`OnAfterCreated`）。在這之前 `loadURLString:` 只會排隊。
- (void)scopeBrowserDidCreate:(ScopeBrowserView *)view;
/// 瀏覽器已完全關閉（`OnBeforeClose`）。之後才可以安全銷毀這個 view。
- (void)scopeBrowserDidClose:(ScopeBrowserView *)view;

/// renderer 進程非正常結束（崩潰、被 OOM killer 殺、launch 失敗）。
///
/// `status` 是 `cef_termination_status_t`（1=非零退出、2=被殺、3=segfault、
/// 4=OOM、5=launch failed）；`errorCode` 是 Chrome「Aw, Snap!」頁會顯示的碼。
- (void)scopeBrowser:(ScopeBrowserView *)view
    didTerminateRendererWithStatus:(NSInteger)status
                         errorCode:(NSInteger)errorCode
                           message:(NSString *)message;

/// 右鍵選單：要**插在 CEF 預設項目之前**的自訂項目。
///
/// - 回傳空陣列 → 一個都不插，CEF 的預設選單（剪下／複製／貼上／上一頁…）
///   原樣顯示。我們只補 CEF 沒有提供的東西，不重寫那一組：編輯命令的正確性
///   由 Chromium 負責，重寫等於自己養一批沒有人驗過的貼上 bug。
/// - 每個元素是 `@{@"command": NSNumber, @"title": NSString, @"enabled": NSNumber}`。
///   `command` 必須落在 26500…28500（CEF 的 user 區間），見 `ContextMenuCommand`。
///
/// 為甚麼用 `NSDictionary` 而不是 C++ 型別：這是 Swift 與 ObjC++ 之間唯一
/// 能直通的容器。而且它逼我們在邊界上把「引擎給的事實」攤平成一份
/// 可以記錄、可以斷言的資料 —— 這正是 C1 想要的那條分界線。
///
/// 在 UI 執行緒（＝主執行緒）呼叫。回傳之後 CEF 立刻建立選單，
/// 所以這裡不可以做慢操作。
- (NSArray<NSDictionary<NSString *, id> *> *)scopeBrowser:(ScopeBrowserView *)view
                             contextMenuItemsForContext:(NSDictionary<NSString *, id> *)context;

/// 使用者選了一個**自訂**項目。回 YES 代表已處理；CEF 的預設項目不會經過這裡。
///
/// `context` 與上面那次呼叫拿到的是同一個快照（CEF 文件保證 `params` 的值相同），
/// 所以執行時用的網址與選單顯示時看到的必定是同一個 —— 這一點很重要：
/// 若兩邊各自重新讀一次，遇到「選單開著的時候頁面換了」就會用錯網址。
- (BOOL)scopeBrowser:(ScopeBrowserView *)view
    performContextMenuCommand:(NSInteger)command
                       context:(NSDictionary<NSString *, id> *)context;

/// 頁面要求開新視窗／新分頁（`target="_blank"`、`window.open()`）。
///
/// 回 YES 代表由殼層處理（CEF 不再自己開一個 popup 視窗）。
/// `url` 有可能是空字串：`window.open()` 不帶網址、之後才 `document.write`
/// 的寫法。那種情況殼層無事可做，但仍要回 YES 取消 CEF 的 popup 視窗 ——
/// 我們沒有能力讓一個原生 popup 視窗融入 tab strip。
- (BOOL)scopeBrowser:(ScopeBrowserView *)view
      openURLInNewTab:(NSString *)url
           foreground:(BOOL)foreground;

/// 頁內搜尋的結果（`CefFindHandler::OnFindResult`）。
///
/// `identifier` 是 CEF 給這次搜尋的遞增編號；同一次搜尋會回報多次
/// （`finalUpdate == NO` 之後還有），所以殼層要能忍受重複。
/// `activeMatchOrdinal` 是**1 起算**的位置，`count == 0` 時是 0。
- (void)scopeBrowser:(ScopeBrowserView *)view
    didFindWithIdentifier:(NSInteger)identifier
                    count:(NSInteger)count
              activeMatch:(NSInteger)activeMatchOrdinal
                    final:(BOOL)finalUpdate;

/// 下載要開始了：回傳完整目的地路徑（含檔名）。回 `nil` 代表取消這次下載。
///
/// 為甚麼由 Swift 決定路徑：`~/Downloads` 的位置、同名後綴、沙盒以外的
/// 目錄存在與否，全部是 Foundation 的事。這一層只負責問與答。
- (nullable NSString *)scopeBrowser:(ScopeBrowserView *)view
    destinationForDownloadWithID:(uint32_t)downloadID
                    suggestedName:(NSString *)suggestedName
                              url:(NSString *)url;

/// 下載進度。`totalBytes` / `speed` 為負代表未知（**不是 0**）。
///
/// 可能在 `destinationForDownload...` **之前**就到（CEF 文件明言），
/// 所以實作要容忍未知的 id。
- (void)scopeBrowser:(ScopeBrowserView *)view
    didUpdateDownloadWithID:(uint32_t)downloadID
                 currentPath:(NSString *)currentPath
               receivedBytes:(int64_t)receivedBytes
                  totalBytes:(int64_t)totalBytes
                       speed:(int64_t)speed
                    isActive:(BOOL)isActive
                  isComplete:(BOOL)isComplete
                  isCanceled:(BOOL)isCanceled;
@end

/// 一個 CEF 瀏覽器的宿主視圖（windowed 模式，不是 OSR）。
///
/// 這個 view 本身不是 CEF 的 view，而是它的**父視圖**：`CreateBrowser` 之後
/// CEF 會把自己建立的原生 view 掛進來，尺寸跟隨這裡。所以殼層任何移除／隱藏／
/// 移動的動作都只會動到這個容器，不會直接干擾 CEF 的視圖樹。
///
/// 為什麼是 windowed 而不是 OSR：OSR 等於自己實作輸入法。見 M1 計劃 D4。
@interface ScopeBrowserView : NSView

@property (nonatomic, weak, nullable) id<ScopeBrowserViewDelegate> delegate;

/// 引擎已就緒且 `OnAfterCreated` 已回報。
@property (nonatomic, readonly) BOOL isBrowserCreated;

/// CEF 給這個瀏覽器的 id（`CefBrowser::GetIdentifier()`）。未建立時 0。
///
/// M2 的歸因主鍵：renderer 報上來的握手訊息帶的是同一個 id，用它可以由
/// 「一堆 pid」回到「哪個 tab」。見 `include/ScopeObservation.h`。
@property (nonatomic, readonly) NSInteger browserIdentifier;

@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;

/// 最近一次由頁面回報的標題與網址（未建立時為 nil）。
@property (nonatomic, readonly, copy, nullable) NSString *pageTitle;
@property (nonatomic, readonly, copy, nullable) NSString *pageURL;

/// 建立瀏覽器。必須在 `CefInitialize` 成功之後、主執行緒呼叫。
/// 重複呼叫會被忽略，所以「建立」是幂等的。
- (void)createBrowserIfNeeded;

/// 載入網址。瀏覽器未建立時會先排隊，`OnAfterCreated` 之後自動送出。
- (void)loadURLString:(NSString *)urlString;
- (void)reload;
/// 重載並繞過快取（等同 Chrome 的 ⇧⌘R）。
///
/// C2 用它做對照：同一個頁面「軟重載」與「硬重載」收到的 bytes 應該不同，
/// 若兩者一樣，代表我們的記帳根本沒有跟著真的網路流量走。
- (void)reloadIgnoringCache;
- (void)stopLoading;
- (void)goBack;
- (void)goForward;

/// 開 Chromium 的 DevTools（獨立原生視窗）。已開著就帶到前面。
- (void)showDevTools;
/// 同上，並檢查 `point`（view 座標，CEF 的 `inspect_element_at`）那個元素。
- (void)showDevToolsInspectingPoint:(NSPoint)point;

/// 手機視口模擬（M6 M1，CDP `Emulation.*`）。browser 未建立時先記下，
/// `OnAfterCreated` 補做。`userAgent` 空字串 = 不覆寫。
- (void)setViewportEmulationWidth:(NSInteger)width
                           height:(NSInteger)height
                deviceScaleFactor:(double)scale
                           mobile:(BOOL)mobile
                        userAgent:(NSString *)userAgent
                            touch:(BOOL)touch;
/// 回復桌面視口。
- (void)clearViewportEmulation;

/// 非同步關閉。收到 `scopeBrowserDidClose:` 之後才算真的結束。
- (void)closeBrowser;

/// `OnBeforeClose` 是否已經到了 —— 也就是引擎真的放掉了這個 browser。
///
/// 為甚麼要有這個：`closeBrowser` 是非同步的，回傳時 renderer **仍然活著**。
/// 「畫面沒有了」與「記憶體還了」是兩件事，而 M3 的休眠整個前提是後者。
/// 沒有這個旗標就只能靠「renderer pid 消失了沒有」由外部推論。
@property (nonatomic, readonly) BOOL didClose;

/// 目前這一頁是不是 **POST 的結果**（`CefNavigationEntry::HasPostData`）。
///
/// 為甚麼要有它：這一頁的網址帶著一份表單內容，重新載入等於重送（或者 404）。
/// 休眠的本質就是「關掉再重新載入」，所以這種頁面**不可以**休眠。
///
/// 只回「有／沒有」。「問不到」由呼叫者處理 —— `GetVisibleNavigationEntry`
/// 在 `about:blank`、剛導航、browser 剛建立時是 null，那時回 NO，
/// 而 shell 那一層會用「沒有答案」而不是「安全」來對待它（見
/// `GuardAnswers`：`.unknown` 在決策上等於不休眠）。
///
/// 必須在 UI 執行緒呼叫。
@property (nonatomic, readonly) BOOL hasPostDataNavigation;

/// 現在有沒有「看得見的導航紀錄」可以問。
///
/// 為甚麼要多一個屬性：`hasPostDataNavigation` 在**問不到**的時候回 `NO`，
/// 而 `NO` 與「問到了，而且不是 POST」在呼叫者眼中是同一個值 —— 那正是
/// 「把不知道當成安全」。有了這一條，呼叫者可以三分：
/// 問不到 → `.unknown`，問到而且有 POST → `.unsafe`，其餘 → `.safe`。
@property (nonatomic, readonly) BOOL hasVisibleNavigationEntry;

/// 有 JS 對話盒（`alert`／`confirm`／`prompt`）正開著。
///
/// 為甚麼由我們自己畫：CEF 的預設對話盒會 `runModal` **卡住主執行緒**
/// （休眠掃描、心跳、逾時全部在那裡），而且它不通知我們「開了」或「關了」。
/// 而「有 modal 開著」正是休眠的關鍵守衛 —— `CloseBrowser` 遇上 modal
/// 會靜靜地不完成，於是那個分頁永遠不會休眠，每 30 秒重試一次。
@property (nonatomic, readonly) BOOL hasOpenJSDialog;

/// 這個 browser 出現過幾次 JS 對話盒（單調遞增）。
///
/// 診斷用：「守衛說有 modal」與「真的有一個 modal」不可以只靠同一個旗標
/// 自證，所以另外記一個只會增加的次數。
@property (nonatomic, readonly) NSInteger jsDialogCount;

/// 按掉現在那一個 JS 對話盒（等於使用者按第一個按鈕）。
///
/// 診斷用。產品沒有這個入口 —— 使用者按按鈕。
- (void)dismissOpenJSDialog;

/// 診斷：`CefBrowserHost::WasHidden`。
///
/// **產品程式碼沒有用它**（分頁切換目前靠 view 的隱藏）。M3 C0 要回答的問題是
/// 「只告訴引擎『這個分頁看不見』，renderer 的 footprint 會不會降」——
/// 如果會，休眠就不必關掉 browser，整個設計可以便宜一個量級。
- (void)setBrowserHidden:(BOOL)hidden;

/// 頁內搜尋。`findNext == NO` 代表開一個**新**搜尋（換字、或重新打開 find bar），
/// `YES` 代表在同一個搜尋裡前後跳。
///
/// 傳空字串等於停止搜尋（CEF 的語義），但殼層仍然應該走 `stopFinding`，
/// 因為那個會連高亮一起清掉。
- (void)findText:(NSString *)text
         forward:(BOOL)forward
       matchCase:(BOOL)matchCase
        findNext:(BOOL)findNext;

/// 停止搜尋。`clearSelection: YES` 會把頁面上的高亮一起清掉（ESC 要的就是這個）。
- (void)stopFindingWithSelectionCleared:(BOOL)clearSelection;

/// 取消一次下載（`CefDownloadItemCallback::Cancel`）。
///
/// 找不到那個 id 就靜默——下載可能已經完成，而「已完成的下載取消失敗」
/// 不是錯誤，只是遲了一步。
- (void)cancelDownloadWithID:(uint32_t)downloadID;

#pragma mark Agent 原生輸入（M5 M2）

/// 合成輸入**直接**交給 `CefBrowserHost`（`SendMouse*Event`／`SendKeyEvent`），
/// 不經 `NSApplication.sendEvent` —— 所以永遠不會被當成人類的 Takeover。
/// 座標是 view 座標（左上為原點，CSS px = DIP）。browser 未建立時回 `NO`。

/// 移到 (x, y) 再按下／放開左鍵。
- (BOOL)sendMouseClickAtX:(NSInteger)x y:(NSInteger)y clickCount:(NSInteger)clickCount;

/// 在 (x, y) 送一次滾輪。delta 用 CEF 的語義（正 deltaY = 向上捲）。
- (BOOL)sendMouseWheelAtX:(NSInteger)x y:(NSInteger)y deltaX:(NSInteger)deltaX deltaY:(NSInteger)deltaY;

/// RAWKEYDOWN →（`character != 0` 時）CHAR → KEYUP。`modifiers` 是 `cef_event_flags_t`。
- (BOOL)sendKeyPressWithWindowsKeyCode:(NSInteger)windowsKeyCode
                         nativeKeyCode:(NSInteger)nativeKeyCode
                             character:(uint16_t)character
                             modifiers:(uint32_t)modifiers;

/// 逐個 UTF-16 code unit 送 `KEYEVENT_CHAR`（等同打字，經過頁面的 key 事件）。
- (BOOL)sendTextInput:(NSString *)text;

/// 把鍵盤焦點交給頁面內容。分頁被切換到前景時呼叫。
///
/// **焦點一定要交給 CEF 自己那層 view**（`-cefContentView`），不是交給這個容器。
/// 原因：`RenderWidgetHostViewCocoa` 才是 `NSTextInputClient` 的實作 ——
/// 輸入法（含中文選字窗）、keyDown、mouseDown 全部由它處理。把它上一層的
/// 容器設成 first responder，等於把鍵盤事件交到一個不認識它們的 NSView，
/// 症狀是「打不到字，但完全不報錯」。
- (void)focusContent;

/// CEF 自己建立的原生 view（`GetWindowHandle()`）。未建立時 nil。
///
/// 診斷與焦點管理用。它是這個 view 的子視圖，CEF 建立之後才有。
@property (nonatomic, readonly, nullable) NSView *cefContentView;

#pragma mark 捲動位置回報（M3 C6）

/// 頁面自己回報的捲動位置（原始字串，`Math.round(y*100)/100`）。
///
/// 由頁面裡一個節流的 `scroll` 監聽器送出來，通道是 `console.log('SCOPE:0:…')`。
/// **不是**查詢：我們沒有問，它自己說。
///
/// 為什麼需要「它自己說」：⌘Q 的次序是先關 browser、才寫會話
/// （`ScopeApplication.terminate` → `CEFEngine.closeAllBrowsers()` →
/// `applicationWillTerminate`）。寫入那一刻引擎已經不在，所以那一條路上
/// 「問引擎現在在哪」永遠問不到 —— 只有「一直記著」才行。
///
/// 在 UI 執行緒（＝主執行緒）呼叫。解析留給 Swift 那一層（`ScrollCapture.parse`）：
/// 這一層只負責轉發字串，不判斷它是不是一個合理的數字。
@property (nonatomic, copy, nullable) void (^scrollReportHandler)(NSString *raw);

#pragma mark Console 警告／錯誤（M4 M2）

/// `consoleMessageHandler` 的 `level` 原值（＝ CEF 的 `cef_log_severity_t`；
/// `.mm` 裡有 `static_assert` 釘住兩邊一致）。Swift 看不到 CEF 的 C++ 標頭，
/// 所以在這裡給它一份。
typedef NS_ENUM(NSInteger, ScopeConsoleLevel) {
  ScopeConsoleLevelWarning = 3,
  ScopeConsoleLevelError = 4,
  ScopeConsoleLevelFatal = 5,
};

/// 頁面的 `console.warn`／`console.error`（以及未捕捉的例外）。
///
/// 只轉發 `level >= LOGSEVERITY_WARNING`，`SCOPE:` 內部通道永遠不會到這裡。
/// 轉發之後 CEF 照樣處理那一條訊息（`OnConsoleMessage` 仍然回 false）。
/// 在 UI 執行緒（＝主執行緒）呼叫。
@property (nonatomic, copy, nullable) void (^consoleMessageHandler)
    (NSInteger level, NSString *message, NSString *source, NSInteger line);

#pragma mark CDP（M7 M1）

/// 背景 CDP 事件（`CefDevToolsMessageObserver`，不開 DevTools 視窗）。
///
/// 只轉發 `Runtime.exceptionThrown`、`Runtime.consoleAPICalled`、`Network.requestWillBeSent`、
/// `Network.responseReceived`、`Network.loadingFinished`、`Network.loadingFailed`；
/// `params` 是 CDP 的 UTF-8 JSON 原始 bytes（解析在 Swift 那一層）。在 UI 執行緒（＝主執行緒）呼叫。
@property (nonatomic, copy, nullable) void (^devToolsEventHandler)(NSString *method, NSData *params);

/// 執行一個 CDP 方法（`ExecuteDevToolsMethod`）。成功回 `result` 的 JSON 字串；
/// 失敗、逾時、browser 關閉一律回 nil。`completion` 一定在主執行緒被呼叫一次。
- (void)executeDevToolsMethod:(NSString *)method
                   paramsJSON:(nullable NSString *)paramsJSON
                      timeout:(NSTimeInterval)timeout
                   completion:(void (^)(NSString * _Nullable resultJSON))completion;

#pragma mark 批註模式（M4 M3）

/// 注入的批註 overlay 用 `console.log('SCOPE:PIN:<json>')` 送出的 payload（`PIN:` 之後的部分）。
/// 不驗內容（頁面可以自己寫 console）；解析與「現在是不是批註模式」在 Swift 那一層判斷。
/// 在 UI 執行緒（＝主執行緒）呼叫。
@property (nonatomic, copy, nullable) void (^pinEventHandler)(NSString *payload);

#pragma mark 診斷（不需要螢幕截圖權限）

/// 在頁面的主 frame 執行一段 **JS 表達式**，把 `String(結果)` 交回。
///
/// 通道是 `console.log`：`CefDisplayHandler::OnConsoleMessage` 是 CEF 提供、
/// 唯一可以「由頁面回話給宿主」而不需要 `CefV8Handler` 的雙向通訊。
/// 每一條訊息帶一個 token，所以可以同時有多個未完成的查詢。
///
/// 為什麼需要它：`GetText()` 只拿得到渲染後的文字，拿不到
/// `document.activeElement`、`textarea.value`、`scrollY` —— 而 C2 要驗的
/// 正好是這三樣。沒有這個通道，「打字有沒有進去」只能靠肉眼。
///
/// 2 秒內沒有回覆就回報「(逾時)」，不會讓呼叫者永遠等下去。
- (void)probeJavaScript:(NSString *)expression
             completion:(void (^)(NSString *result))completion;

/// `GetMainFrame()->GetText()` —— 證明 renderer 真的建了 DOM。
- (void)fetchTextWithCompletion:(void (^)(NSString *text))completion;

/// `PrintToPDF` —— 證明 layout 與 paint 都跑過。
- (void)writePDFToPath:(NSString *)path
            completion:(void (^)(BOOL ok, NSString * _Nullable message))completion;

@end

NS_ASSUME_NONNULL_END
