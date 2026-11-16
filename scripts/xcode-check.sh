#!/bin/zsh
# Xcode 就緒檢查（M4 前置）。
#
# 為甚麼要有這支：M4 的 C3 起全部卡在「這部機有冇一個**完整的** Xcode」。
# 而「有 Xcode.app」與「build 得到 Chromium」係兩件事 —— 後者要 xcode-select
# 指過去、要 license 接受、要 SDK 在 Xcode.app 裡面（不是 CLT 那份）。
# 所以這裡逐項驗，並且講清楚缺哪一項、要打甚麼命令。
#
# 用法：
#   ./scripts/xcode-check.sh          # 檢查一次
#   ./scripts/xcode-check.sh --wait   # 等到就緒為止（每 15 秒一次，最多 60 分鐘）
#
# 退出碼：0 就緒；3 冇 Xcode.app；4 有 Xcode 但 xcode-select 仍指 CLT；
#        5 license 未接受；6 磁碟不足。

set -u

WAIT=0
[ "${1:-}" = "--wait" ] && WAIT=1

# Chromium 的 component debug build 連源碼大約 100GB；留 40GB 安全線。
NEED_GB=140

check_once() {
  local problems=0

  # 1. 有沒有 Xcode.app（不是 CLT）
  #
  # 注意：唔可以用 `/Applications/Xcode*.app` 配名字 —— 它會匹配到 `Xcodes.app`
  # （那個下載工具本身）。第一版就中了：報告說「✅ Xcode.app：/Applications/Xcodes.app」，
  # 然後叫你去 `xcode-select -s /Applications/Xcodes.app/Contents/Developer`，
  # 一個不存在的路徑。判據要係「裡面有完整的 Developer 目錄」。
  local app=""
  for candidate in /Applications/Xcode*.app; do
    [ -x "$candidate/Contents/Developer/usr/bin/xcodebuild" ] && app="$candidate"
  done
  if [ -z "$app" ]; then
    echo "  ❌ /Applications 冇完整 Xcode.app（只有 Command Line Tools）"
    problems=3
  else
    echo "  ✅ Xcode.app：$app"
  fi

  # 2. xcode-select 指去哪裡
  local dev
  dev="$(xcode-select -p 2>/dev/null)"
  echo "     xcode-select -p → ${dev:-（空）}"
  if [ -n "$app" ] && [[ "$dev" != "$app/Contents/Developer" ]]; then
    echo "  ❌ 仍指 CLT。要打："
    echo "       sudo xcode-select -s \"$app/Contents/Developer\""
    [ "$problems" -eq 0 ] && problems=4
  fi

  # 3. xcodebuild 版本（這一條會同時證明 license 與 CLT 都通了）
  if [ -n "$app" ] && [ "$problems" -eq 0 ]; then
    local ver
    ver="$(xcodebuild -version 2>&1 | head -2 | tr '\n' ' ')"
    if [[ "$ver" == *"requires Xcode"* ]] || [[ "$ver" == *"error"* ]]; then
      echo "  ❌ xcodebuild 報錯：$ver"
      problems=4
    else
      echo "  ✅ $ver"
    fi
  fi

  # 4. SDK 是不是 Xcode 的那一份
  local sdk
  sdk="$(xcrun --show-sdk-path 2>/dev/null)"
  local sdkver
  sdkver="$(xcrun --show-sdk-version 2>/dev/null)"
  if [ -n "$sdk" ]; then
    echo "     SDK：$sdk（$sdkver）"
    if [ -n "$app" ] && [[ "$sdk" != *"$app"* ]]; then
      echo "  ❌ SDK 仍然來自 CLT，不是 Xcode。xcode-select 未生效"
      problems=4
    fi
  fi

  # 5. license
  if [ -n "$app" ] && [ "$problems" -eq 0 ]; then
    if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
      echo "  ⚠️  首次啟動未完成（可能要接受 license 或裝額外元件）。要打："
      echo "       sudo xcodebuild -license accept"
    else
      echo "  ✅ 首次啟動已完成"
    fi
  fi

  # 6. 磁碟
  local avail
  avail="$(df -g /System/Volumes/Data | tail -1 | awk '{print $4}')"
  if [ "${avail:-0}" -lt "$NEED_GB" ]; then
    echo "  ❌ 磁碟只有 ${avail}GB，需要 ${NEED_GB}GB（源碼＋一份 out/）"
    [ "$problems" -eq 0 ] && problems=6
  else
    echo "  ✅ 磁碟 ${avail}GB 可用（需要 ${NEED_GB}GB）"
  fi

  # 7. 順帶報告：這部機的 Xcode 上限由 macOS 決定
  echo "     macOS $(sw_vers -productVersion)（Xcode 版本上限受它限制）"

  return "$problems"
}

if [ "$WAIT" -eq 0 ]; then
  echo "== Xcode 就緒檢查 =="
  check_once
  rc=$?
  echo ""
  [ "$rc" -eq 0 ] && echo "結果：就緒（可以行 C3）" || echo "結果：未就緒（退出碼 $rc）"
  exit "$rc"
fi

echo "== 等 Xcode 裝好（每 15 秒檢查，最多 60 分鐘）=="
for i in $(seq 1 240); do
  if check_once >/tmp/xcode-check.log 2>&1; then
    cat /tmp/xcode-check.log
    echo ""
    echo "結果：就緒（第 $i 次檢查）"
    exit 0
  fi
  if [ $((i % 8)) -eq 0 ]; then
    echo "  …仍然未就緒（已等 $((i * 15)) 秒）"
  fi
  sleep 15
done
cat /tmp/xcode-check.log
echo "結果：等了 60 分鐘仍未就緒"
exit 3
