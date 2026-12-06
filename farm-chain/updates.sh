#!/bin/bash
# Keep everything farm-chain uses up to date, unattended: the launchers (HoYoPlay, Hypergryph launcher)
# and the games they install, and the farming tools (BetterGI, OneDragon; MAA updates itself).
#
#   ./updates.sh status            installed vs latest version of each part
#   ./updates.sh ensure            (cron, every 10 min) keep the launchers running, start pending game
#                                  updates in them, update the tools (every 6 h); skipped while farm-chain runs
#   ./updates.sh prepare <step>    (farm-chain, before a step) bring that step's game and tool up to date,
#                                  then stop the launcher. Exit 1: the game is still not up to date
#   ./updates.sh result <step> ok|fail   (farm-chain, after a step) a tool updated since its last good
#                                  run that now fails to start is rolled back
#   ./updates.sh tool <bettergi|onedragon>      update one tool now
#   ./updates.sh rollback <bettergi|onedragon>  go back to the version before its last update
#   ./updates.sh start|stop [hoyoplay|hypergryph]
#
# The launchers have no command line for "update this game": updates.sh opens the launcher on the game
# and clicks its update button (real X11 clicks; from cron only after 2 min without keyboard/mouse
# input). Lines starting with "note:" on stdout go into farm-chain's Discord summary.
# Log: ~/.cache/farm-chain/updates.log
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(dirname "$HERE")"
[ -f "$HERE/config.sh" ] || { echo "copy config.example.sh to config.sh and edit it first" >&2; exit 1; }
. "$HERE/config.sh"
[ "${UPDATES:-1}" = 1 ] || exit 0
STEAM_ROOT="${STEAM_ROOT:-$HOME/.steam/steam}"
BGI_DIR="${BGI_DIR:-$HOME/Games/BetterGI}"
OD_DIR="${OD_DIR:-$HOME/Games/ZZZ_OD}"
ARK_MAA_DIR="${ARK_MAA_DIR:-$HOME/Games/Arknights/MAA}"
UPDATE_WAIT="${UPDATE_WAIT:-7200}"     # prepare: how long to wait for a game update to finish
TOOL_INTERVAL=$((6 * 3600))            # ensure: how often to look for tool updates
IDLE_MS=120000                         # ensure: only click when the user has been away this long
LOG_DIR="$HOME/.cache/farm-chain"; STATE="$LOG_DIR/updates"; mkdir -p "$STATE"
RAISE="$REPO/zzz-onedragon/raise_game.py"
CLICK="$HERE/window_click.py"
UV="$LOG_DIR/tools/uv"
# Arknights paths come from arknights-maa's config
eval "$( [ -f "$REPO/arknights-maa/config.sh" ] && . "$REPO/arknights-maa/config.sh"
         echo "HG_DIR=\"${LAUNCHER_DIR:-$HOME/Games/Arknights/HypergryphLauncher}\""
         echo "HG_PREFIX=\"${ARK_PREFIX:-$HOME/Games/Arknights/prefix-ge11}\"" )"
HYP_PREFIX="${HOYOPLAY_PREFIX:-$HOME/Games/HoYoPlay/prefix}"
HYP_EXE="$HYP_PREFIX/pfx/drive_c/Program Files/HoYoPlay/launcher.exe"
HYP_DATA="$HYP_PREFIX/pfx/drive_c/users/steamuser/AppData/Roaming/Cognosphere/HYP/1_0"
HG_LOG="$(ls -d "$HG_PREFIX"/pfx/drive_c/users/steamuser/AppData/LocalLow/Hypergryph/*/logs 2>/dev/null | head -1)/games.log"

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG_DIR/updates.log" >&2; }
note() { echo "note: $*"; log "$*"; }
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }   # $1 > $2
wine_running() { pgrep -f "^[A-Z]:.*\\\\${1//./[.]}( |$)" >/dev/null; }
chain_running() { ! flock -n "$LOG_DIR/chain.lock" true; }
user_away() { [ "$(python3 "$CLICK" idle 2>/dev/null || echo 0)" -ge "$IDLE_MS" ]; }

