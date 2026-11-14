#!/bin/bash
# M3 C3 的休眠驗收台：真的休眠兩個分頁，量 renderer、footprint、主執行緒停頓。
#
# 為甚麼要一個真的 HTTP 伺服器：
#   「休眠兩個分頁之後 renderer 數下降 ≥ 2」這一條，前提是**兩個分頁各自有
#   一個 renderer**。同一個來源的 `file://` 分頁會共用一個 renderer（C4 實測：
#   5 個 file:// 分頁 → 1 個 renderer），那時關掉兩個也只會少 0–1 個進程，
#   而斷言會紅在一個與休眠無關的地方。
#   所以用**兩個不同 port** 的本地伺服器（不同來源）＋一個 file:// 頁。
#
# 為甚麼要兩個伺服器而不是 localhost 與 127.0.0.1：
#   `localhost` 會先試 ::1，而我們只想綁 127.0.0.1。兩個 port 沒有這個問題，
#   而且「不同 port 就是不同來源」是規格，不是巧合。
set -uo pipefail

# 診斷由固定狀態開始，而且不可以污染使用者的會話。
export SCOPE_SESSION_OFF=1
# 沙箱有 http_proxy：本地的請求也會被它接走。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Scope.app/Contents/MacOS/Scope"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/scope-hib-XXXXXX")"
WWW="$WORK/www"
mkdir -p "$WWW" "$WORK/snapshots"

