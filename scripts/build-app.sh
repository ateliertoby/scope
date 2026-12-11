#!/bin/bash
# 組出可執行的 Scope.app（M1：含 CEF）。
# 用法： ./scripts/build-app.sh [debug|release] [--register]
# 說明： 不需要 Xcode、不需要 CMake，只用 Command Line Tools。
#        --disable-sandbox 在一般 terminal 無害，在受限環境（例如 CI 沙箱）則必需。
#        --register 在簽名之後向 LaunchServices 登記（`lsregister -f`）。
#        未簽名的 app 改版之後系統不一定會自動重讀 Info.plist，而 C5 的
#        「預設瀏覽器」與「雙擊 .html」全靠那份宣告 —— 不登記就會出現
#        「明明寫了 CFBundleURLTypes，系統仍然見不到 Scope」。
#
# 一個 .app 裡面有五個 bundle：主 app + 四個 CEF helper。簽名必須由內而外
# （helper → framework → 主 app），順序錯了 codesign 會留下無效的 seal，
# 而症狀只是「app 開不起來」，不會告訴你原因。

set -euo pipefail

CONFIG="debug"
REGISTER=0
for arg in "$@"; do
  case "$arg" in
    --register) REGISTER=1 ;;
    debug|release) CONFIG="$arg" ;;
    *)
      echo "error: 未知參數 $arg（用法：build-app.sh [debug|release] [--register]）" >&2
      exit 1
      ;;
  esac
done

NAME="Scope"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/${NAME}.app"
CEF="$ROOT/vendor/cef"
FRAMEWORK_NAME="Chromium Embedded Framework"

cd "$ROOT"

# ---------------------------------------------------------------- 依賴
"$ROOT/scripts/fetch-cef.sh"
"$ROOT/scripts/build-cef-wrapper.sh"

# ---------------------------------------------------------------- 編譯
echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG" --disable-sandbox

BIN_DIR="$(swift build -c "$CONFIG" --disable-sandbox --show-bin-path)"
for bin in "$NAME" ScopeSelfTest ScopeHelper; do
  if [[ ! -x "$BIN_DIR/$bin" ]]; then
    echo "error: 找不到執行檔 $BIN_DIR/$bin" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- 組裝
echo "==> 組裝 $APP"

# 舊 bundle **不直接 rm -rf**。
#
# 原因不是潔癖，是一個實際踩過兩次的失敗模式：受限環境（CI 沙箱、某些 MDM）
# 會在「一次刪除超過 N 個檔案」時擋掉 rm，而 `set -e` 之下那個失敗發生在
# `mkdir` 之前，於是後面的 cp 全部寫進**舊 bundle**。症狀是「改了 code、
# 重新 build，跑出來還是舊行為」—— 而且 build log 看起來一切正常。
#
# 搬去暫存區（`mktemp -d`，由系統清理）同樣得到「乾淨的目標目錄」，
# 但不需要刪除任何東西，也就不會被守衛擋。
#
# 先驗 plist 才搬舊 bundle：壞的 plist 會令 `Bundle.main.infoDictionary` 讀不到
# 任何鍵（服務、URL scheme 全部「沒有宣告」），而症狀會是「功能壞了」。
# 驗在搬之前 —— 否則失敗時舊 bundle 已經被搬走，剩下的是一個半成品。
plutil -lint "$ROOT/Resources/Info.plist" > /dev/null || {
  echo "✗ Info.plist 格式錯誤：$ROOT/Resources/Info.plist" >&2
  exit 1
}
if [[ -e "$APP" ]]; then
  STALE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/scope-stale.XXXXXX")"
  mv "$APP" "$STALE_DIR/" || {
    echo "error: 舊 bundle 搬不走（$APP）" >&2
    echo "       不要繼續：cp 會寫進新舊混合的 bundle，症狀是「改了 code 還是舊行為」。" >&2
    exit 1
  }
  # 注意大括號：`"$STALE_DIR（"` 會被 bash 當成一個叫 `STALE_DIR（` 的變數，
  # 而 `set -u` 之下就是 `unbound variable`。全角字元與變數相鄰時一定要寫
  # `${VAR}`。這一條已經在同一個專案撞過不止一次。
  echo "    舊 bundle 已搬到 ${STALE_DIR}（不刪，交由系統清理）"
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cp "$BIN_DIR/$NAME" "$APP/Contents/MacOS/$NAME"
# ScopeSelfTest 只在開發時用（C0–C1 的驗收入口），M5 打包前要移除。
cp "$BIN_DIR/ScopeSelfTest" "$APP/Contents/MacOS/ScopeSelfTest"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