# ---------------------------------------------------------------- launchers
# Started with Proton directly (not through their Steam shortcuts) so they can get arguments.
declare -A L_PREFIX=([hoyoplay]="$HYP_PREFIX" [hypergryph]="$HG_PREFIX")
declare -A L_EXE=([hoyoplay]="$HYP_EXE" [hypergryph]="$HG_DIR/Launcher.exe")
declare -A L_TITLE=([hoyoplay]="HoYoPlay" [hypergryph]="鹰角启动器")
# main process (Wine argv[0]); the exe above is a stub that starts it and exits
declare -A L_MAIN=([hoyoplay]='^[A-Z]:.*\\HoYoPlay\\.*\\HYP[.]exe( |$)'
                   [hypergryph]='^[A-Z]:.*\\HypergryphLauncher\\.*\\Games[.]exe( |$)')
# processes sharing the launcher's prefix that are not the launcher (Arknights and MAA)
declare -A L_OTHER=([hypergryph]='\\(Arknights|MAA|PlatformProcess)[.]exe( |$)')
# Arknights' in-game web page needs software rendering (see arknights-maa); the game inherits this
declare -A L_ENV=([hypergryph]='QTWEBENGINE_CHROMIUM_FLAGS=--disable-gpu --disable-gpu-compositing --no-sandbox|QT_OPENGL=software')
LAUNCHERS="hoyoplay hypergryph"

running() { pgrep -f "${L_MAIN[$1]}" >/dev/null; }
proton_of() {  # the Proton a prefix was made with (its "version" file)
  local v d; v=$(cat "$1/version" 2>/dev/null)
  for d in "$STEAM_ROOT/compatibilitytools.d/$v-x86_64" "$STEAM_ROOT/compatibilitytools.d/$v" "$STEAM_ROOT/steamapps/common/$v"; do
    [ -x "$d/proton" ] && { echo "$d"; return; }
  done
  return 1
}
installed() { [ -f "${L_EXE[$1]}" ]; }
launch() {  # name [args]: run the launcher's exe (a second run only shows the running launcher's window)
  local name=$1 p e envs=(); shift
  p=$(proton_of "${L_PREFIX[$name]}") || { log "$name: no Proton found for ${L_PREFIX[$name]}"; return 1; }
  IFS='|' read -ra e <<<"${L_ENV[$name]}"; [ -n "${L_ENV[$name]}" ] && envs=("${e[@]}")
  (cd "$(dirname "${L_EXE[$name]}")" &&
    env "${envs[@]}" STEAM_COMPAT_DATA_PATH="${L_PREFIX[$name]}" STEAM_COMPAT_CLIENT_INSTALL_PATH="$STEAM_ROOT" \
      setsid "$p/proton" run "${L_EXE[$name]}" "$@" </dev/null >>"$LOG_DIR/launcher-$name.log" 2>&1 9>&- &)
}
window_up() { python3 "$RAISE" "name=${L_TITLE[$1]}" >/dev/null 2>&1; }   # also raises it
minimize() { python3 "$RAISE" "name=${L_TITLE[$1]}" minimize >/dev/null 2>&1; }
show() {  # bring the launcher's window up (it may be hidden in the tray); 0 when it is
  local t
  window_up "$1" && return 0
  launch "$1"
  for ((t = 0; t < 30; t += 3)); do sleep 3; window_up "$1" && return 0; done
  return 1
}

start() {  # name [args]
  local name=$1 t; shift
  installed "$name" || return 0
  running "$name" && return 0
  [ "$name" = hoyoplay ] && hyp_fix_drive
  log "$name: starting $*"
  launch "$name" "$@"
  for ((t = 0; t < 180; t += 5)); do
    sleep 5
    if running "$name" && window_up "$name"; then
      sleep 15   # let it draw its first screen, then get it out of the way
      minimize "$name"; log "$name: running"; return 0
    fi
  done
  running "$name" && { log "$name: running (no window seen)"; return 0; }
  log "$name: did not start"; return 1
}

