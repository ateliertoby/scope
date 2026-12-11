#!/bin/bash
# 把 CEF 的 C++ wrapper（libcef_dll）編成一支靜態庫。
# 用法： ./scripts/build-cef-wrapper.sh [--force]
# 旗標抄自 CEF 的 cmake/cef_variables.cmake 與 libcef_dll/CMakeLists.txt：
#   -std=c++20                 cef_scoped_refptr.h 用 std::same_as，C++17 編不過
#   -DWRAPPING_CEF_SHARED      只給 wrapper 本身用

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CEF="$ROOT/vendor/cef"
LIB="$CEF/libcef_dll_wrapper.a"
OBJ="$CEF/.wrapper-obj"
FORCE="${1:-}"

if [[ ! -d "$CEF/include" ]]; then
  echo "error: 找不到 $CEF/include，先跑 ./scripts/fetch-cef.sh" >&2
  exit 1
fi

if [[ "$FORCE" != "--force" && -f "$LIB" ]]; then
  CHANGED="$(find "$CEF/libcef_dll" "$CEF/include" -newer "$LIB" -print -quit 2>/dev/null || true)"
  if [[ -z "$CHANGED" ]]; then
    echo "==> wrapper 已是最新（$(du -h "$LIB" | cut -f1)）"
    exit 0
  fi
  echo "==> 原始碼比 .a 新（${CHANGED}），重編"
fi

JOBS="$(sysctl -n hw.ncpu)"
rm -rf "$OBJ"
mkdir -p "$OBJ"

# 寫成獨立腳本：xargs 內嵌 sh -c 會撞到 "command line cannot be assembled, too long"。
cat > "$OBJ/compile-one.sh" <<'SH'
#!/bin/bash
set -e
cef="$1"     # xargs 會把參數接在固定參數後面，所以 cef 放第一
src="$2"
out="$3"
clang++ -c -std=c++20 -fno-exceptions -fno-rtti \
        -Wno-undefined-var-template -DWRAPPING_CEF_SHARED \
        -I "$cef" -o "$out" "$cef/$src"
SH
chmod +x "$OBJ/compile-one.sh"

echo "==> 編譯 wrapper（$(find "$CEF/libcef_dll" -name '*.cc' -o -name '*.mm' | wc -l | tr -d ' ') 個檔案，-P ${JOBS}）"
START="$(date +%s)"

cd "$CEF"
find libcef_dll -name '*.cc' -o -name '*.mm' | sort | while read -r src; do
  printf '%s\0%s\0' "$src" "$OBJ/$(echo "$src" | tr '/' '_').o"
done | xargs -0 -n 2 -P "$JOBS" "$OBJ/compile-one.sh" "$CEF"

ELAPSED=$(( $(date +%s) - START ))

echo "==> 打包靜態庫"
libtool -static -o "$LIB" "$OBJ"/*.o

if [[ ! -f "$LIB" ]]; then
  echo "error: libtool 沒有產出 $LIB" >&2
  exit 1
fi

# archive 內有未定義的 cef_* 符號是正常的（來自 test/ 與 translator）。
# 要驗的是 C API 的實作在裡面：缺了 libcef_dll_dylib.cc，整個連結都會失敗。
DEFINED="$(nm -g "$LIB" 2>/dev/null | grep -c ' T _cef_initialize' || true)"
UNDEFINED="$(nm -u "$LIB" 2>/dev/null | grep -c 'cef_' || true)"

echo "==> 完成（${ELAPSED}s）"
echo "    $LIB  $(du -h "$LIB" | cut -f1)"
echo "    定義的 cef_ 函數：$(nm -g "$LIB" 2>/dev/null | grep -c ' T _cef_' || true) 個"
echo "    未定義 cef_ 符號：$UNDEFINED 個（來自未使用的 test 物件，靜態連結不會拉進來）"

if [[ "$DEFINED" -lt 1 ]]; then
  echo "error: archive 內找不到 _cef_initialize 的定義" >&2
  echo "       代表 libcef_dll_dylib.cc 沒有編進去，連結一定失敗" >&2
  exit 1
fi
