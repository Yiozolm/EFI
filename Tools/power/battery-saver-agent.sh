#!/bin/sh
# Event-driven, zero-polling battery & Low Power Mode saver for Redmi Book Pro 15 2023.
# Adapted from UniXNU-xiaomipad8pro's piano-battery-saver.sh, piano-policy-agent.sh, and piano-lw-quiet.sh.
#
# Stock macOS tools only (notifyutil, pmset, taskpolicy, launchctl, ifconfig, pgrep, ps, logger)
# plus the optional local panel-rate binary compiled from Tools/power/panel-rate.c.
#
# Behavior:
#   - Listens on powerd's Darwin notifications (0 polling while logged in):
#       com.apple.system.powersources.source
#       com.apple.system.lowpowermode
#   - Enters Save mode when on Battery Power OR Low Power Mode is enabled (debounced 30 s,
#     never before 90 s of uptime). Restores Normal mode immediately on AC with LPM off.
#   - Every start/restart restores any prior run's actions first, so a crash or reboot never
#     leaves the system throttled or stuck at 60 Hz.
#   - Kill switch: `sudo touch /private/var/db/redmibook-power/off` (restores all & disarms).
#   - Per-feature toggles in `/private/var/db/redmibook-power/conf`:
#       rate=1          # drop built-in panel to battery_hz (default 60) in Save mode
#       battery_hz=60   # target refresh rate in Save mode
#       defer=1         # taskpolicy -b on heavy background daemons listed in defer.list
#       awdl=0          # opt-in (1): bring awdl0 down in Save mode (if AWDL causes >250 wakeups/s)
#       lw_audiomxd=1   # stop spinning audiomxd ONLY while nobody is logged in; SIGCONT on login
#
# Usage (root):
#   redmibook-battery-saver                   # run event loop (invoked by LaunchDaemon)
#   redmibook-battery-saver --status [N]      # show state, applied actions, and last N log lines
#   redmibook-battery-saver --apply           # force Save mode immediately (A/B testing)
#   redmibook-battery-saver --restore         # undo all actions immediately
#   redmibook-battery-saver --event           # evaluate current power state once
set -u

SRC_NOTE="com.apple.system.powersources.source"
LPM_NOTE="com.apple.system.lowpowermode"
STATE_DIR="/private/var/db/redmibook-power"
CONF="$STATE_DIR/conf"
DEFER_LIST="$STATE_DIR/defer.list"
PANEL_RATE="/usr/local/libexec/redmibook-panel-rate"

DEBOUNCE="${REDMIBOOK_SAVER_DEBOUNCE:-30}"
MIN_UP="${REDMIBOOK_SAVER_MIN_UP:-90}"

notify_pid=""
notify_dir=""
lw_pid=""

say() {
  logger -t redmibook-battery-saver "$*" 2>/dev/null || true
  [ -d "$STATE_DIR" ] && printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$STATE_DIR/log" 2>/dev/null
  # Trim log periodically
  if [ -f "$STATE_DIR/log" ]; then
    n=$(wc -l < "$STATE_DIR/log" 2>/dev/null | tr -dc 0-9)
    if [ "${n:-0}" -gt 2000 ]; then
      tail -n 1000 "$STATE_DIR/log" > "$STATE_DIR/log.new" 2>/dev/null && mv -f "$STATE_DIR/log.new" "$STATE_DIR/log"
    fi
  fi
  return 0
}

conf_get() {
  # conf_get KEY DEFAULT
  if [ -f "$CONF" ]; then
    v=$(awk -F= -v k="$1" '$1 ~ "^[[:space:]]*" k "[[:space:]]*$" { gsub(/[[:space:]]/, "", $2); val=$2 } END { print val }' "$CONF" 2>/dev/null)
    if [ -n "$v" ]; then
      printf '%s\n' "$v"
      return 0
    fi
  fi
  printf '%s\n' "$2"
}

console_uid() {
  u=$(stat -f %u /dev/console 2>/dev/null || echo 0)
  case "$u" in ''|*[!0-9]*) u=0 ;; esac
  echo "$u"
}

