#!/bin/bash
# 休眠驗收：量 renderer、footprint、主執行緒停頓。
# 用兩個不同 port 的本地伺服器：同源分頁（包括 file://）會共用一個 renderer，
# 那樣休眠兩個分頁也不會少兩個進程。
set -uo pipefail

# 由固定狀態開始，也不污染使用者的會話。
export SCOPE_SESSION_OFF=1
# 本地請求不可以被代理接走。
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

# --- 守衛測試頁 ---------------------------------------------------------

cat > "$WWW/plain.html" <<'HTML'
<!DOCTYPE html><meta charset="utf-8"><title>Guard Plain</title>
<style>html,body{margin:0;height:100%;background:#f7f7ff;font:16px -apple-system}</style>
<body><p style="text-align:center;padding-top:20%">guard plain</p></body>
HTML

# 用 `canvas.captureStream()` 造在播的 <video>：有聲 mp4 會被 autoplay 政策攔住。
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

# 這段 `<script>` 要保持純 ASCII，註解裡也不可以寫出 script 的結束標籤：
# HTML tokenizer 不認識 JS 註解，會提早結束元素，而頁面看起來照樣「載入完成」。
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

# 殘留的 Singleton 會令 app 靜靜退回 StubSurface。
rm -f "$HOME/Library/Caches/app.scope.browser/Singleton"{Lock,Socket,Cookie} 2>/dev/null
pkill -f "$APP" 2>/dev/null
sleep 1

URLS="http://127.0.0.1:$PORT1/a.html,http://127.0.0.1:$PORT2/b.html,file://$WWW/c.html"

echo "休眠診斷：work=$WORK port1=$PORT1 port2=$PORT2"

# -------------------------------------------------------------------- 診斷台
#
# 分開啟動 app：各階段的前提互相干擾。每個階段都要退出碼 0、`FAIL` 0 行，
# 而且 `PASS` 行數 == app 宣稱的條數 == 下表期望值，這樣才抓得到提早結束。
# 改動斷言要同步改下表的數字。

EXPECT_guards=18
EXPECT_budget=21
EXPECT_wake=111
EXPECT_guards2=38

stage_label() {
  case "$1" in
    guards) echo "C3 動作與快照" ;;
    budget) echo "C3 記憶體與停頓" ;;
    wake) echo "C4 還原" ;;
    guards2) echo "C5 七個守衛" ;;
    *) echo "未知階段" ;;
  esac
}

stage_expected() {
  case "$1" in
    guards) echo "$EXPECT_guards" ;;
    budget) echo "$EXPECT_budget" ;;
    wake) echo "$EXPECT_wake" ;;
    guards2) echo "$EXPECT_guards2" ;;
  esac
}

run_stage() {
  local name="$1" log="$2" extra=""
  # 只有守衛那一輪放寬自動播放，用來造出「有片在播」；守衛的判定條件沒有改。
  if [ "$name" = "guards2" ]; then
    extra="--autoplay-policy=no-user-gesture-required"
  fi
  SCOPE_HIB_TEST="$name" \
  SCOPE_HIB_OFF=0 \
  SCOPE_HIB_AFTER=0 \
  SCOPE_HIB_SCAN=0.3 \
  SCOPE_HIB_DIR="$WORK/snapshots" \
  SCOPE_HIB_URLS="$URLS" \
  SCOPE_GUARD_BASE="http://127.0.0.1:$PORT2" \
  SCOPE_HIB_QUIT=1 \
  "$APP" $extra > "$log" 2>&1
  echo $?
}

STAGE_ROWS=""
TOTAL_ASSERTIONS=0
GREEN_STAGES=0
STAGE_COUNT=0
FAILED=0

