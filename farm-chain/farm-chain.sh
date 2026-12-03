#!/bin/bash
# Chain-run BetterGI (Genshin), OneDragon (ZZZ) and, with ARKNIGHTS=1, MAA (Arknights), like
# OneDragon-ScriptChainer's 01.yml.
# For each step: start the game from Steam (MAA starts Arknights itself), start the tool, wait until
# the game or the tool closes (or the timeout), then kill both by stopping the game's wineserver. A step is retried
# once if the game dies right after the tool starts, the tool hangs at startup (READY) or it hits a
# known error loop (STUCK). With DISCORD_WEBHOOK set in config.sh, the result is posted to Discord.
#
#   ./farm-chain.sh           run all steps
#   ./farm-chain.sh zzz       run only the named steps (genshin, zzz, arknights)
# While a step runs the game is kept in the foreground; Ctrl+C stops the chain, the game and the tool.
# Log: ~/.cache/farm-chain/chain-<date>.log
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(dirname "$HERE")"
[ -f "$HERE/config.sh" ] || { echo "copy config.example.sh to config.sh and edit it first" >&2; exit 1; }
. "$HERE/config.sh"
: "${GI_APPID:?set GI_APPID in config.sh}" "${ZZZ_APPID:?set ZZZ_APPID in config.sh}"
STEAM_ROOT="${STEAM_ROOT:-$HOME/.steam/steam}"
PROTON_DIR="${PROTON_DIR:-$STEAM_ROOT/steamapps/common/Proton 9.0 (Beta)}"
BGI_DIR="${BGI_DIR:-$HOME/Games/BetterGI}"
OD_DIR="${OD_DIR:-$HOME/Games/ZZZ_OD}"
ARK_MAA_DIR="${ARK_MAA_DIR:-$HOME/Games/Arknights/MAA}"
RAISE="$REPO/zzz-onedragon/raise_game.py"

# name | Steam shortcut app ID | game exe | tool command | tool exe (Wine argv[0]) | timeout (s)
STEPS=(
  "genshin|$GI_APPID|GenshinImpact.exe|$REPO/genshin-bettergi/bettergi.sh startOneDragon|BetterGI.exe|${GI_TIMEOUT:-2400}"
  "zzz|$ZZZ_APPID|ZenlessZoneZero.exe|$REPO/zzz-onedragon/zzz-od.sh run -c|python.exe|${ZZZ_TIMEOUT:-1200}"
)
# Arknights is not a Steam game here: MAA starts the client in its own prefix (arknights-maa/).
[ "${ARKNIGHTS:-0}" = 1 ] &&
  STEPS+=("arknights|-|Arknights.exe|$REPO/arknights-maa/maa.sh run|MAA.exe|${ARK_TIMEOUT:-3600}")
# Steps whose tool starts the game, and how to stop such a step's prefix
declare -A SELF_LAUNCH=([arknights]=1)
declare -A KILL=([arknights]="$REPO/arknights-maa/maa.sh kill")
GAME_START_TIMEOUT=300   # Steam may need to start first
GAME_START_TRIES=6       # launches before giving up; Genshin often dies within ~20s on the first 2-3
GAME_LOAD_WAIT=20        # let the game get past its splash before the tool looks at it
DIAG_KEEP=20             # failed launches to keep diagnostics for (~/.cache/farm-chain/diag/)
EARLY_EXIT=120           # game closing this soon after the tool started = launch crash, retry the step
STEP_TRIES=2             # attempts per step for retryable failures (early game exit, stuck/hung tool)
READY_TIMEOUT=300        # tool must log its READY line within this many seconds, or it is treated as hung

# Tool stuck in an error loop: "log file|grep -E pattern". The log is truncated when the tool starts.
# BetterGI under Wine sometimes gets its overlay window maximized; then every Show() throws, all
# one-dragon tasks fail at TaskRunner.Init and BetterGI idles until the timeout.
declare -A STUCK=(
  [genshin]="$HOME/.cache/bettergi-wine.log|ShowActivated is false and WindowState is set to Maximized"
)
# Tool got past its startup: "log file|grep -E pattern", only lines written after the tool started
# count. %DATE% becomes YYYYMMDD. Both tools have been seen hanging silently right after loading
# their OCR models (BetterGI before its one-dragon config, OneDragon before entering the game).
declare -A READY=(
  [genshin]="$BGI_DIR/log/better-genshin-impact%DATE%.log|启用一条龙配置"
  [zzz]="$OD_DIR/.log/log.txt|指令\[ 进入游戏 \]"
  [arknights]="$ARK_MAA_DIR/debug/gui.log|开始任务"
)