uptime_s() {
  boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*{ sec = \([0-9][0-9]*\),.*/\1/p')
  now=$(date +%s)
  if [ -n "$boot" ] && [ "$now" -ge "$boot" ] 2>/dev/null; then
    echo $((now - boot))
  else
    echo 999999
  fi
}

power_source() {
  first=$(LC_ALL=C pmset -g batt 2>/dev/null | head -n 1)
  case "$first" in
    *"'Battery Power'"*) echo battery ;;
    *"'AC Power'"*)      echo ac ;;
    *)                   echo unknown ;;
  esac
}

lpm_state() {
  v=$(notifyutil -g "$LPM_NOTE" 2>/dev/null | awk '{print $2}')
  case "$v" in
    0|1) echo "$v" ;;
    *)   echo 0 ;;
  esac
}

cur_state() { cat "$STATE_DIR/state" 2>/dev/null || echo normal; }
set_state() { printf '%s\n' "$1" > "$STATE_DIR/state.new" && mv -f "$STATE_DIR/state.new" "$STATE_DIR/state"; }

# ---- 1. Refresh rate (120 Hz <-> 60 Hz) via CoreGraphics in console Aqua session ----
rate_apply() {
  [ "$(conf_get rate 1)" = 1 ] || return 0
  [ -x "$PANEL_RATE" ] || return 0
  uid=$(console_uid)
  [ "$uid" -ge 501 ] || return 0

  target_hz=$(conf_get battery_hz 60)
  if [ ! -f "$STATE_DIR/saved.hz" ]; then
    orig_hz=$(launchctl asuser "$uid" "$PANEL_RATE" current 2>/dev/null || true)
    case "$orig_hz" in
      ''|*[!0-9]*) return 0 ;;
    esac
    # Only switch if current rate is higher than target_hz
    if [ "$orig_hz" -le "$target_hz" ]; then
      return 0
    fi
    printf '%s\n' "$orig_hz" > "$STATE_DIR/saved.hz"
  fi
  out=$(launchctl asuser "$uid" "$PANEL_RATE" set "$target_hz" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    say "rate: $out"
  else
    rm -f "$STATE_DIR/saved.hz"
    say "rate: skipped ($out)"
  fi
}

rate_restore() {
  [ -f "$STATE_DIR/saved.hz" ] || return 0
  orig_hz=$(cat "$STATE_DIR/saved.hz" 2>/dev/null || true)
  rm -f "$STATE_DIR/saved.hz"
  [ -x "$PANEL_RATE" ] || return 0
  uid=$(console_uid)
  [ "$uid" -ge 501 ] || return 0
  case "$orig_hz" in ''|*[!0-9]*) return 0 ;; esac
  out=$(launchctl asuser "$uid" "$PANEL_RATE" set "$orig_hz" 2>&1) || true
  say "rate: restored ($out)"
}

# ---- 2. Background daemon throttling (taskpolicy -b / -B, zero XPC hangs) ----
ensure_default_defer_list() {
  [ -f "$DEFER_LIST" ] && return 0
  cat > "$DEFER_LIST" <<'EOF'
# Processes placed in the Darwin background band (taskpolicy -b) while on battery
# or in Low Power Mode, and restored (taskpolicy -B) immediately on AC power.
# Never kill or SIGSTOP XPC servers; taskpolicy keeps clients responsive while capping CPU/IO.
photoanalysisd
mediaanalysisd
mds_stores
mdworker_shared
backupd
suggestd
bird
cloudd
triald
duetexpertd
knowledge-agent
WallpaperVideoExtension
EOF
  chmod 644 "$DEFER_LIST"
}

defer_apply() {
  [ "$(conf_get defer 1)" = 1 ] || return 0
  ensure_default_defer_list
  while read -r name _; do
    case "$name" in ''|'#'*) continue ;; esac
    for pid in $(pgrep -x "$name" 2>/dev/null); do
      grep -q "^$pid " "$STATE_DIR/deferred.pids" 2>/dev/null && continue
      if taskpolicy -b -p "$pid" >/dev/null 2>&1; then
        printf '%s %s\n' "$pid" "$name" >> "$STATE_DIR/deferred.pids"
        say "defer: $name (pid $pid) -> background band (taskpolicy -b)"
      fi
    done
  done < "$DEFER_LIST"
}