stop() {
  local name=$1 p t
  running "$name" || return 0
  log "$name: stopping"
  if [ -z "${L_OTHER[$name]}" ] && p=$(proton_of "${L_PREFIX[$name]}"); then
    WINEPREFIX="${L_PREFIX[$name]}/pfx" "$p/files/bin/wineserver" -k   # nothing else lives in this prefix
  fi
  pkill -f "${L_MAIN[$name]}"
  for ((t = 0; t < 15; t++)); do running "$name" || return 0; sleep 1; done
  pkill -9 -f "${L_MAIN[$name]}"
}

# PIDs in a launcher's prefix, minus the games and tools sharing it
prefix_pids() {
  local p
  for p in $(pgrep -u "$(id -u)"); do
    { tr '\0' '\n' <"/proc/$p/environ"; } 2>/dev/null | grep -qxE "WINEPREFIX=${L_PREFIX[$1]}/pfx/?" || continue
    [ -n "${L_OTHER[$1]}" ] && { tr '\0' ' ' <"/proc/$p/cmdline"; } 2>/dev/null | grep -qE "${L_OTHER[$1]}" && continue
    echo "$p"
  done
}
# Writing = the launcher's processes wrote >= 5 MB in 15 s (downloading or patching); per process, so
# a process exiting in between doesn't count
writing() {
  running "$1" || return 1
  local p a=() b total=0
  local -a pids; mapfile -t pids < <(prefix_pids "$1")
  for p in "${pids[@]}"; do a+=("$(awk '/^write_bytes/ {print $2}' "/proc/$p/io" 2>/dev/null)"); done
  sleep 15
  for i in "${!pids[@]}"; do
    b=$(awk '/^write_bytes/ {print $2}' "/proc/${pids[$i]}/io" 2>/dev/null) || continue
    [ -n "${a[$i]}" ] && total=$((total + b - a[i]))
  done
  WRITTEN_MB=$((total / 1048576))
  [ "$WRITTEN_MB" -ge 5 ]
}

# ---------------------------------------------------------------- HoYoPlay games (Genshin, ZZZ)
declare -A HOYO_BIZ=([genshin]=hk4e_global [zzz]=nap_global)
declare -A HOYO_EXE=([genshin]=GenshinImpact.exe [zzz]=ZenlessZoneZero.exe)
declare -A HOYO_APPID=([genshin]="$GI_APPID" [zzz]="$ZZZ_APPID")
HOYO_GAMES="genshin zzz"

game_dir() {  # folder of the game's Steam shortcut exe
  python3 - "${HOYO_APPID[$1]}" "$STEAM_ROOT" <<'EOF'
import glob, re, struct, sys
for f in glob.glob(sys.argv[2] + '/userdata/*/config/shortcuts.vdf'):
    d = open(f, 'rb').read()
    for m in re.finditer(rb'\x02appid\x00(.{4}).*?\x01exe\x00"?([^"\x00]*)"?\x00', d, re.S | re.I):
        if struct.unpack('<I', m.group(1))[0] == int(sys.argv[1]):
            print(m.group(2).decode().rsplit('/', 1)[0]); sys.exit()
EOF
}
installed_version() { sed -n 's/^game_version=//p' "$(game_dir "$1")/config.ini" 2>/dev/null | tr -d '\r'; }
latest_version() {  # from HoYoPlay's own API (cached 10 min)
  local cache="$STATE/hoyo-branches.json" id
  if [ -z "$(find "$cache" -mmin -10 2>/dev/null)" ]; then
    id=$(grep -ao 'LauncherId:[A-Za-z0-9]*' "$HYP_DATA/logs/launcher.log" 2>/dev/null | tail -1 | cut -d: -f2)
    curl -fsS -m 20 "https://sg-hyp-api.hoyoverse.com/hyp/hyp-connect/api/getGameBranches?launcher_id=${id:-VYTpXlbWo8}" \
      -o "$cache.tmp" 2>/dev/null && mv "$cache.tmp" "$cache"
  fi
  python3 -c '
import json, sys
for b in json.load(open(sys.argv[1]))["data"]["game_branches"]:
    if b["game"]["biz"] == sys.argv[2]: print(b["main"]["tag"])' "$cache" "${HOYO_BIZ[$1]}" 2>/dev/null | head -1
}
hoyo_outdated() {  # step; 0 = a newer version is out (unknown counts as up to date)
  local cur new; cur=$(installed_version "$1"); new=$(latest_version "$1")
  [ -n "$cur" ] && [ -n "$new" ] && newer "$new" "$cur"
}