LOG_DIR="$HOME/.cache/farm-chain"; mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/chain-$(date +%Y%m%d).log"
exec > >(tee -a "$LOG") 2>&1
exec 9>"$LOG_DIR/chain.lock"   # children get 9>&- so Steam etc. do not keep the lock
flock -n 9 || { echo "farm-chain is already running"; exit 1; }

log() { echo "[$(date +%H:%M:%S)] $*"; }
notify() { notify-send -a farm-chain "farm-chain" "$*" 2>/dev/null || true; }
discord() {  # post to DISCORD_WEBHOOK (config.sh), if set
  [ -n "$DISCORD_WEBHOOK" ] || return 0
  python3 -c 'import json, sys; print(json.dumps({"content": sys.argv[1][:1900]}))' "$*" |
    curl -fsS -m 20 -H 'Content-Type: application/json' -d @- "$DISCORD_WEBHOOK" >/dev/null ||
    log "discord notification failed"
}
file_size() { stat -c %s "$1" 2>/dev/null || echo 0; }
# grep -E $3 in what was appended to $1 since it was $2 bytes long (whole file if it got rotated)
grep_since() {
  local from=$2; [ "$(file_size "$1")" -lt "$from" ] && from=0
  tail -c +$((from + 1)) "$1" 2>/dev/null | grep -qE "$3"
}
# Wine sets argv[0] to the program's Windows path, e.g. "Z:\home\...\GenshinImpact.exe"
wine_running() { pgrep -f "^[A-Z]:.*\\\\${1//./[.]}( |$)" >/dev/null; }
window_exists() {
  local w
  for w in $(xprop -root _NET_CLIENT_LIST 2>/dev/null | sed 's/.*# //; s/,//g'); do
    xprop -id "$w" WM_CLASS 2>/dev/null | grep -q "\"steam_app_$1\"" && return 0
  done
  return 1
}
game_is_active() {
  local w; w=$(xprop -root _NET_ACTIVE_WINDOW 2>/dev/null | sed 's/.*# //; s/,.*//')
  xprop -id "$w" WM_CLASS 2>/dev/null | grep -q "\"steam_app_$1\""
}
# Diagnostics for failed game launches: screenshots taken while the game was loading and right
# after it died, the window and process lists, the game's own logs, and Steam's process log.
shot() { xwd -root -silent 2>/dev/null | ffmpeg -loglevel error -y -f xwd_pipe -i - -q:v 4 "$1" 2>/dev/null; }
game_dir_of() {  # unix dir of a running Wine exe, from its argv[0] "Z:\home\...\Game.exe"
  local pid; pid=$(pgrep -f "^[A-Z]:.*\\\\${1//./[.]}( |$)" | head -1) || return
  tr '\0' '\n' <"/proc/$pid/cmdline" | head -1 | sed 's/^Z://; s|\\|/|g; s|/[^/]*$||'
}
save_diag() {  # dir appid game game-dir
  local d=$1 appid=$2 game=$3 gdir=$4 pfx="$STEAM_ROOT/steamapps/compatdata/$2/pfx" w
  shot "$d/3-after-exit.jpg"
  for w in $(xprop -root _NET_CLIENT_LIST 2>/dev/null | sed 's/.*# //; s/,//g'); do
    echo "$w $(xprop -id "$w" WM_CLASS _NET_WM_NAME _NET_WM_STATE 2>/dev/null | tr '\n' ' ')"
  done >"$d/windows.txt"
  pgrep -af '^[A-Z]:' >"$d/wine-processes.txt"
  # files the game and Wine wrote during this launch (game logs, crash dumps, driver errors)
  { [ -n "$gdir" ] && find "$gdir" -maxdepth 2 -type f -newer "$d/.start" -size -20M
    find "$pfx/drive_c/users/steamuser/AppData" "$pfx/drive_c/users/steamuser/Temp" -type f -newer "$d/.start" -size -20M
  } 2>/dev/null | head -50 | while read -r f; do cp -p "$f" "$d/$(echo "${f#$HOME/}" | tr '/ ' '__')"; done
  grep -a "AppID $(python3 -c "print(($appid << 32) | 0x02000000)") " "$STEAM_ROOT/logs/gameprocess_log.txt" 2>/dev/null |
    awk -v since="$(date -r "$d/.start" '+[%F %T]')" 'substr($0, 1, 21) >= since' >"$d/steam-gameprocess.txt"
  ls -1dt "$LOG_DIR"/diag/*/ 2>/dev/null | tail -n +$((DIAG_KEEP + 1)) | xargs -r rm -rf
  log "diagnostics saved to $d"
}

kill_prefix() {  # name appid; stops the game, the tool and anything else in that prefix
  if [ -n "${KILL[$1]}" ]; then ${KILL[$1]} 2>/dev/null; return; fi
  WINEPREFIX="$STEAM_ROOT/steamapps/compatdata/$2/pfx" "$PROTON_DIR/files/bin/wineserver" -k 2>/dev/null
}

start_game() {  # name appid game-exe; returns 0 once the game is running with a window
  # Right after boot the first launch of a HoYo game often dies within ~30s (Genshin: anti-cheat
  # crash, no window; ZZZ: empty window frame). A relaunch a few seconds later works, so retry at
  # once instead of waiting for the window timeout, and do not reset the prefix in between.
  local name=$1 appid=$2 game=$3 try t seen diag gdir
  if window_exists "$appid" && wine_running "$game"; then return 0; fi
  for ((try = 1; try <= GAME_START_TRIES; try++)); do
    diag="$LOG_DIR/diag/$(date +%Y%m%d-%H%M%S)-${game%.exe}-$try"; gdir=
    mkdir -p "$diag" && touch "$diag/.start"
    log "launching $game from Steam (attempt $try)"
    steam "steam://rungameid/$(python3 -c "print(($appid << 32) | 0x02000000)")" >/dev/null 2>&1 9>&- &
    seen=0
    for ((t = 0; t < GAME_START_TIMEOUT; t += 2)); do
      sleep 2
      if wine_running "$game"; then
        seen=1
        [ -n "$gdir" ] || gdir=$(game_dir_of "$game")
        if window_exists "$appid"; then
          shot "$diag/1-window-shown.jpg"
          sleep $((GAME_LOAD_WAIT / 2))
          shot "$diag/2-loading.jpg"
          sleep $((GAME_LOAD_WAIT - GAME_LOAD_WAIT / 2))
          if wine_running "$game"; then rm -rf "$diag"; return 0; fi
          break
        fi
      elif [ "$seen" = 1 ]; then
        break   # the game process started and died
      fi
    done
    log "$game did not start properly (attempt $try, ${t}s)"
    save_diag "$diag" "$appid" "$game" "$gdir"
    # A dead game can leave its window frame behind; only then clear the prefix
    if window_exists "$appid"; then kill_prefix "$name" "$appid"; fi
    sleep 3
  done
  kill_prefix "$name" "$appid"
  return 1
}

run_step() {
  local name=$1 appid=$2 game=$3 cmd=$4 tool=$5 timeout=$6 t tool_pid result rc
  log "== $name: start"; notify "$name: starting"

  # Bring the game (through its launcher) and the tool up to date first; see updates.sh
  local prep
  prep=$("$HERE/updates.sh" prepare "$name" 9>&-); rc=$?
  STEP_NOTE=$(sed -n 's/^note: //p' <<<"$prep" | paste -sd ';' | sed 's/;/; /g')
  if [ "$rc" != 0 ]; then
    log "$name: the game is not up to date, skipping"; notify "$name: game not up to date"
    STEP_RESULT="skipped, game not up to date"
    return 1
  fi

  local self=${SELF_LAUNCH[$name]:-0} seen=0
  if [ "$self" = 1 ]; then
    : # the tool starts the game
  elif ! start_game "$name" "$appid" "$game"; then
    log "$name: game failed to start, skipping"; notify "$name: game failed to start"
    STEP_RESULT="game failed to start"
    return 1
  else
    python3 "$RAISE" "steam_app_$appid"; seen=1
  fi

  local stuck_log= stuck_re=
  if [ -n "${STUCK[$name]}" ]; then
    IFS='|' read -r stuck_log stuck_re <<<"${STUCK[$name]}"
    : >"$stuck_log" 2>/dev/null   # drop the previous run's output so it cannot match
  fi

  local ready_log= ready_re= ready_from=0 ready=0
  if [ -n "${READY[$name]}" ]; then
    IFS='|' read -r ready_log ready_re <<<"${READY[$name]}"
    ready_log=${ready_log//%DATE%/$(date +%Y%m%d)}
    ready_from=$(file_size "$ready_log")
  else
    ready=1
  fi

  log "starting: $cmd"
  setsid $cmd </dev/null >>"$LOG_DIR/$name-tool.log" 2>&1 9>&- &
  tool_pid=$!
  CUR_NAME=$name CUR_APPID=$appid CUR_PID=$tool_pid

  result=timeout
  for ((t = 0; t < timeout; t += 10)); do
    sleep 10
    if wine_running "$game"; then seen=1
    elif [ "$seen" = 1 ]; then result="game closed"; break; fi   # self-launched games may not be up yet
    # the tool's own process (BetterGI.exe / python.exe) or its launcher script
    if ! wine_running "$tool" && ! kill -0 "$tool_pid" 2>/dev/null; then result="tool closed"; break; fi
    if [ -n "$stuck_log" ] && grep -qE "$stuck_re" "$stuck_log" 2>/dev/null; then result="tool stuck"; break; fi
    if [ "$ready" = 0 ]; then
      if grep_since "$ready_log" "$ready_from" "$ready_re"; then ready=1; log "$name: tool is running its tasks"
      elif [ "$t" -ge "$READY_TIMEOUT" ]; then result="tool hung at startup"; break; fi
    fi
    # BetterGI pauses when the game loses focus, and KDE blocks Wine from taking focus back
    [ "$self" = 1 ] || game_is_active "$appid" || python3 "$RAISE" "steam_app_$appid" >/dev/null
  done
  log "$name: done ($result after ${t}s), killing game and tool"
  kill -- -"$tool_pid" 2>/dev/null
  sleep 2   # let the tool's wrapper clean up (maa.sh switches MAA's auto-run back off)
  kill_prefix "$name" "$appid"
  CUR_NAME= CUR_APPID= CUR_PID=
  sleep 5
  notify "$name: done ($result)"
  STEP_RESULT="$result after ${t}s"
  # 2 = worth another attempt: the game crashed right after launch, or the tool hung / hit a known error loop
  if [ "$result" = "tool stuck" ] || [ "$result" = "tool hung at startup" ] || { [ "$result" = "game closed" ] && [ "$t" -lt "$EARLY_EXIT" ]; }; then
    return 2
  fi
  [ "$result" != timeout ]
}

on_abort() {
  log "aborted, stopping current game and tool"
  [ -n "$CUR_PID" ] && kill -- -"$CUR_PID" 2>/dev/null
  [ -n "$CUR_APPID" ] && kill_prefix "$CUR_NAME" "$CUR_APPID"
  notify "chain aborted"; discord "farm-chain $START: aborted"; exit 130
}
trap on_abort INT TERM

want=("$@"); failed=0; summary=; START=$(date '+%m-%d %H:%M')
for s in "${STEPS[@]}"; do
  IFS='|' read -r name appid game cmd tool timeout <<<"$s"
  if [ ${#want[@]} -gt 0 ] && [[ ! " ${want[*]} " == *" $name "* ]]; then continue; fi
  for ((try = 1; ; try++)); do
    STEP_RESULT= STEP_NOTE=
    run_step "$name" "$appid" "$game" "$cmd" "$tool" "$timeout"; rc=$?
    summary+=$'\n'"$([ "$rc" = 0 ] && echo "✅" || echo "❌") $name (attempt $try): $STEP_RESULT${STEP_NOTE:+ ($STEP_NOTE)}"
    [ "$rc" = 2 ] && [ "$try" -lt "$STEP_TRIES" ] || break
    log "$name: retrying the step (attempt $((try + 1)) of $STEP_TRIES)"
    sleep 10
  done
  [ "$rc" = 0 ] || failed=$((failed + 1))
  # a tool updated since its last good run that now can't even start is rolled back (updates.sh)
  if [ "$rc" = 0 ]; then "$HERE/updates.sh" result "$name" ok 9>&-
  elif [[ "$STEP_RESULT" == "tool hung at startup"* || "$STEP_RESULT" == "tool closed"* ]]; then
    rb=$("$HERE/updates.sh" result "$name" fail 9>&- | sed -n 's/^note: //p')
    [ -n "$rb" ] && summary+=" ($rb)"
  fi
  sleep 10
done
log "== chain finished, $failed step(s) failed or timed out"
notify "chain finished ($failed failed)"
discord "farm-chain $START: $([ "$failed" = 0 ] && echo "all steps OK" || echo "$failed step(s) failed or timed out")$summary"
# start the launchers again (they were stopped for the steps); updates.sh skips while the lock is held
exec 9>&-
"$HERE/updates.sh" ensure >/dev/null
