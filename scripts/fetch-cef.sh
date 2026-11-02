#!/bin/bash
# 下載並解壓 CEF 二進位發佈包到 vendor/cef。
#
# 用法： ./scripts/fetch-cef.sh [--force]
#
# 為什麼要自己下載而不是用 CMake：CEF 的 CMake 流程會生成 cefclient 式的
# .app 模板，與 SwiftPM 的產物衝突，而且需要完整 Xcode。我們只需要它兩樣
# 東西：編譯 libcef_dll_wrapper 的原始碼，以及執行期的 framework。
#
# 版本必須與 build-cef-wrapper.sh 編出來的 .a 嚴格配對（API hash 對不上
# 會直接 crash），所以版本號與 sha1 寫死在這裡，不從網路查「最新」。

set -euo pipefail

CEF_VERSION="156.0.14+g4fa4ab5+chromium-156.0.8078.48"
CEF_SHA1="7359a9d293dd5c480bec3f18b762731b483b0e13"
CEF_DISTRO="minimal"          # minimal = 只有 Release；standard 另有 Debug（312MB）
CEF_PLATFORM="macosarm64"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/vendor"
DEST="$VENDOR/cef"
# 注意：不可以叫 VERSION。macOS 的檔案系統不分大小寫，而 vendor/cef 是
# 編譯時的 -I 路徑，`#include <version>` 會直接命中這個文字檔，
# 於是每一個 C++ 檔都會在 libc++ 的 cstddef 裡面炸掉。
STAMP="$DEST/BUILD-INFO.txt"
FORCE="${1:-}"

if [[ "$FORCE" != "--force" && -f "$STAMP" ]] && grep -qx "cef_version=$CEF_VERSION" "$STAMP"; then
  echo "==> CEF $CEF_VERSION 已存在，跳過（要重抓加 --force）"
  exit 0
fi

mkdir -p "$VENDOR"

# 檔名裡的 '+' 在 URL 路徑中要編成 %2B，否則伺服器會把它當空白。
ENC_VERSION="${CEF_VERSION//+/%2B}"
FILENAME="cef_binary_${CEF_VERSION}_${CEF_PLATFORM}_${CEF_DISTRO}.tar.bz2"
URL="https://cef-builds.spotifycdn.com/cef_binary_${ENC_VERSION}_${CEF_PLATFORM}_${CEF_DISTRO}.tar.bz2"
TARBALL="$VENDOR/$FILENAME"

if [[ ! -f "$TARBALL" ]]; then
  echo "==> 下載 ${FILENAME}（約 135MB）"
  curl -fL --progress-bar -o "$TARBALL" "$URL"
else
  echo "==> 已有 ${FILENAME}，重用"
fi

echo "==> 驗 sha1"
ACTUAL="$(shasum -a 1 "$TARBALL" | awk '{print $1}')"
if [[ "$ACTUAL" != "$CEF_SHA1" ]]; then
  echo "error: sha1 不符" >&2
  echo "  預期 $CEF_SHA1" >&2
  echo "  實際 $ACTUAL" >&2
  rm -f "$TARBALL"
  exit 1
fi

echo "==> 解壓（bz2 單線程，實測約 10 秒）"
rm -rf "$DEST"
tar -xjf "$TARBALL" -C "$VENDOR"
EXTRACTED="$VENDOR/cef_binary_${CEF_VERSION}_${CEF_PLATFORM}_${CEF_DISTRO}"
if [[ ! -d "$EXTRACTED" ]]; then
  echo "error: 解壓後找不到 $EXTRACTED" >&2
  exit 1
fi
# 整個目錄改名，不要用 `mv src/* dest/` —— 那會漏掉 .bazelrc 之類的隱藏檔，
# 之後 rmdir 會失敗，而 set -e 會令整個腳本靜靜地停在那裡。
mv "$EXTRACTED" "$DEST"

# 由瀏覽器下載過的檔案會帶 com.apple.quarantine；被隔離的 helper 起不來，
# 而症狀只是 CEF log 裡一行 "GPU process launch failed: error_code=1003"。
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

FRAMEWORK="$DEST/Release/Chromium Embedded Framework.framework"
if [[ ! -d "$FRAMEWORK" ]]; then
  echo "error: 找不到 framework：$FRAMEWORK" >&2
  exit 1
fi

cat > "$STAMP" <<EOF
cef_version=$CEF_VERSION
chromium_version=156.0.8078.48
distro=$CEF_DISTRO
platform=$CEF_PLATFORM
sha1=$CEF_SHA1
fetched=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

echo "==> 完成"
echo "    路徑：$DEST"
echo "    framework：$(du -sh "$FRAMEWORK" | cut -f1)"
echo "    版本：$(cd "$DEST" && grep -m1 'CEF_VERSION ' include/cef_version.h | sed 's/.*"\(.*\)".*/\1/')"