# Under Wine, free space asked for a drive root (Z:\ = /) comes back as the size of /dev/shm, so
# HoYoPlay refuses updates ("磁盘空间不足"). Give the games' folder its own drive letter (G:) and point
# HoYoPlay's install paths there. HoYoPlay must be stopped.
hyp_fix_drive() {
  local dir parent g="$HYP_PREFIX/pfx/dosdevices/g:" s
  dir=$(game_dir zzz); [ -n "$dir" ] || dir=$(game_dir genshin)
  [ -n "$dir" ] || return 0
  parent=$(dirname "$dir"); [ -d "$parent" ] || return 0
  if [ ! -e "$g" ]; then ln -s "$parent" "$g" && log "hoyoplay: drive G: -> $parent"
  elif [ "$(readlink -f "$g")" != "$(readlink -f "$parent")" ]; then log "hoyoplay: G: is taken, not moving games"; return; fi
  s=$(python3 "$HERE/hyp_gamedata.py" "$HYP_DATA/data/gamedata.dat" move "Z:$(echo "$parent/" | tr / '\\')" 'G:\' 2>&1) &&
    [ "$s" != "nothing to change" ] && log "hoyoplay: $s"
}

# Open HoYoPlay on the game and press its main button (更新游戏 when an update is out). Restarting it
# first also applies a downloaded HoYoPlay update, whose "restart to update" dialog would block it.
# Started less than 45 min ago: let it finish. Near the end (verifying, merging) HoYoPlay writes too
# little for writing() to see, and a restart then would interrupt it.
hoyo_recent() { [ -n "$(find "$STATE/$1.started" -mmin -45 2>/dev/null)" ] && running hoyoplay; }
hoyo_start_update() {  # step
  local step=$1
  wine_running "${HOYO_EXE[$step]}" && return 1
  touch "$STATE/$step.started"
  log "$step: $(installed_version "$step") -> $(latest_version "$step"), starting the update in HoYoPlay"
  stop hoyoplay
  start hoyoplay "--game=${HOYO_BIZ[$step]}" || return 1
  show hoyoplay || { log "hoyoplay: window not found"; return 1; }
  sleep 10
  python3 "$CLICK" "name=HoYoPlay" 1060 632 1280 720 >/dev/null
  sleep 45
  if writing hoyoplay; then log "$step: update downloading"; minimize hoyoplay; return 0; fi
  local shot; shot="$LOG_DIR/diag/$(date +%Y%m%d-%H%M%S)-hoyoplay-update.png"; mkdir -p "$LOG_DIR/diag"
  xwd -root -silent 2>/dev/null | ffmpeg -loglevel error -y -f xwd_pipe -i - "$shot" 2>/dev/null
  log "$step: the update did not start (screenshot: $shot)"; minimize hoyoplay; return 1
}

# ---------------------------------------------------------------- Hypergryph launcher (Arknights)
# Its log has the state of the main button: update_game = an update is out; downloading,
# checking_download_zip, installing, checking_game_complete = busy; start_game = up to date.
# The state is logged only when it changes, and the launcher rotates games.log to games.1.log at
# ~20 MB, so a launcher left running for a day can have no state line in games.log: look in both.
hg_state() {
  local f s
  for f in "$HG_LOG" "${HG_LOG%.log}.1.log"; do
    s=$(grep -aoE 'strState:[a-z_]+' "$f" 2>/dev/null | tail -1 | cut -d: -f2)
    [ -n "$s" ] && { echo "$s"; return; }
  done
}
hg_busy() { case "$(hg_state)" in downloading|checking_*|installing) return 0 ;; esac; writing hypergryph; }
hg_start_update() {
  wine_running Arknights.exe && return 1
  log "arknights: update out, starting it in the Hypergryph launcher"
  show hypergryph || { log "hypergryph: window not found"; return 1; }
  local from; from=$(stat -c %s "$HG_LOG")
  python3 "$CLICK" "name=鹰角启动器" 1100 653 1312 754 >/dev/null   # 更新游戏
  local t; for ((t = 0; t < 20; t++)); do   # then 确认 in its "space needed" dialog
    sleep 1
    tail -c +$((from + 1)) "$HG_LOG" | grep -aq 'bShow:true.*update_game_msg_box' || continue
    sleep 1; python3 "$CLICK" "name=鹰角启动器" 765 464 1312 754 >/dev/null; break
  done
  sleep 10; minimize hypergryph
  case "$(hg_state)" in downloading|checking_*|installing) log "arknights: update downloading"; return 0 ;; esac
  log "arknights: the update did not start (launcher state: $(hg_state))"; return 1
}

