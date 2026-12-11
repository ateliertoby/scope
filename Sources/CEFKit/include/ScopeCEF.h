#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// CEF 引擎的生命週期。Swift 與 CEF 之間唯一的介面，不向 Swift 暴露 CEF／C++ 型別。
@interface ScopeEngine : NSObject

/// 載入 framework 並呼叫 `CefInitialize`。必須在主執行緒、`NSApplication` 已建立且 run loop 未開始時呼叫。
/// 回 YES 之後，必須在程式結束前呼叫 `+shutdown`。
+ (BOOL)startWithCachePath:(NSString *)cachePath
                    locale:(nullable NSString *)locale;

/// 跑 CEF 的訊息泵，阻塞到 app 結束。
/// 不可以用 `[NSApp run]` 取代：`CreateBrowser` 會回 true，但 `OnAfterCreated` 永遠不會來。
+ (void)runMessageLoop;

/// 必須在主執行緒，且 app 即將結束時呼叫。
+ (void)shutdown;

+ (BOOL)isRunning;

/// 診斷用：並列編譯期（標頭）與執行期（framework）版本。兩者不一致時 CEF 會因 API hash 檢查而 crash。
+ (NSString *)versionString;

+ (NSString *)logPath;

/// renderer 非正常結束的累計次數（monotonic）。renderer 崩潰時主進程仍然正常，只能靠這個數字發現。
+ (NSInteger)rendererTerminationCount;

@end

#pragma mark - 瀏覽器視圖

@class ScopeBrowserView;

/// 右鍵選單情境的鍵（ObjC++ 寫入、Swift 讀取）。
extern NSString *const ScopeContextMenuKeyLinkURL;
extern NSString *const ScopeContextMenuKeyImageURL;
/// 右鍵位置（view 座標，NSNumber）。
extern NSString *const ScopeContextMenuKeyX;
extern NSString *const ScopeContextMenuKeyY;

/// CEF 回報給殼層的事件，全部在主執行緒（＝ CEF UI thread）呼叫，不可以做慢操作。
/// 全部是 @required：呼叫端不做 `respondsToSelector:` 檢查。
@protocol ScopeBrowserViewDelegate <NSObject>
- (void)scopeBrowserDidStartLoading:(ScopeBrowserView *)view;
- (void)scopeBrowserDidFinishLoading:(ScopeBrowserView *)view;
- (void)scopeBrowser:(ScopeBrowserView *)view didChangeTitle:(nullable NSString *)title;
- (void)scopeBrowser:(ScopeBrowserView *)view didChangeURL:(nullable NSString *)url;
- (void)scopeBrowser:(ScopeBrowserView *)view didFailLoadWithMessage:(NSString *)message;
/// `OnAfterCreated`。在這之前 `loadURLString:` 只會排隊。
- (void)scopeBrowserDidCreate:(ScopeBrowserView *)view;
/// `OnBeforeClose`。之後才可以安全銷毀這個 view。
- (void)scopeBrowserDidClose:(ScopeBrowserView *)view;

/// renderer 非正常結束。`status` 是 `cef_termination_status_t`
/// （1=非零退出、2=被殺、3=segfault、4=OOM、5=launch failed）；`errorCode` 是「Aw, Snap!」頁顯示的碼。
- (void)scopeBrowser:(ScopeBrowserView *)view
    didTerminateRendererWithStatus:(NSInteger)status
                         errorCode:(NSInteger)errorCode
                           message:(NSString *)message;

/// 插在 CEF 預設選單之前的自訂項目；空陣列 = 只顯示預設選單。
/// 元素是 `@{@"command": NSNumber, @"title": NSString, @"enabled": NSNumber, @"atEnd": NSNumber}`，
/// `command` 必須落在 CEF 的 user 區間 26500…28500（見 `ContextMenuCommand`）。
- (NSArray<NSDictionary<NSString *, id> *> *)scopeBrowser:(ScopeBrowserView *)view
                             contextMenuItemsForContext:(NSDictionary<NSString *, id> *)context;

/// 使用者選了自訂項目；回 YES 代表已處理。`context` 的值與建立選單時相同。
- (BOOL)scopeBrowser:(ScopeBrowserView *)view
    performContextMenuCommand:(NSInteger)command
                       context:(NSDictionary<NSString *, id> *)context;

/// 頁面要求開新分頁（`target="_blank"`、`window.open()`）。
/// 回 YES 代表由殼層處理；回 NO 則 CEF 開原生 popup 視窗。
- (BOOL)scopeBrowser:(ScopeBrowserView *)view
      openURLInNewTab:(NSString *)url
           foreground:(BOOL)foreground;