cat > "$WWW/a.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Hib A</title>
<style>html,body{margin:0;height:100%;background:#f2f2f2;font:16px -apple-system}
.box{width:70%;height:60%;margin:8% auto;background:linear-gradient(135deg,#08f,#0f8);border-radius:12px}</style>
<body><div class="box"></div><p style="text-align:center">scope hibernate probe alpha</p></body>
HTML

cat > "$WWW/b.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Hib B</title>
<style>html,body{margin:0;height:100%;background:#fffaf0;font:16px -apple-system}
.box{width:70%;height:60%;margin:8% auto;background:linear-gradient(135deg,#f80,#f08);border-radius:12px}</style>
<body><div class="box"></div><p style="text-align:center">scope hibernate probe beta</p></body>
HTML

cat > "$WWW/c.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Hib C</title>
<style>html,body{margin:0;height:100%;background:#f0fff8;font:16px -apple-system}
.box{width:70%;height:60%;margin:8% auto;background:linear-gradient(135deg,#08f,#80f);border-radius:12px}</style>
<body><div class="box"></div><p style="text-align:center">scope hibernate probe gamma</p></body>
HTML

# --- M3 C5 的守衛測試頁 -------------------------------------------------

cat > "$WWW/plain.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard Plain</title>
<style>html,body{margin:0;height:100%;background:#f7f7ff;font:16px -apple-system}</style>
<body><p style="text-align:center;padding-top:20%">guard plain</p></body>
HTML

# 一個真的在播的 <video>。
#
# `canvas.captureStream()` 而不是 `<video autoplay src="x.mp4">`：Chromium
# 的 autoplay 政策會攔下有聲自動播放（要有使用者手勢），於是「影片在播」
# 這個前提永遠不成立，測試會紅在一個與守衛無關的地方。canvas 串流沒有
# 音軌，不受那個政策限制，而 `muted` 仍然是 false —— 剛好落在守衛的
# 判定條件裡。
cat > "$WWW/media.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard Media</title>
<style>html,body{margin:0;height:100%;background:#fff0f0;font:16px -apple-system}</style>
<body>
<video id="v" playsinline style="width:160px;height:120px;background:#000"></video>
<script>
var c = document.createElement('canvas'); c.width = 64; c.height = 64;
var ctx = c.getContext('2d'); var i = 0;
setInterval(function () {
  i = (i + 7) % 360;
  ctx.fillStyle = 'hsl(' + i + ',80%,50%)';
  ctx.fillRect(0, 0, 64, 64);
}, 100);
var v = document.getElementById('v');
// **先靜音再起播，起播之後才解除靜音。**
//
// Chromium 的 autoplay 政策在 `play()` 那一刻看 `muted`：沒有聲音軌的串流
// 仍然可能被攔（C5 實測：paused 一直 true、ready=4、tracks=1）。靜音起播
// 一定准，而 `muted` 之後改回 false 不會重新觸發政策 —— 這樣才造得出
// 「真的在播、而且不是靜音」那個狀態（守衛要的正是它）。
v.muted = true;
v.srcObject = c.captureStream(10);
v.play().then(function () { v.muted = false; });
</script>
</body>
HTML

cat > "$WWW/form.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard Form</title>
<style>html,body{margin:0;height:100%;background:#fff8e8;font:16px -apple-system}
input{font-size:20px;width:320px;margin:24px}</style>
<body><input id="t" autofocus></body>
HTML

cat > "$WWW/postform.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard POST Form</title>
<style>html,body{margin:0;height:100%;background:#f0fff0;font:16px -apple-system}</style>
<body>
<form id="f" method="POST" action="post">
  <input name="x" value="1">
  <button type="submit">送出</button>
</form>
</body>
HTML

# 這段 `<script>` 刻意保持純 ASCII、而且**不可以在註解裡寫出結束標籤**。
#
# 實測（C5）：第一版在 JS 的 `//` 註解裡寫了一句例子，裡面含有 script 的
# 結束標籤。HTML 的 tokenizer 不認識 JS 註解 —— 它見到那個字串就結束
# `<script>` 元素，於是後面的程式碼變成頁面上的文字。症狀極難看：
# `readyState` 是 complete、`document.scripts.length` 是 1、
# `document.scripts[0].text` 是空字串、`typeof` 全部 undefined ——
# 「頁面載入完成」那些前提全部會過，只有實際行為不對。
# 同一個坑日後會再踩（`document.write`、模板字串、書籤工具都會），
# 所以這一條寫在這裡而不是只修一次。
cat > "$WWW/dialog.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard Dialog</title>
<style>html,body{margin:0;height:100%;background:#fdf;font:16px -apple-system}</style>
<body>before
<script>
window.__scopeAlerted = 0;
function scopeProbeAlert() {
  window.__scopeAlerted++;
  alert('scope guard probe');
}
window.addEventListener('load', function () {
  setTimeout(scopeProbeAlert, 200);
});
</script>
after</body>
HTML

cat > "$WORK/server.py" <<'PY'
import http.server
import sys
import time

www, port_file = sys.argv[1], sys.argv[2]

SLOW_PAGE = b"<!DOCTYPE html><meta charset=utf-8><title>Guard Slow</title>" \
            b"<body style='background:#eef'>slow page</body>"
POST_PAGE = b"<!DOCTYPE html><meta charset=utf-8><title>Guard POST Result</title>" \
            b"<body style='background:#efe'>post result</body>"


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=www, **kwargs)

    def log_message(self, *args):
        pass

    def guess_type(self, path):
        # 帶 charset。`SimpleHTTPRequestHandler` 預設回 `text/html` 而沒有
        # 編碼，Chrome 於是用 windows-1252 解，頁面裡的中文全部變成 mojibake。
        # 這不是 C5 那個 bug 的原因（那個是註解裡的結束標籤），但測試頁有
        # 中文，而 mojibake 會令人以為自己看錯檔案。
        kind = super().guess_type(path)
        if kind.startswith("text/") and "charset" not in kind:
            return kind + "; charset=utf-8"
        return kind

    def _html(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # 12 秒才回應：用來製造「仍在載入」那個狀態。
        #
        # 延遲要在**送標頭之前**。先送標頭再睡的話，瀏覽器會認為導航已經
        # 開始而 `isLoading` 在某些時機會提早變 false —— 那條守衛就驗不到。
        if self.path.split("?")[0] == "/slow":
            time.sleep(12)
            self._html(SLOW_PAGE)
            return
        super().do_GET()

    def do_POST(self):
        # 讀走 body 才可以回回應（不讀的話連線會卡住）。
        length = int(self.headers.get("Content-Length", "0") or "0")
        self.rfile.read(length)
        self._html(POST_PAGE)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PY

python3 "$WORK/server.py" "$WWW" "$WORK/port1" &
PID1=$!
python3 "$WORK/server.py" "$WWW" "$WORK/port2" &
PID2=$!
cleanup() {
  kill "$PID1" "$PID2" 2>/dev/null
  wait "$PID1" "$PID2" 2>/dev/null
}
trap cleanup EXIT

for _ in $(seq 1 100); do
  [ -s "$WORK/port1" ] && [ -s "$WORK/port2" ] && break
  sleep 0.1
done
if [ ! -s "$WORK/port1" ] || [ ! -s "$WORK/port2" ]; then
  echo "FAIL  測試伺服器起不來（沒有寫出 port）"
  exit 2
fi
PORT1="$(cat "$WORK/port1")"
PORT2="$(cat "$WORK/port2")"

if [ ! -x "$APP" ]; then
  echo "FAIL  找不到 ${APP}（先跑 ./scripts/build-app.sh）"
  exit 2
fi

# CEF 的 Singleton 殘留會令 app 靜默 fallback 到 StubSurface。
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null
pkill -f "2026-10-23-16-49-43/build/Scope.app/Contents/MacOS/Scope" 2>/dev/null
sleep 1

URLS="http://127.0.0.1:$PORT1/a.html,http://127.0.0.1:$PORT2/b.html,file://$WWW/c.html"

echo "休眠診斷：work=$WORK port1=$PORT1 port2=$PORT2"

# 兩輪，兩次啟動。
#
# 為甚麼不是一次跑完：C3（守衛＋預算）要三個分頁、要量進程；C4（還原）要
# 來回切十次、每次都要等一次休眠。兩者的前提互相干擾，而且合起來跑會令
# 任何一條紅都要先花幾十秒才知道是哪一輪。
run_mode() {
  local mode="$1"
  local log="$2"
  SCOPE_HIB_TEST="$mode" \
  SCOPE_HIB_OFF=0 \
  SCOPE_HIB_AFTER=0 \
  SCOPE_HIB_SCAN=0.3 \
  SCOPE_HIB_DIR="$WORK/snapshots" \
  SCOPE_HIB_URLS="$URLS" \
  SCOPE_HIB_QUIT=1 \
  "$APP" > "$log" 2>&1
  echo $?
}

STATUS_A="$(run_mode "${SCOPE_HIB_TEST:-all}" "$WORK/app.log")"
sleep 1
STATUS_B="$(run_mode "wake" "$WORK/app-wake.log")"
sleep 1
# 第三輪：七個守衛。與前兩輪分開的理由同上一樣 —— 它要 POST、要 6 秒的慢頁、
# 要一個真的在播的影片，任何一項與前兩輪的頁面混在一起都會互相干擾。
# `--autoplay-policy=no-user-gesture-required` 只是為了**造出**「有片在播」
# 那個狀態：Chromium 預設會攔下沒有使用者手勢的有聲自動播放（實測：
# `play()` 之後 paused 仍然是 true，而把 muted 由 true 改回 false 會令它
# 立刻再被暫停）。守衛本身的判定條件沒有因此放寬 —— 它讀的仍然是
# `!paused && readyState > 2 && !muted`。
SCOPE_HIB_TEST="guards2" \
SCOPE_HIB_OFF=0 \
SCOPE_HIB_AFTER=0 \
SCOPE_HIB_SCAN=0.3 \
SCOPE_HIB_DIR="$WORK/snapshots" \
SCOPE_GUARD_BASE="http://127.0.0.1:$PORT2" \
SCOPE_HIB_QUIT=1 \
"$APP" --autoplay-policy=no-user-gesture-required > "$WORK/app-guards.log" 2>&1
STATUS_C=$?
STATUS=$(( STATUS_A != 0 || STATUS_B != 0 || STATUS_C != 0 ))

echo ""
echo "=== 引擎輸出：守衛與預算（PASS／FAIL） ==="
grep -E "PASS |FAIL |結果：|\[hib\]" "$WORK/app.log" | sed 's/^/  /'
echo ""
echo "=== 引擎輸出：還原（PASS／FAIL） ==="
grep -E "PASS |FAIL |結果：|\[hib\]" "$WORK/app-wake.log" | sed 's/^/  /'
echo ""
echo "=== 引擎輸出：七個守衛（PASS／FAIL） ==="
grep -E "PASS |FAIL |結果：|\[hib\]" "$WORK/app-guards.log" | sed 's/^/  /'

# ------------------------------------------------------------------ 獨立核對
#
# 上面的斷言是 app 自己講的。這裡再由 shell 直接看磁碟：快照檔有幾個、
# 幾大。兩邊都要對 —— 一份「app 說寫了但磁碟上不存在」的報告是最差的一種。
echo ""
echo "=== 磁碟上的快照 ==="
COUNT="$(find "$WORK/snapshots" -name '*.png' 2>/dev/null | wc -l | tr -d ' ')"
TOTAL="$(du -sk "$WORK/snapshots" 2>/dev/null | awk '{print $1}')"
echo "  檔案數：${COUNT}，總大小：${TOTAL:-0} KB"

FAILED=0
if [ "$COUNT" -lt 2 ]; then
  echo "  ❌ 至少兩個快照檔（現在 ${COUNT}）"
  FAILED=1
else
  echo "  ✅ 至少兩個快照檔"
fi
if [ "$STATUS_A" -ne 0 ]; then
  echo "  ❌ 守衛與預算那一輪退出碼 ${STATUS_A}"
  FAILED=1
fi
if [ "$STATUS_B" -ne 0 ]; then
  echo "  ❌ 還原那一輪退出碼 ${STATUS_B}"
  FAILED=1
fi
if [ "$STATUS_C" -ne 0 ]; then
  echo "  ❌ 守衛那一輪退出碼 ${STATUS_C}"
  FAILED=1
fi

echo ""
if [ "$FAILED" -eq 0 ]; then
  echo "總判定：PASS"
  exit 0
fi
echo "總判定：FAIL（log：${WORK}/app.log）"
exit 1