# ---------------------------------------------------------------- tools
# Each update leaves "<old>|<new>|<time>" in $STATE/<tool>.pending until a farm run with it succeeds;
# `result <step> fail` rolls a pending update back.
bgi_version() {
  python3 -c '
import re, sys
m = re.search(rb"P\x00r\x00o\x00d\x00u\x00c\x00t\x00V\x00e\x00r\x00s\x00i\x00o\x00n\x00\x00\x00((?:[0-9.]\x00)+)", open(sys.argv[1], "rb").read())
print(m.group(1).decode("utf-16le") if m else "")' "$BGI_DIR/BetterGI.exe" 2>/dev/null
}
update_bettergi() {
  [ -f "$BGI_DIR/BetterGI.exe" ] || return 0
  wine_running BetterGI.exe && return 0
  local cur rel tag url tmp new
  cur=$(bgi_version)
  rel=$(curl -fsS -m 30 https://api.github.com/repos/babalae/better-genshin-impact/releases/latest) || return 0
  read -r tag url < <(python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d["tag_name"].lstrip("v"), next(a["browser_download_url"] for a in d["assets"] if a["name"].endswith(".7z")))' <<<"$rel")
  [ -n "$url" ] && newer "$tag" "$cur" || return 0
  log "bettergi: $cur -> $tag"
  tmp=$(mktemp -d "$STATE/bgi.XXXX")
  if ! curl -fsSL -m 1800 -o "$tmp/bgi.7z" "$url" || ! 7z x -y -o"$tmp/x" "$tmp/bgi.7z" >/dev/null; then
    rm -rf "$tmp"; note "BetterGI $tag: download failed, staying on $cur"; return 1
  fi
  new=$(dirname "$(find "$tmp/x" -name BetterGI.exe | head -1)")
  # keep the old version for rollback; User/ (settings, scripts) and logs stay in place
  rsync -a --delete --exclude log/ --exclude Cache/ "$BGI_DIR/" "$BGI_DIR.prev/"
  rsync -a --exclude User/ "$new/" "$BGI_DIR/"
  rm -rf "$tmp"
  if [ "$(bgi_version)" = "$tag" ]; then
    echo "$cur|$tag|$(date +%s)" >"$STATE/bettergi.pending"; note "BetterGI updated $cur -> $tag"
  else
    rsync -a --delete --exclude log/ --exclude Cache/ "$BGI_DIR.prev/" "$BGI_DIR/"; note "BetterGI $tag: install failed, staying on $cur"
  fi
}

get_uv() {
  [ -x "$UV" ] && return 0
  mkdir -p "$(dirname "$UV")"
  local tag; tag=$(curl -fsS -m 20 https://api.github.com/repos/astral-sh/uv/releases/latest |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])') || return 1
  curl -fsSL -m 300 "https://github.com/astral-sh/uv/releases/download/$tag/uv-x86_64-unknown-linux-gnu.tar.gz" |
    tar -xz -C "$(dirname "$UV")" --strip-components=1
}
od_upstream() {  # the branch it pulls from: the configured upstream, else origin/<current branch>
  git -C "$OD_DIR" rev-parse -q --verify '@{u}' >/dev/null 2>&1 && { echo '@{u}'; return; }
  echo "origin/$(git -C "$OD_DIR" rev-parse --abbrev-ref HEAD)"
}
od_check() { "$REPO/zzz-onedragon/zzz-od.sh" check 2>&1 | tail -3 | grep -q '^PASS'; }
# OneDragon is a git checkout whose .venv holds Windows packages. Pull it; if its locked dependencies
# changed, install them for Windows with a Linux uv into a new site-packages and swap it in. Keep the
# update only if `zzz-od.sh check` (loads OneDragon under Wine, no game needed) passes.
update_onedragon() {
  [ -d "$OD_DIR/.git" ] || return 0
  wine_running python.exe && return 0; wine_running ZenlessZoneZero.exe && return 0
  local git="git -C $OD_DIR" old new site="$OD_DIR/.venv/Lib/site-packages" req
  $git fetch -q 2>/dev/null || return 0
  local up; up=$(od_upstream)
  old=$($git rev-parse HEAD); new=$($git rev-parse "$up" 2>/dev/null) || return 0
  [ "$old" != "$new" ] && $git merge-base --is-ancestor HEAD "$up" || return 0
  [ "$(cat "$STATE/onedragon.bad" 2>/dev/null)" = "$new" ] && return 0   # this version already failed the check
  log "onedragon: ${old:0:8} -> ${new:0:8} ($($git rev-list --count "HEAD..$up") commits)"
  $git merge -q --ff-only "$up" || { note "OneDragon: git update failed, staying on ${old:0:8}"; return 1; }
  local deps=0
  if ! $git diff --quiet "$old" "$new" -- pyproject.toml uv.lock; then
    deps=1; req="$STATE/od-requirements.txt"
    rm -rf "$site.new"
    if ! get_uv ||
       ! (cd "$OD_DIR" && "$UV" export --frozen --no-dev --no-hashes --no-emit-project -q -o "$req") ||
       ! "$UV" pip install -q --cache-dir "$LOG_DIR/uv-cache" --target "$site.new" \
           --python-platform x86_64-pc-windows-msvc --python-version 3.11 -r "$req"; then
      rm -rf "$site.new"; $git reset -q --hard "$old"
      note "OneDragon ${new:0:8}: installing its packages failed, staying on ${old:0:8}"; return 1
    fi
    rm -rf "$site.prev"; mv "$site" "$site.prev"; mv "$site.new" "$site"
  fi
  if od_check; then
    echo "$old|$new|$(date +%s)|$deps" >"$STATE/onedragon.pending"
    note "OneDragon updated ${old:0:8} -> ${new:0:8}$([ $deps = 1 ] && echo ' (with new packages)')"
  else
    $git reset -q --hard "$old"
    [ $deps = 1 ] && { rm -rf "$site"; mv "$site.prev" "$site"; }
    echo "$new" >"$STATE/onedragon.bad"
    note "OneDragon ${new:0:8} does not load under Wine (zzz-od.sh check), staying on ${old:0:8}"
    return 1
  fi
}

rollback() {
  local tool=$1 p old new
  p=$(cat "$STATE/$tool.pending" 2>/dev/null) || { echo "no $tool update to roll back"; return 1; }
  IFS='|' read -r old new _ deps <<<"$p"
  case $tool in
    bettergi) rsync -a --delete --exclude log/ --exclude Cache/ --exclude User/ "$BGI_DIR.prev/" "$BGI_DIR/" ;;
    onedragon)
      git -C "$OD_DIR" reset -q --hard "$old"
      local site="$OD_DIR/.venv/Lib/site-packages"
      [ "$deps" = 1 ] && [ -d "$site.prev" ] && { rm -rf "$site"; mv "$site.prev" "$site"; }
      echo "$new" >"$STATE/onedragon.bad" ;;
  esac
  rm -f "$STATE/$tool.pending"
  note "$tool: rolled back to ${old:0:8} (${new:0:8} failed its first farm run)"
}

