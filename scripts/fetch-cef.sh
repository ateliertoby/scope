#!/bin/bash
# 下載並解壓 CEF 二進位發佈包到 vendor/cef。
# 用法： ./scripts/fetch-cef.sh [--force]
# 版本與 sha1 寫死：必須與 build-cef-wrapper.sh 編出來的 .a 配對，API hash 不符會 crash。

set -euo pipefail

CEF_VERSION="156.0.14+g4fa4ab5+chromium-156.0.8078.48"
CEF_SHA1="7359a9d293dd5c480bec3f18b762731b483b0e13"
CEF_DISTRO="minimal"          # minimal = 只有 Release；standard 另有 Debug（312MB）
CEF_PLATFORM="macosarm64"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/vendor"
DEST="$VENDOR/cef"
# 不可以叫 VERSION：檔案系統不分大小寫，而 vendor/cef 在 -I 路徑上，
# `#include <version>` 會命中這個文字檔。
STAMP="$DEST/BUILD-INFO.txt"
FORCE="${1:-}"

if [[ "$FORCE" != "--force" && -f "$STAMP" ]] && grep -qx "cef_version=$CEF_VERSION" "$STAMP"; then
  echo "==> CEF $CEF_VERSION 已存在，跳過（要重抓加 --force）"
  exit 0
fi

mkdir -p "$VENDOR"

# '+' 在 URL 路徑中要編成 %2B。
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
# 整個目錄改名：`mv src/* dest/` 會漏掉 .bazelrc 之類的隱藏檔。
mv "$EXTRACTED" "$DEST"

# com.apple.quarantine 會令 helper 起不來（GPU process launch failed）。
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