defer_restore() {
  [ -f "$STATE_DIR/deferred.pids" ] || return 0
  while read -r pid name; do
    if [ -n "$pid" ] && pgrep -x "$name" 2>/dev/null | grep -qx "$pid"; then
      if taskpolicy -B -p "$pid" >/dev/null 2>&1; then
        say "defer: $name (pid $pid) -> normal (taskpolicy -B)"
      fi
    fi
  done < "$STATE_DIR/deferred.pids"
  rm -f "$STATE_DIR/deferred.pids"
}

# ---- 3. Optional AWDL down on battery (opt-in awdl=1 in conf) ----
awdl_apply() {
  [ "$(conf_get awdl 0)" = 1 ] || return 0
  [ -f "$STATE_DIR/awdl.down" ] && return 0
  if ifconfig awdl0 2>/dev/null | head -n 1 | grep -q '<UP,'; then
    if ifconfig awdl0 down >/dev/null 2>&1; then
      printf '1\n' > "$STATE_DIR/awdl.down"
      say "awdl: awdl0 down in Save mode"
    fi
  fi
}

awdl_restore() {
  [ -f "$STATE_DIR/awdl.down" ] || return 0
  rm -f "$STATE_DIR/awdl.down"
  ifconfig awdl0 up >/dev/null 2>&1 && say "awdl: awdl0 restored up" || true
}

# ---- 4. Login-window audiomxd spin guard (only active while console uid == 0) ----
audiomxd_resume() {
  if [ -f "$STATE_DIR/audiomxd.stopped" ]; then
    apid=$(cat "$STATE_DIR/audiomxd.stopped" 2>/dev/null || true)
    rm -f "$STATE_DIR/audiomxd.stopped"
    if [ -n "$apid" ] && pgrep -x audiomxd 2>/dev/null | grep -qx "$apid"; then
      kill -CONT "$apid" 2>/dev/null && say "lw-audiomxd: resumed audiomxd (pid $apid)" || true
    fi
  fi
}

start_lw_guard_if_needed() {
  [ "$(conf_get lw_audiomxd 1)" = 1 ] || return 0
  [ "$(console_uid)" -lt 501 ] || return 0
  # Runs only until the first desktop login; exits immediately once a user logs in (zero desktop polling).
  (
    hits=0
    stopped=""
    while [ "$(console_uid)" -lt 501 ]; do
      if [ -z "$stopped" ]; then
        line=$(ps -axo pid=,pcpu=,comm= 2>/dev/null | awk '$3 ~ /\/audiomxd$|^audiomxd$/ { print $1, int($2 + 0.5); exit }')
        if [ -n "$line" ]; then
          apid=${line% *}
          cpu=${line#* }
          if [ "${cpu:-0}" -ge 40 ]; then
            hits=$((hits + 1))
            if [ "$hits" -ge 3 ]; then
              if kill -STOP "$apid" 2>/dev/null; then
                stopped="$apid"
                printf '%s\n' "$apid" > "$STATE_DIR/audiomxd.stopped"
                say "lw-audiomxd: stopped spinning audiomxd (pid $apid, ${cpu}% CPU at login window)"
              fi
            fi
          else
            hits=0
          fi
        fi
      fi
      sleep 2
    done
    audiomxd_resume
  ) </dev/null >/dev/null 2>&1 &
  lw_pid=$!
}

# ---- State transitions ----
applied_any() {
  [ -f "$STATE_DIR/saved.hz" ] || [ -f "$STATE_DIR/deferred.pids" ] || [ -f "$STATE_DIR/awdl.down" ]
}

apply_save() {
  rate_apply
  defer_apply
  awdl_apply
  set_state save
}

restore_all() {
  rate_restore
  defer_restore
  awdl_restore
  audiomxd_resume
  set_state normal
}

want_save() {
  [ -e "$STATE_DIR/off" ] && { echo off; return 0; }
  src=$(power_source)
  lpm=$(lpm_state)
  if [ "$src" = battery ] || [ "$lpm" = 1 ]; then
    echo save
  elif [ "$src" = ac ]; then
    echo normal
  else
    echo unknown
  fi
}

evaluate() {
  # $1 = wait | nowait
  w=$(want_save)
  case "$w" in
    off)
      if applied_any || [ "$(cur_state)" != normal ]; then
        restore_all
        say "kill switch ($STATE_DIR/off): all actions restored and saver disarmed"
      fi
      ;;
    normal)
      if applied_any || [ "$(cur_state)" != normal ]; then
        restore_all
        say "normal mode (AC, LPM=0): restored all actions"
      fi
      ;;
    save)
      if [ "$(cur_state)" = save ]; then
        # Re-apply defer & rate in case a user just logged in or a new background daemon spawned
        rate_apply
        defer_apply
        awdl_apply
        return 0
      fi
      if [ "$1" = wait ]; then
        up=$(uptime_s)
        hold="$DEBOUNCE"
        if [ "$up" -lt "$MIN_UP" ] && [ $((MIN_UP - up)) -gt "$hold" ]; then
          hold=$((MIN_UP - up))
        fi
        sleep "$hold"
        [ "$(want_save)" = save ] || return 0
      fi
      apply_save
      say "save mode active (source=$(power_source) lpm=$(lpm_state))"
      ;;
    *) : ;;
  esac
}

