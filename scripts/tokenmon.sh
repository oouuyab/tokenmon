#!/bin/sh
# tokenmon을 macOS LaunchAgent로 백그라운드에서 돌린다.
#
# pm2 같은 데몬 아래에서 띄우면 키체인 접근이 막혀 Claude 토큰을 못 읽는 일이 있었다
# (2026-12, security가 "User interaction is not allowed"로 실패). LaunchAgent는
# 로그인 세션에서 돌아서 키체인을 읽을 수 있다.
#
#   scripts/tokenmon.sh start      # 없으면 설치하고 실행 (이미 돌고 있으면 그대로)
#   scripts/tokenmon.sh restart    # 재실행 (코드를 고친 뒤)
#   scripts/tokenmon.sh stop       # 끄기 (다음 로그인 때는 다시 뜬다)
#   scripts/tokenmon.sh status     # 실행 상태와 마지막 사용량 조회 시각
#   scripts/tokenmon.sh logs       # 로그 따라 보기
#   scripts/tokenmon.sh uninstall  # 끄고 LaunchAgent 제거 (로그인 때도 안 뜸)
set -eu

# 심볼릭 링크로 실행해도 plist에는 실제 경로를 적는다
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
LABEL=${TOKENMON_LABEL:-com.$(id -un).tokenmon}
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs/tokenmon"
CONFIG="$HOME/Library/Application Support/tokenmon/config.json"
ELECTRON="$ROOT/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron"
DOMAIN="gui/$(id -u)"

die() { echo "tokenmon: $*" >&2; exit 1; }

write_plist() {
  [ -x "$ELECTRON" ] || die "Electron이 없습니다. $ROOT 에서 npm install을 먼저 실행하세요."
  mkdir -p "$LOG_DIR" "$(dirname "$PLIST")"
  # 정상 종료(메뉴의 '종료')는 그대로 두고, 비정상 종료나 외장 디스크가 아직 안 붙어
  # 실행에 실패한 경우만 ThrottleInterval 간격으로 다시 띄운다.
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$ELECTRON</string>
		<string>.</string>
	</array>
	<key>WorkingDirectory</key>
	<string>$ROOT</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin</string>
	</dict>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>StandardOutPath</key>
	<string>$LOG_DIR/tokenmon.log</string>
	<key>StandardErrorPath</key>
	<string>$LOG_DIR/tokenmon.err</string>
</dict>
</plist>
EOF
  plutil -lint -s "$PLIST" || die "plist 형식 오류: $PLIST"
}

loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }

pid() { launchctl print "$DOMAIN/$LABEL" 2>/dev/null | awk '/^\tpid = / { print $3 }'; }

start() {
  [ -f "$PLIST" ] || { write_plist; echo "LaunchAgent 설치: $PLIST"; }
  if loaded; then
    # 메뉴에서 '종료'하면 등록만 남아 있으므로 다시 띄운다. 돌고 있으면 건드리지 않는다.
    [ -n "$(pid)" ] || launchctl kickstart "$DOMAIN/$LABEL"
  else
    launchctl bootstrap "$DOMAIN" "$PLIST"
  fi
  wait_running
}

restart() {
  # 경로가 바뀌었을 수 있으니 plist를 새로 쓰고 다시 등록한다
  loaded && launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  write_plist
  # bootout은 비동기라 곧바로 bootstrap하면 "Input/output error"가 날 수 있다
  i=0; while loaded && [ $i -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
  launchctl bootstrap "$DOMAIN" "$PLIST"
  wait_running
}

stop() {
  loaded || { echo "실행 중이 아닙니다."; return; }
  # 시그널로 끄면 launchd가 비정상 종료로 보고 KeepAlive로 다시 띄우므로 등록째 내린다.
  # plist는 남아 있어서 다음 로그인 때는 다시 뜬다.
  launchctl bootout "$DOMAIN/$LABEL"
  echo "종료했습니다. 다시 켜려면: $0 start"
}

uninstall() {
  loaded && launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$PLIST"
  echo "LaunchAgent를 제거했습니다. 로그($LOG_DIR)는 남겨 둡니다."
}

wait_running() {
  i=0; while [ -z "$(pid)" ] && [ $i -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
  p=$(pid)
  [ -n "$p" ] || die "실행에 실패했습니다. 로그: $LOG_DIR/tokenmon.err"
  echo "실행 중 (pid $p)"
}

status() {
  if ! loaded; then echo "LaunchAgent가 등록돼 있지 않습니다. ($0 start)"; return; fi
  p=$(pid)
  if [ -n "$p" ]; then echo "실행 중 (pid $p)"; else echo "등록됨, 실행 중 아님"; fi
  [ -f "$CONFIG" ] || return 0
  # shellcheck disable=SC2016 # 셸이 아니라 node가 읽는 템플릿 문자열이다
  node -e '
    const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const e = c.usageCache && c.usageCache[c.source];
    if (!e) { console.log(`소스 ${c.source}: 조회 기록 없음`); process.exit(0); }
    const min = Math.round((Date.now() - e.at) / 60000);
    const w = e.usage && e.usage.weekly;
    console.log(`소스 ${c.source}: 마지막 조회 ${new Date(e.at).toLocaleString("ko-KR")} (${min}분 전), 주간 ${w ? w.pct + "%" : "-"}`);
    if (min > 3 * (c.pollIntervalMin || 5)) console.log("조회가 한동안 성공하지 않았습니다. 로그를 확인하세요.");
  ' "$CONFIG"
}

case "${1:-}" in
  start) start ;;
  restart) restart ;;
  stop) stop ;;
  status) status ;;
  logs) mkdir -p "$LOG_DIR"; touch "$LOG_DIR/tokenmon.log" "$LOG_DIR/tokenmon.err"; exec tail -f "$LOG_DIR/tokenmon.log" "$LOG_DIR/tokenmon.err" ;;
  uninstall) uninstall ;;
  *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