/// `OnFindResult`。同一次搜尋（`identifier` 遞增）會回報多次，直到 `finalUpdate == YES`。
/// `activeMatchOrdinal` 由 1 起算，`count == 0` 時是 0。
- (void)scopeBrowser:(ScopeBrowserView *)view
    didFindWithIdentifier:(NSInteger)identifier
                    count:(NSInteger)count
              activeMatch:(NSInteger)activeMatchOrdinal
                    final:(BOOL)finalUpdate;

/// 回傳完整目的地路徑（含檔名）；回 `nil` 代表取消這次下載。
- (nullable NSString *)scopeBrowser:(ScopeBrowserView *)view
    destinationForDownloadWithID:(uint32_t)downloadID
                    suggestedName:(NSString *)suggestedName
                              url:(NSString *)url;

/// 下載進度。`totalBytes`／`speed` 為負代表未知（不是 0）。
/// 可能在 `destinationForDownload...` 之前就到，要容忍未知的 id。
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

/// 一個 CEF 瀏覽器的宿主視圖（windowed 模式）。它是 CEF 原生 view 的**父視圖**，不是 CEF view 本身。
@interface ScopeBrowserView : NSView

@property (nonatomic, weak, nullable) id<ScopeBrowserViewDelegate> delegate;

@property (nonatomic, readonly) BOOL isBrowserCreated;

/// `CefBrowser::GetIdentifier()`，未建立時 0。與 renderer 握手訊息帶的 id 相同（見 `ScopeObservation.h`）。
@property (nonatomic, readonly) NSInteger browserIdentifier;

@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;

/// 未建立時為 nil。
@property (nonatomic, readonly, copy, nullable) NSString *pageTitle;
@property (nonatomic, readonly, copy, nullable) NSString *pageURL;

/// 必須在 `CefInitialize` 成功之後、主執行緒呼叫。幂等。
- (void)createBrowserIfNeeded;

/// 瀏覽器未建立時先排隊，就緒後自動送出。
- (void)loadURLString:(NSString *)urlString;
- (void)reload;
/// 重載並繞過快取。
- (void)reloadIgnoringCache;
- (void)stopLoading;
- (void)goBack;
- (void)goForward;

/// 開 DevTools（獨立原生視窗）；已開著就帶到前面。
- (void)showDevTools;
/// 同上，並檢查 `point`（view 座標）那個元素。
- (void)showDevToolsInspectingPoint:(NSPoint)point;

/// 手機視口模擬（CDP `Emulation.*`）。browser 未建立時先記下，`OnAfterCreated` 補做。
/// `userAgent` 空字串 = 不覆寫。
- (void)setViewportEmulationWidth:(NSInteger)width
                           height:(NSInteger)height
                deviceScaleFactor:(double)scale
                           mobile:(BOOL)mobile
                        userAgent:(NSString *)userAgent
                            touch:(BOOL)touch;
- (void)clearViewportEmulation;

/// 非同步關閉，收到 `scopeBrowserDidClose:` 才算結束。
- (void)closeBrowser;

/// `OnBeforeClose` 是否已到。`closeBrowser` 回傳時 renderer 仍然活著，這個才代表引擎真的放掉了 browser。
@property (nonatomic, readonly) BOOL didClose;

/// 目前這一頁是不是 POST 的結果（重新載入會重送表單，所以不可以休眠）。必須在 UI 執行緒呼叫。
/// 沒有導航紀錄時也回 NO，要先用 `hasVisibleNavigationEntry` 分辨「問不到」。
@property (nonatomic, readonly) BOOL hasPostDataNavigation;

/// 有沒有導航紀錄可以問（`about:blank`、剛建立時沒有）。NO 代表 `hasPostDataNavigation` 的答案是未知。
@property (nonatomic, readonly) BOOL hasVisibleNavigationEntry;

/// 有 JS 對話盒正開著。此時 `CloseBrowser` 不會完成，所以是休眠守衛之一。
@property (nonatomic, readonly) BOOL hasOpenJSDialog;

/// JS 對話盒出現過的次數（單調遞增，診斷用）。
@property (nonatomic, readonly) NSInteger jsDialogCount;

/// 診斷用：按掉現在的 JS 對話盒（等於按第一個按鈕）。
- (void)dismissOpenJSDialog;

/// 診斷用：`CefBrowserHost::WasHidden`。產品路徑不使用。
- (void)setBrowserHidden:(BOOL)hidden;

/// `findNext == NO` 開一個新搜尋，`YES` 在同一個搜尋裡前後跳。
/// 空字串會停止搜尋但不清高亮，清除要用 `stopFindingWithSelectionCleared:`。
- (void)findText:(NSString *)text
         forward:(BOOL)forward
       matchCase:(BOOL)matchCase
        findNext:(BOOL)findNext;

/// `clearSelection: YES` 會一併清掉頁面上的高亮。
- (void)stopFindingWithSelectionCleared:(BOOL)clearSelection;