# Build 指紋。`scope-ctx` 靠它分辨「正在跑的」與「磁碟上的」是不是同一個 build。
# 只蓋在 bundle 裡那一份，不動 git 裡的 Resources/Info.plist；要在簽名之前做。
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
  GIT_SHA="${GIT_SHA}-dirty"
fi
BUILD_ID="${GIT_SHA}-$(date -u +%Y%m%dT%H%M%SZ)"
/usr/libexec/PlistBuddy -c "Add :ScopeBuildID string ${BUILD_ID}" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" > /dev/null
echo "    build ID  ${BUILD_ID}"

# 新分頁頁面。CEFSurface 用 Bundle.main 找它（about:blank 會被導到這裡）；
# 找不到就退回真正的空白頁，所以直接 swift run 也不會壞。
cp "$ROOT/Resources/newtab.html" "$APP/Contents/Resources/newtab.html"
# C2 的輸入測試頁（焦點／點擊／鍵盤／滾輪）。只在診斷時載入，不是使用者會見到的頁面。
cp "$ROOT/Resources/selftest.html" "$APP/Contents/Resources/selftest.html"
# C0 的校準頁（固定 50% 佔空比）。Scope 與 Chrome 讀同一個檔案 ——
# 「兩把尺量同一個已知答案」是這個對照唯一的前提，所以不能各自一份。
cp "$ROOT/Resources/calibration.html" "$APP/Contents/Resources/calibration.html"