check_stage() {
  local name="$1" log="$2" status="$3"
  local expect passes fails claimed ok=0
  expect="$(stage_expected "$name")"
  passes=$(grep -c '^PASS  ' "$log" 2>/dev/null)
  fails=$(grep -c '^FAIL  ' "$log" 2>/dev/null)
  # 缺檔時 `grep -c` 回空字串，`[ "" -ne 0 ]` 會報錯並當成假，所以先補 0。
  [ -n "$passes" ] || passes=0
  [ -n "$fails" ] || fails=0
  # 用 sed 而不是 `grep -o '[0-9]*'`：BSD grep 遇到空匹配會整行不輸出。
  claimed=$(sed -n 's/.*結果：PASS（\([0-9][0-9]*\) 條）.*/\1/p' "$log" 2>/dev/null | tail -1)
  # 紅的那一輪印的是「結果：FAIL（N 條，M 條紅）」，一樣要對帳。
  [ -n "$claimed" ] || claimed=$(sed -n 's/.*結果：FAIL（\([0-9][0-9]*\) 條.*/\1/p' "$log" 2>/dev/null | tail -1)

  STAGE_COUNT=$((STAGE_COUNT + 1))
  TOTAL_ASSERTIONS=$((TOTAL_ASSERTIONS + passes))

  if [ ! -f "$log" ]; then
    echo "  ❌ ${name}：連 log 都沒有（${log}）"
    ok=1
  fi
  if [ "$status" -ne 0 ]; then
    echo "  ❌ ${name}：退出碼 ${status}"
    ok=1
  fi
  if [ "$fails" -ne 0 ]; then
    echo "  ❌ ${name}：有 ${fails} 條紅"
    grep '^FAIL  ' "$log" | head -5 | sed 's/^/       /'
    ok=1
  fi
  # 兩個數字由不同路徑產生（`finish()` 的計數器 vs 逐行 `print`），應該一致。
  if [ "$claimed" != "$passes" ]; then
    echo "  ❌ ${name}：宣稱「${claimed:-冇}」條，log 上卻有 ${passes} 行 PASS"
    ok=1
  fi
  if [ "$passes" -ne "$expect" ]; then
    echo "  ❌ ${name}：跑了 ${passes} 條，期望 ${expect}（提早結束？少跑一段？）"
    ok=1
  fi

  if [ "$ok" -eq 0 ]; then
    STAGE_ROWS="${STAGE_ROWS}  階段 ${name}：PASS、${passes} 條、0 紅（$(stage_label "$name")）
"
    GREEN_STAGES=$((GREEN_STAGES + 1))
  else
    STAGE_ROWS="${STAGE_ROWS}  階段 ${name}：FAIL、${passes} 條、${fails} 紅（$(stage_label "$name")）
"
    FAILED=1
  fi
}

ALL_STAGES="guards budget wake guards2"
WANTED="${SCOPE_HIB_STAGES:-$ALL_STAGES}"
PARTIAL=0
[ "$WANTED" = "$ALL_STAGES" ] || PARTIAL=1

for name in $WANTED; do
  log="$WORK/app-${name}.log"
  rm -f "$log"
  status="$(run_stage "$name" "$log")"
  check_stage "$name" "$log" "$status"
  sleep 1
done

echo ""
echo "=== 診斷台總表 ==="
printf '%s' "$STAGE_ROWS"
if [ "$PARTIAL" -eq 0 ]; then
  if [ "$FAILED" -eq 0 ]; then
    echo "  總計：PASS、${TOTAL_ASSERTIONS} 條斷言、${GREEN_STAGES}/${STAGE_COUNT} 階段綠"
  else
    echo "  總計：FAIL、${TOTAL_ASSERTIONS} 條斷言、${GREEN_STAGES}/${STAGE_COUNT} 階段綠"
  fi
else
  # 開發用的部分執行；`regress.sh` 會斷言「4/4 階段綠」，漏進去就會紅。
  echo "  部分執行：${WANTED}（開發用，不可以當成回歸）"
fi
echo ""

for name in $WANTED; do
  echo "=== 引擎輸出：${name}（$(stage_label "$name")）==="
  grep -E "PASS |FAIL |結果：|\[hib\]" "$WORK/app-${name}.log" | sed 's/^/  /'
  echo ""
done

# ------------------------------------------------------------------ 獨立核對
# 由 shell 直接看磁碟，核對 app 宣稱寫過的快照。
echo "=== 磁碟上的快照 ==="
COUNT="$(find "$WORK/snapshots" -name '*.png' 2>/dev/null | wc -l | tr -d ' ')"
SIZE_KB="$(du -sk "$WORK/snapshots" 2>/dev/null | awk '{print $1}')"
echo "  檔案數：${COUNT}，總大小：${SIZE_KB:-0} KB"

if [ "$COUNT" -lt 2 ]; then
  echo "  ❌ 至少兩個快照檔（現在 ${COUNT}）"
  FAILED=1
else
  echo "  ✅ 至少兩個快照檔"
fi

echo ""
if [ "$FAILED" -eq 0 ]; then
  echo "總判定：PASS"
  exit 0
fi
echo "總判定：FAIL（log：${WORK}）"
exit 1
