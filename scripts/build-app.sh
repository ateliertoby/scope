#!/bin/bash
# 組出可執行的 Scope.app（含 CEF），只需要 Command Line Tools。
# 用法： ./scripts/build-app.sh [debug|release] [--register]
# --register：簽名之後向 LaunchServices 登記，令 URL scheme 與檔案類型的宣告生效。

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

# 舊 bundle 搬去 `mktemp -d`，不直接 rm -rf：受限環境會擋掉大量刪除，留下新舊混合的 bundle。
# 先驗 plist 才搬，否則失敗時只剩半成品；壞 plist 會令 `infoDictionary` 讀不到任何鍵。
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
  # 全角字元與變數相鄰時一定要寫 `${VAR}`，否則 bash 會把它當成變數名的一部分。
  echo "    舊 bundle 已搬到 ${STALE_DIR}（不刪，交由系統清理）"
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cp "$BIN_DIR/$NAME" "$APP/Contents/MacOS/$NAME"
# ScopeSelfTest 只在開發時用，打包發佈前要移除。
cp "$BIN_DIR/ScopeSelfTest" "$APP/Contents/MacOS/ScopeSelfTest"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

# Build 指紋，`scope-ctx` 靠它分辨正在跑的與磁碟上的是不是同一個 build。
# 只改 bundle 裡那一份 plist，而且要在簽名之前做。
GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
  GIT_SHA="${GIT_SHA}-dirty"
fi
BUILD_ID="${GIT_SHA}-$(date -u +%Y%m%dT%H%M%SZ)"
/usr/libexec/PlistBuddy -c "Add :ScopeBuildID string ${BUILD_ID}" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" > /dev/null
echo "    build ID  ${BUILD_ID}"

# 新分頁頁面（about:blank 會被導到這裡）；找不到就退回真正的空白頁。
cp "$ROOT/Resources/newtab.html" "$APP/Contents/Resources/newtab.html"
# 輸入測試頁，只在診斷時載入。
cp "$ROOT/Resources/selftest.html" "$APP/Contents/Resources/selftest.html"
# 校準頁：Scope 與 Chrome 必須讀同一個檔案。
cp "$ROOT/Resources/calibration.html" "$APP/Contents/Resources/calibration.html"

# SwiftPM 產生的資源 bundle（目前沒有）。
for bundle in "$BIN_DIR"/*.bundle; do
  [[ -e "$bundle" ]] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
done

# ---------------------------------------------------------------- framework
# ditto 會保留 bundle 內的 symlink 與 metadata。
echo "==> 複製 framework（約 341MB）"
FRAMEWORK_SRC="$CEF/Release/${FRAMEWORK_NAME}.framework"
FRAMEWORK_DST="$APP/Contents/Frameworks/${FRAMEWORK_NAME}.framework"
ditto "$FRAMEWORK_SRC" "$FRAMEWORK_DST"

# ---------------------------------------------------------------- helper ×4
# 後綴寫死在 CEF 的 cmake/cef_variables.cmake；前綴必須是進程名（argv[0]），不是 CFBundleName。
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

  # 檔名與 CFBundleExecutable 必須一致，否則 GPU 進程會啟動失敗。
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
# CEF 用進程名（argv[0] basename）找 helper，所以 ScopeSelfTest 要有自己的一組。
if [[ "${SCOPE_SELFTEST_HELPERS:-0}" == "1" ]]; then
  echo "==> 額外組裝 ScopeSelfTest 的 helper ×4（診斷用）"
  make_helper_for "ScopeSelfTest" "" ""
  make_helper_for "ScopeSelfTest" " (GPU)" ".gpu"
  make_helper_for "ScopeSelfTest" " (Renderer)" ".renderer"
  make_helper_for "ScopeSelfTest" " (Alerts)" ".alerts"
fi

plutil -lint "$APP/Contents/Info.plist" > /dev/null

# ---------------------------------------------------------------- 簽名
# 必須由內而外（framework → helper → 主 app）；順序錯了 seal 會無效，症狀只是 app 開不起來。
echo "==> ad-hoc 簽名（由內而外）"
# 1) framework。出廠的 linker-signed 簽名沒有 resource seal，
#    不重簽的話外層 app 的 --verify 會失敗。
codesign --force --sign - "$FRAMEWORK_DST" 2>/dev/null

# 2) 四個 helper。用 "* Helper*.app"，診斷用的 ScopeSelfTest Helper* 也要簽。
for helper in "$APP/Contents/Frameworks/"*" Helper"*.app; do
  codesign --force --sign - "$helper" 2>/dev/null
done

# 3) 主 app。不用 --deep：nested code 已經逐一簽過，--deep 只會掩蓋問題。
codesign --force --sign - "$APP" 2>/dev/null

if ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
  echo "warning: codesign --verify 未通過，列出細節：" >&2
  codesign --verify --deep --strict --verbose=2 "$APP" || true
fi

# ---------------------------------------------------------------- 登記
# LaunchServices 會快取 Info.plist，同一個路徑改版之後不一定會重讀。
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