update_tools() {  # [step]
  case "$1" in
    genshin) update_bettergi ;;
    zzz) update_onedragon ;;
    arknights) ;;   # MAA updates itself (its auto-download/install settings)
    *) update_bettergi; update_onedragon ;;
  esac
}

# ---------------------------------------------------------------- commands
case "$1" in
  status)
    for s in $HOYO_GAMES; do echo "$s: installed $(installed_version $s), latest $(latest_version $s)"; done
    echo "arknights: launcher says $(hg_state)"
    echo "bettergi: $(bgi_version)"
    echo "onedragon: $(git -C "$OD_DIR" log -1 --format='%h %cs' 2>/dev/null), $(git -C "$OD_DIR" rev-list --count "HEAD..$(od_upstream)" 2>/dev/null) commits behind"
    echo "maa: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["Update"]["Name"])' "$ARK_MAA_DIR/config/gui.new.json" 2>/dev/null) (updates itself)"
    for n in $LAUNCHERS; do
      installed "$n" || continue
      if ! running "$n"; then echo "$n: not running"
      elif writing "$n"; then echo "$n: running, downloading/installing ($WRITTEN_MB MB in 15s)"
      else echo "$n: running, idle"; fi
    done
    ;;
  ensure)
    chain_running && exit 0
    for n in $LAUNCHERS; do start "$n"; done
    # start pending game updates (moves the mouse: only when nobody is using the computer)
    if user_away; then
      for s in $HOYO_GAMES; do
        hoyo_outdated "$s" && ! hoyo_recent "$s" && ! writing hoyoplay && { hoyo_start_update "$s"; break; }
      done
      [ "$(hg_state)" = update_game ] && hg_start_update
    fi
    if [ -z "$(find "$STATE/tools.stamp" -mmin -$((TOOL_INTERVAL / 60)) 2>/dev/null)" ]; then
      touch "$STATE/tools.stamp"; update_tools >/dev/null
    fi
    ;;
  prepare)
    step=$2; t=0; tried=0
    case $step in
      genshin|zzz)
        if installed hoyoplay; then
          while hoyo_outdated "$step"; do
            if hoyo_recent "$step" || writing hoyoplay; then :
            elif [ $tried -lt 2 ]; then tried=$((tried + 1)); hoyo_start_update "$step"
            else break; fi
            [ $t -ge "$UPDATE_WAIT" ] && break
            sleep 60; t=$((t + 75))
          done
          if hoyo_outdated "$step"; then
            note "$step: game not updated to $(latest_version "$step") (installed: $(installed_version "$step"))"; exit 1
          fi
          [ $t -gt 0 ] && note "$step: game updated to $(installed_version "$step") (waited $((t / 60)) min)"
          # the HoYo games run in their own prefixes, where HoYoPlay can't see them running: stop it
          # so it can't start patching files mid-run
          stop hoyoplay
        fi ;;
      arknights)
        if installed hypergryph && [ -f "$HG_LOG" ]; then
          while :; do
            st=$(hg_state)
            if [ "$st" = update_game ] && [ $tried -lt 2 ]; then tried=$((tried + 1)); hg_start_update
            elif hg_busy; then :
            else break; fi
            [ $t -ge "$UPDATE_WAIT" ] && break
            sleep 60; t=$((t + 75))
          done
          st=$(hg_state)
          if [ -z "$st" ]; then log "arknights: launcher state unknown (no state line in its logs), assuming up to date"
          elif [ "$st" != start_game ] && [ "$st" != in_game ]; then
            note "arknights: game not updated (launcher says $(hg_state))"; exit 1
          fi
          [ $t -gt 0 ] && note "arknights: game updated (waited $((t / 60)) min)"
          stop hypergryph
        fi ;;
    esac
    update_tools "$step"
    exit 0
    ;;
  result)
    case $2 in genshin) tool=bettergi ;; zzz) tool=onedragon ;; *) exit 0 ;; esac
    [ -f "$STATE/$tool.pending" ] || exit 0
    if [ "$3" = ok ]; then rm -f "$STATE/$tool.pending"; else rollback "$tool"; fi
    ;;
  tool) case $2 in bettergi) update_bettergi ;; onedragon) update_onedragon ;; *) update_tools ;; esac ;;
  rollback) rollback "$2" ;;
  start) for n in ${2:-$LAUNCHERS}; do start "$n"; done ;;
  stop) for n in ${2:-$LAUNCHERS}; do stop "$n"; done ;;
  *) sed -n '2,19p' "$0"; exit 2 ;;
esac