# SwiftPM 產生的資源 bundle（目前沒有，但保留以免日後加資源時漏掉）
for bundle in "$BIN_DIR"/*.bundle; do
  [[ -e "$bundle" ]] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
done

# ---------------------------------------------------------------- framework
# ditto 比 cp -R 快，而且會保留 bundle 內的 symlink 與 metadata。
echo "==> 複製 framework（約 341MB）"
FRAMEWORK_SRC="$CEF/Release/${FRAMEWORK_NAME}.framework"
FRAMEWORK_DST="$APP/Contents/Frameworks/${FRAMEWORK_NAME}.framework"
ditto "$FRAMEWORK_SRC" "$FRAMEWORK_DST"

# ---------------------------------------------------------------- helper ×4
# 後綴（" (GPU)" 等）不能改：寫死在 CEF 的 cmake/cef_variables.cmake。
# 前綴不能改：CEF 用**進程名**（不是 CFBundleName）去拼 helper 名。
make_helper_for() {
  local base="$1"       # 進程名，例如 Scope
  local suffix="$2"     # "" / " (GPU)" / " (Renderer)" / " (Alerts)"
  local id_suffix="$3"  # "" / ".gpu" / ".renderer" / ".alerts"
  local label="${base} Helper${suffix}"
  local bundle="$APP/Contents/Frameworks/${label}.app"

  mkdir -p "$bundle/Contents/MacOS"
  cp "$BIN_DIR/ScopeHelper" "$bundle/Contents/MacOS/${label}"
  sed -e "s|__NAME__|${label}|g" \
      -e "s|__EXECUTABLE__|${label}|g" \
      -e "s|__IDENTIFIER__|app.scope.browser.helper${id_suffix}|g" \
      "$ROOT/Resources/Helper-Info.plist" > "$bundle/Contents/Info.plist"

  plutil -lint "$bundle/Contents/Info.plist" > /dev/null

  # 檔名與 CFBundleExecutable 必須一致，否則 launchd 找不到執行檔，
  # 而症狀會是 CEF log 裡一行 "GPU process launch failed"。
  local declared
  declared="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Contents/Info.plist")"
  if [[ "$declared" != "${label}" ]]; then
    echo "error: $label 的 CFBundleExecutable 是 '$declared'" >&2
    exit 1
  fi
}

make_helper() { make_helper_for "$NAME" "$1" "$2"; }

echo "==> 組裝 helper ×4"
make_helper "" ""
make_helper " (GPU)" ".gpu"
make_helper " (Renderer)" ".renderer"
make_helper " (Alerts)" ".alerts"

# ---------------------------------------------------------------- 自我測試的 helper
# 實測（2026-10-29）：CEF 找 helper 用的是**進程名**（argv[0] 的 basename），
# 不是 CFBundleName，也不是主 app 的 CFBundleExecutable。
# 所以 `Scope.app/Contents/MacOS/ScopeSelfTest` 會去找
# `ScopeSelfTest Helper*.app` —— 而不是 `Scope Helper*.app`。
# 這個發現是靠「CEF 從未 exec 過 helper」對比「把名字改對就馬上起三個子進程」得出的。
#
# 正式 app 的進程名就是 Scope，所以上面四個已經正確；這裡只是為診斷工具
# 多造一組，讓自我測試跑在與正式 app 完全相同的 bundle 裡。
if [[ "${SCOPE_SELFTEST_HELPERS:-0}" == "1" ]]; then
  echo "==> 額外組裝 ScopeSelfTest 的 helper ×4（診斷用）"
  make_helper_for "ScopeSelfTest" "" ""
  make_helper_for "ScopeSelfTest" " (GPU)" ".gpu"
  make_helper_for "ScopeSelfTest" " (Renderer)" ".renderer"
  make_helper_for "ScopeSelfTest" " (Alerts)" ".alerts"
fi

plutil -lint "$APP/Contents/Info.plist" > /dev/null

# ---------------------------------------------------------------- 簽名
echo "==> ad-hoc 簽名（由內而外）"
# 1) framework。CEF 出廠時是 linker-signed 的 adhoc 簽名（Sealed Resources=none），
#    外層 app 一旦把它當成 nested code 封進自己的 seal，--verify 就會報
#    "code has no resources but signature indicates they must be present"。
#    所以要自己重簽一次，讓它成為一個「有資源 seal」的正常 bundle。
#    341MB、220 個 locale 目錄，實測約 6 秒。
codesign --force --sign - "$FRAMEWORK_DST" 2>/dev/null

# 2) 四個 helper
# 用 "* Helper*.app" 而不是 "${NAME} Helper*.app"：診斷用的
# ScopeSelfTest Helper* 也要簽，否則 --verify 會失敗。
for helper in "$APP/Contents/Frameworks/"*" Helper"*.app; do
  codesign --force --sign - "$helper" 2>/dev/null
done

# 3) 主 app（不用 --deep：nested code 已經逐一簽過，--deep 只會掩蓋問題）
codesign --force --sign - "$APP" 2>/dev/null

if ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
  echo "warning: codesign --verify 未通過，列出細節：" >&2
  codesign --verify --deep --strict --verbose=2 "$APP" || true
fi

# ---------------------------------------------------------------- 登記
# 為甚麼需要手動做：LaunchServices 會快取每一個 app 的 Info.plist。改版之後
# 它不一定會重讀（尤其是同一個路徑、同一個 bundle id），於是「宣告了 http/https
# 但系統見不到」—— 而那個狀態用 `plutil` 看永遠是對的。
if [[ "$REGISTER" == "1" ]]; then
  echo "==> 向 LaunchServices 登記"
  LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$APP"
    echo "    已登記：${APP}"
    echo "    查詢：swift scripts/ls-handlers.swift http"
  else
    echo "warning: 找不到 lsregister，跳過登記（預設瀏覽器那一項會看不到 Scope）" >&2
  fi
fi

# ---------------------------------------------------------------- 報告
echo ""
echo "==> 完成：$APP"
echo ""
echo "    大小      $(du -sh "$APP" | cut -f1)"
echo "    簽名      $(codesign -dv "$APP" 2>&1 | grep -m1 'Identifier=' | sed 's/Identifier=//')"
echo ""
echo "    目錄結構："
find "$APP/Contents" -maxdepth 3 -mindepth 1 \
  \( -name "*.framework" -o -name "*.app" -o -path "*/MacOS/*" -o -name "Info.plist" \) \
  | sed "s|$APP/Contents|      |" | sort
echo ""
echo "    開： open \"$APP\""
echo "    測試： \"$APP/Contents/MacOS/ScopeSelfTest\""
