#!/bin/bash
# 下載驗收：用本機 HTTP 伺服器驗檔案大小、同名後綴與取消後的殘骸。
# 伺服器必須給 Content-Length，並有一個慢端點，否則來不及取消。
set -uo pipefail

# 由固定狀態開始，也不把測試分頁寫進使用者的會話。
export SCOPE_SESSION_OFF=1

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/scope-download-XXXXXX")"
WWW="$WORK/www"
DOWNLOADS="$WORK/downloads"
BIG_BYTES=5242880          # 5 MiB
SLOW_BYTES=8388608         # 8 MiB（0.1 秒 64KB → 約 13 秒）
CANCEL_AT=1048576          # 收到 1 MiB 才取消：太早取消等於沒有東西可刪

mkdir -p "$WWW" "$DOWNLOADS"
# 內容不重要，長度才重要。
dd if=/dev/zero of="$WWW/big.bin" bs=1024 count=$((BIG_BYTES / 1024)) 2>/dev/null
dd if=/dev/zero of="$WWW/slow.bin" bs=1024 count=$((SLOW_BYTES / 1024)) 2>/dev/null

cat > "$WORK/server.py" <<'PY'
import http.server
import os
import sys
import time

work, port_file = sys.argv[1], sys.argv[2]
www = os.path.join(work, "www")


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=www, **kwargs)

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.endswith("slow.bin"):
            path = os.path.join(www, "slow.bin")
            size = os.path.getsize(path)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.send_header("Content-Disposition", 'attachment; filename="slow.bin"')
            self.end_headers()
            try:
                with open(path, "rb") as handle:
                    while True:
                        chunk = handle.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
                        time.sleep(0.1)
            except (BrokenPipeError, ConnectionResetError):
                return
            return
        super().do_GET()


# Threading 是必要的：慢速下載會佔住一個 handler，其他請求（甚至
# 同一個下載的取消）不能等它。
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "$WORK/server.py" "$WORK" "$WORK/port" &
SERVER_PID=$!
cleanup() {
  kill "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
}
trap cleanup EXIT

for _ in $(seq 1 100); do
  [ -s "$WORK/port" ] && break
  sleep 0.1
done
if [ ! -s "$WORK/port" ]; then
  echo "FAIL  測試伺服器起不來（沒有寫出 port）"
  exit 2
fi
PORT="$(cat "$WORK/port")"

if [ ! -x "$APP" ]; then
  echo "FAIL  找不到 ${APP}（先跑 ./scripts/build-app.sh）"
  exit 2
fi

# 本地請求不可以被代理接走。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

# 殘留的 Singleton 會令 app 靜靜退回 StubSurface。
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null
pkill -f "$APP" 2>/dev/null

echo "下載診斷：work=$WORK port=$PORT"
SCOPE_DOWNLOAD_BASE="http://127.0.0.1:$PORT" \
SCOPE_DOWNLOAD_SIZE="$BIG_BYTES" \
SCOPE_DOWNLOAD_CANCEL_AT="$CANCEL_AT" \
SCOPE_DOWNLOADS_DIR="$DOWNLOADS" \
SCOPE_DOWNLOAD_TEST="${SCOPE_DOWNLOAD_TEST:-3}" \
SCOPE_DOWNLOAD_QUIT="${SCOPE_DOWNLOAD_QUIT:-1}" \
"$APP" > "$WORK/app.log" 2>&1
APP_STATUS=$?

echo ""
echo "=== 引擎輸出（PASS／FAIL） ==="
grep -E "PASS |FAIL |結果：|\[state\]" "$WORK/app.log" | sed 's/^/  /'

# ---------------------------------------------------------------- 獨立核對
# 由 shell 直接看磁碟，核對 app 自己的斷言。
echo ""
echo "=== 獨立核對（shell 直接讀磁碟） ==="
VERIFY_FAIL=0
verify() {
  local label="$1" status="$2" detail="$3"
  # 0 才是成功：這裡收的是上一條 `[ … ]` 的 exit status。
  if [ "$status" = "0" ]; then
    echo "  PASS  ${label}（${detail}）"
  else
    echo "  FAIL  ${label}（${detail}）"
    VERIFY_FAIL=$((VERIFY_FAIL + 1))
  fi
}

size_of() { stat -f %z "$1" 2>/dev/null || echo -1; }

FIRST="$DOWNLOADS/big.bin"
SECOND="$DOWNLOADS/big (1).bin"
SLOW="$DOWNLOADS/slow.bin"

[ -f "$FIRST" ]; verify "第一個檔案存在" "$?" "$FIRST"
[ "$(size_of "$FIRST")" = "$BIG_BYTES" ]; verify "第一個檔案大小 == $BIG_BYTES" "$?" "$(size_of "$FIRST")"
[ -f "$SECOND" ]; verify "第二個檔案存在（同名沒有覆蓋）" "$?" "$SECOND"
[ "$(size_of "$SECOND")" = "$BIG_BYTES" ]; verify "第二個檔案大小 == $BIG_BYTES" "$?" "$(size_of "$SECOND")"
[ ! -e "$SLOW" ]; verify "已取消的下載沒有留下檔案" "$?" "$SLOW"
CRUMBS=$(find "$DOWNLOADS" -name '*.crdownload' | wc -l | tr -d ' ')
[ "$CRUMBS" = "0" ]; verify "下載目錄沒有 .crdownload 殘骸" "$?" "找到 $CRUMBS 個"

echo ""
echo "  目錄內容：$(ls -1 "$DOWNLOADS" | tr '\n' ' ')"

if grep -q "結果：PASS" "$WORK/app.log" && [ "$VERIFY_FAIL" = "0" ] && [ "$APP_STATUS" = "0" ]; then
  echo "總判定：PASS"
  echo "（診斷資料留在 ${WORK}）"
  exit 0
fi
echo "總判定：FAIL（app 結束碼 ${APP_STATUS}、獨立核對 ${VERIFY_FAIL} 條失敗）"
echo "（診斷資料留在 ${WORK}）"
exit 1