cleanup() {
  [ -n "$notify_pid" ] && kill "$notify_pid" 2>/dev/null || true
  [ -n "$lw_pid" ] && kill "$lw_pid" 2>/dev/null || true
  if [ -n "$notify_dir" ]; then
    rm -f "$notify_dir/events"
    rmdir "$notify_dir" 2>/dev/null || true
  fi
  audiomxd_resume
  return 0
}

mkdir -p "$STATE_DIR" 2>/dev/null || { echo "redmibook-battery-saver: cannot create $STATE_DIR" >&2; exit 1; }
chmod 700 "$STATE_DIR" 2>/dev/null || true

case "${1:-}" in
  '') ;;
  --status)
    echo "state=$(cur_state) source=$(power_source) lpm=$(lpm_state) kill_switch=$([ -e "$STATE_DIR/off" ] && echo on || echo off)"
    echo "conf: rate=$(conf_get rate 1) battery_hz=$(conf_get battery_hz 60) defer=$(conf_get defer 1) awdl=$(conf_get awdl 0) lw_audiomxd=$(conf_get lw_audiomxd 1)"
    [ -f "$STATE_DIR/saved.hz" ] && echo "saved_hz=$(cat "$STATE_DIR/saved.hz")"
    [ -f "$STATE_DIR/awdl.down" ] && echo "awdl_down=1"
    if [ -f "$STATE_DIR/deferred.pids" ]; then
      echo "== deferred.pids"
      cat "$STATE_DIR/deferred.pids"
    fi
    echo "== log"
    tail -n "${2:-25}" "$STATE_DIR/log" 2>/dev/null || true
    exit 0
    ;;
  --restore)
    restore_all
    say "manual restore: all actions undone"
    exit 0
    ;;
  --apply)
    [ -e "$STATE_DIR/off" ] && { echo "kill switch on ($STATE_DIR/off)" >&2; exit 1; }
    apply_save
    say "manual apply: Save mode forced (--restore undoes it)"
    exit 0
    ;;
  --event)
    evaluate nowait
    exit 0
    ;;
  *)
    echo "usage: redmibook-battery-saver [--status [N] | --apply | --restore | --event]" >&2
    exit 2
    ;;
esac

trap cleanup EXIT
trap 'exit 0' HUP INT TERM

if applied_any || [ "$(cur_state)" != normal ]; then
  restore_all
  say "start: restored stale state from previous run"
fi

ensure_default_defer_list
start_lw_guard_if_needed
say "started (pid $$): watching $SRC_NOTE and $LPM_NOTE"

notify_dir=$(mktemp -d "${TMPDIR:-/tmp}/redmibook-saver.XXXXXXXX") || exit 1
mkfifo "$notify_dir/events" || exit 1
notifyutil -w "$SRC_NOTE" -w "$LPM_NOTE" </dev/null > "$notify_dir/events" &
notify_pid=$!
exec 3< "$notify_dir/events"
rm -f "$notify_dir/events" && rmdir "$notify_dir" && notify_dir=""

evaluate wait
while read -r _key _rest <&3; do
  evaluate wait
done
say "notifyutil exited; stopping (launchd will restart)"