/// 取消下載。找不到 id（例如已完成）時靜默忽略。
- (void)cancelDownloadWithID:(uint32_t)downloadID;

#pragma mark Agent 原生輸入

/// 合成輸入直接交給 `CefBrowserHost`，不經 `NSApplication.sendEvent`，所以不會被當成人類的 Takeover。
/// 座標是 view 座標（左上為原點，CSS px = DIP）。browser 未建立時回 `NO`。

- (BOOL)sendMouseClickAtX:(NSInteger)x y:(NSInteger)y clickCount:(NSInteger)clickCount;

/// delta 用 CEF 的語義（正 deltaY = 向上捲）。
- (BOOL)sendMouseWheelAtX:(NSInteger)x y:(NSInteger)y deltaX:(NSInteger)deltaX deltaY:(NSInteger)deltaY;

/// 經 CDP `Input.dispatchKeyEvent`；`character` 為 0 代表不產生文字。
/// `modifiers` 原樣傳給 CDP（Alt=1、Ctrl=2、Meta=4、Shift=8）。
- (BOOL)sendKeyPressWithWindowsKeyCode:(NSInteger)windowsKeyCode
                         nativeKeyCode:(NSInteger)nativeKeyCode
                             character:(uint16_t)character
                             modifiers:(uint32_t)modifiers;

/// 經 CDP `Input.insertText` 整段提交，不產生逐鍵的 key 事件。
- (BOOL)sendTextInput:(NSString *)text;

/// 把鍵盤焦點交給頁面。first responder 必須是 CEF 自己的 view（`cefContentView`）而不是這個容器，
/// 否則 `NSTextInputClient`（輸入法）與 keyDown 都收不到，而且不報錯。
- (void)focusContent;

/// CEF 建立的原生 view（`GetWindowHandle()`），是這個 view 的子視圖。未建立時 nil。
@property (nonatomic, readonly, nullable) NSView *cefContentView;

#pragma mark 捲動位置回報

/// 頁面 `scroll` 監聽器主動回報的捲動位置（未解析的原始字串），經 `console.log('SCOPE:0:…')`，主執行緒呼叫。
/// 要持續記著：⌘Q 先關 browser 才寫會話，寫入時已經問不到引擎。
@property (nonatomic, copy, nullable) void (^scrollReportHandler)(NSString *raw);

#pragma mark Console 警告／錯誤

/// ＝ CEF 的 `cef_log_severity_t` 原值，由 `.mm` 的 `static_assert` 保證一致。
typedef NS_ENUM(NSInteger, ScopeConsoleLevel) {
  ScopeConsoleLevelWarning = 3,
  ScopeConsoleLevelError = 4,
  ScopeConsoleLevelFatal = 5,
};

/// 頁面的 console 警告／錯誤（`level >= LOGSEVERITY_WARNING`），不含 `SCOPE:` 內部通道。主執行緒呼叫。
@property (nonatomic, copy, nullable) void (^consoleMessageHandler)
    (NSInteger level, NSString *message, NSString *source, NSInteger line);

#pragma mark CDP

/// 背景 CDP 事件（不開 DevTools 視窗），只轉發 `ScopeDevToolsObserver` 列出的方法。
/// `params` 是 CDP 的 UTF-8 JSON 原始 bytes。主執行緒呼叫。
@property (nonatomic, copy, nullable) void (^devToolsEventHandler)(NSString *method, NSData *params);

/// 執行一個 CDP 方法，成功回 `result` 的 JSON；失敗、逾時、browser 關閉一律回 nil。
/// `completion` 一定在主執行緒被呼叫一次。
- (void)executeDevToolsMethod:(NSString *)method
                   paramsJSON:(nullable NSString *)paramsJSON
                      timeout:(NSTimeInterval)timeout
                   completion:(void (^)(NSString * _Nullable resultJSON))completion;

#pragma mark 批註模式

/// 批註 overlay 經 `console.log('SCOPE:PIN:<json>')` 送出的 payload（`PIN:` 之後的部分）。主執行緒呼叫。
/// 頁面可以偽造這種訊息，內容未經驗證。
@property (nonatomic, copy, nullable) void (^pinEventHandler)(NSString *payload);

#pragma mark 診斷（不需要螢幕截圖權限）

/// 在主 frame 執行一段 JS **表達式**，把 `String(結果)` 經 `console.log` 通道交回。可同時有多個查詢。
/// 2 秒內沒有回覆就回報「(逾時)」。
- (void)probeJavaScript:(NSString *)expression
             completion:(void (^)(NSString *result))completion;

/// `GetMainFrame()->GetText()`。
- (void)fetchTextWithCompletion:(void (^)(NSString *text))completion;

- (void)writePDFToPath:(NSString *)path
            completion:(void (^)(BOOL ok, NSString * _Nullable message))completion;

@end

NS_ASSUME_NONNULL_END
