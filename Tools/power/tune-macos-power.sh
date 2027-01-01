#!/bin/bash
# Receipt-backed macOS Tahoe power optimization installer & rollback tool for
# Redmi Book Pro 15 2023 (Ryzen 7 7840HS + Radeon 780M nullarc).
#
# Inspired by UniXNU-xiaomipad8pro's power & quiet-policy architecture:
#   - Battery-only pmset profile tuning (native Low Power Mode, no Power Nap / TCP KeepAlive / Proximity Wake)
#   - Static 3200x2000 wallpaper (stops 4K Aerial software video decode without VCN)
#   - Safe launchd telemetry/OTA quiet list + optional non-Apple respawn-loop quiet list
#   - Quiet Siri / Apple Intelligence background daemons
#   - Event-driven, zero-polling battery-saver LaunchDaemon (60 Hz on battery + taskpolicy -b)
#   - Full receipt backup so `--rollback` restores every modified setting cleanly.
#
# Usage:
#   sudo bash Tools/power/tune-macos-power.sh --dry-run
#   sudo bash Tools/power/tune-macos-power.sh --apply [--quiet-respawn] [--skip-wallpaper] [--skip-siri] [--skip-agent]
#   sudo bash Tools/power/tune-macos-power.sh --status
#   sudo bash Tools/power/tune-macos-power.sh --rollback
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="/private/var/db/redmibook-power"
RECEIPT_DIR="$STATE_DIR/receipt"
LIBEXEC="/usr/local/libexec"
DAEMON_LABEL="com.redmibook.battery-saver"
DAEMON_PLIST="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
SWU_PLIST="/Library/Preferences/com.apple.SoftwareUpdate.plist"

MODE=""
QUIET_RESPAWN=0
SKIP_WALLPAPER=0
SKIP_SIRI=0
SKIP_AGENT=0

for arg in "$@"; do
  case "$arg" in
    --apply|--dry-run|--status|--rollback) MODE="$arg" ;;
    --quiet-respawn)  QUIET_RESPAWN=1 ;;
    --skip-wallpaper) SKIP_WALLPAPER=1 ;;
    --skip-siri)      SKIP_SIRI=1 ;;
    --skip-agent)     SKIP_AGENT=1 ;;
    -h|--help)
      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "tune-macos-power: unknown option: $arg" >&2
      exit 2
      ;;
  esac
done
[[ -n "$MODE" ]] || MODE="--status"

say() {
  printf 'tune-macos-power: %s\n' "$*"
  logger -t redmibook-power "$*" 2>/dev/null || true
}

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "tune-macos-power: run with sudo" >&2
    exit 1
  fi
}

iter_uids() {
  local f uid home
  for f in /private/var/db/dslocal/nodes/Default/users/*.plist; do
    [[ -f "$f" ]] || continue
    uid=$(plutil -extract uid.0 raw -o - "$f" 2>/dev/null) || continue
    [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 501 ]] || continue
    home=$(plutil -extract home.0 raw -o - "$f" 2>/dev/null) || continue
    [[ -d "$home/Library" ]] || continue
    printf '%s\t%s\n' "$uid" "$home"
  done
}

# ---- 1. Battery pmset tuning ----
PMSET_KEYS="lowpowermode powernap tcpkeepalive proximitywake ttyskeepawake womp lessbright halfdim displaysleep sleep standby autopoweroff hibernatemode"

apply_pmset() {
  local dry="$1"
  local -a pairs=(
    "lowpowermode 1"
    "powernap 0"
    "tcpkeepalive 0"
    "proximitywake 0"
    "ttyskeepawake 0"
    "womp 0"
    "lessbright 1"
    "halfdim 1"
    "displaysleep 3"
    "sleep 0"
    # MacBookPro16,1 SLPT[2] requires standby=1 alongside hibernatemode=25 for real ACPI S4
    # (standby=0 falls through to NormalSleep and zeroes hibernatemode).
    "standby 1"
    "autopoweroff 0"
    "hibernatemode 25"
  )

  if [[ "$dry" -eq 1 ]]; then
    say "[dry-run] would tune pmset -b: ${pairs[*]}"
    return 0
  fi

  if [[ ! -f "$RECEIPT_DIR/pmset-battery.orig" ]]; then
    pmset -g custom 2>/dev/null | awk '
      /^Battery Power:/ { in_b=1; next }
      /^[A-Z]/ { in_b=0 }
      in_b && NF >= 2 { print $1, $2 }
    ' > "$RECEIPT_DIR/pmset-battery.orig"
    say "saved original pmset -b values to $RECEIPT_DIR/pmset-battery.orig"
  fi

  local item k v
  for item in "${pairs[@]}"; do
    k="${item% *}"
    v="${item#* }"
    if pmset -b "$k" "$v" >/dev/null 2>&1; then
      say "pmset -b $k $v"
    else
      say "pmset -b $k $v (not supported on this host, skipped)"
    fi
  done
}

rollback_pmset() {
  [[ -f "$RECEIPT_DIR/pmset-battery.orig" ]] || return 0
  local k v
  while read -r k v; do
    [[ -n "$k" && -n "$v" ]] || continue
    case " $PMSET_KEYS " in
      *" $k "*) pmset -b "$k" "$v" >/dev/null 2>&1 || true ;;
    esac
  done < "$RECEIPT_DIR/pmset-battery.orig"
  rm -f "$RECEIPT_DIR/pmset-battery.orig"
  say "restored original pmset -b settings"
}

# ---- 2. Disable macOS OTA auto-download (keep XProtect security data) ----
apply_swu() {
  local dry="$1"
  if [[ "$dry" -eq 1 ]]; then
    say "[dry-run] would set AutomaticDownload=false, AutomaticallyInstallMacOSUpdates=false in $SWU_PLIST (keeping XProtect)"
    return 0
  fi
  if [[ -f "$SWU_PLIST" && ! -f "$RECEIPT_DIR/SoftwareUpdate.plist.orig" ]]; then
    cp -p "$SWU_PLIST" "$RECEIPT_DIR/SoftwareUpdate.plist.orig"
  fi
  defaults write "$SWU_PLIST" AutomaticDownload -bool false
  defaults write "$SWU_PLIST" AutomaticallyInstallMacOSUpdates -bool false
  defaults write "$SWU_PLIST" ConfigDataInstall -bool true
  defaults write "$SWU_PLIST" CriticalUpdateInstall -bool true
  say "disabled macOS OTA auto-downloads (kept XProtect ConfigDataInstall & CriticalUpdateInstall)"
}

rollback_swu() {
  if [[ -f "$RECEIPT_DIR/SoftwareUpdate.plist.orig" ]]; then
    cp -p "$RECEIPT_DIR/SoftwareUpdate.plist.orig" "$SWU_PLIST"
    rm -f "$RECEIPT_DIR/SoftwareUpdate.plist.orig"
    say "restored original $SWU_PLIST"
  fi
}

# ---- 3. Quiet Siri / Apple Intelligence background daemons ----
apply_siri() {
  local dry="$1"
  [[ "$SKIP_SIRI" -eq 0 ]] || { say "skipping Siri quiet (--skip-siri)"; return 0; }
  local uid home prefs ap sp
  while IFS=$'\t' read -r uid home; do
    prefs="$home/Library/Preferences"
    ap="$prefs/com.apple.assistant.support.plist"
    sp="$prefs/com.apple.Siri.plist"
    if [[ "$dry" -eq 1 ]]; then
      say "[dry-run] uid $uid: would set Assistant Enabled=false and VoiceTriggerUserEnabled=false"
      continue
    fi
    if [[ -f "$ap" && ! -f "$RECEIPT_DIR/assistant-$uid.plist.orig" ]]; then
      cp -p "$ap" "$RECEIPT_DIR/assistant-$uid.plist.orig"
      printf '%s\n' "$ap" > "$RECEIPT_DIR/assistant-$uid.path"
    fi
    if [[ -f "$sp" && ! -f "$RECEIPT_DIR/siri-$uid.plist.orig" ]]; then
      cp -p "$sp" "$RECEIPT_DIR/siri-$uid.plist.orig"
      printf '%s\n' "$sp" > "$RECEIPT_DIR/siri-$uid.path"
    fi
    sudo -u "#$uid" defaults write com.apple.assistant.support "Assistant Enabled" -bool false 2>/dev/null || true
    sudo -u "#$uid" defaults write com.apple.Siri VoiceTriggerUserEnabled -bool false 2>/dev/null || true
    sudo -u "#$uid" defaults write com.apple.Siri StatusMenuVisible -bool false 2>/dev/null || true
    say "uid $uid: quieted Siri / VoiceTrigger background daemons"
  done < <(iter_uids)
}

rollback_siri() {
  local f uid dst
  for f in "$RECEIPT_DIR"/assistant-*.plist.orig; do
    [[ -f "$f" ]] || continue
    uid="${f##*/assistant-}"; uid="${uid%.plist.orig}"
    dst=$(cat "$RECEIPT_DIR/assistant-$uid.path" 2>/dev/null || true)
    [[ -n "$dst" ]] && cp -p "$f" "$dst" && chown "$uid" "$dst"
    rm -f "$f" "$RECEIPT_DIR/assistant-$uid.path"
    say "uid $uid: restored original assistant preferences"
  done
  for f in "$RECEIPT_DIR"/siri-*.plist.orig; do
    [[ -f "$f" ]] || continue
    uid="${f##*/siri-}"; uid="${uid%.plist.orig}"
    dst=$(cat "$RECEIPT_DIR/siri-$uid.path" 2>/dev/null || true)
    [[ -n "$dst" ]] && cp -p "$f" "$dst" && chown "$uid" "$dst"
    rm -f "$f" "$RECEIPT_DIR/siri-$uid.path"
    say "uid $uid: restored original Siri preferences"
  done
}

# ---- 4. Receipt-backed launchd disables (from disabled-jobs.conf) ----
parse_disabled_jobs() {
  awk -v want_respawn="$QUIET_RESPAWN" '
    { sub(/#.*/, "") }
    /^[[:space:]]*$/ { next }
    /^\[default\]/ { sec="default"; next }
    /^\[respawn\]/ { sec="respawn"; next }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      if (sec == "default" || (sec == "respawn" && want_respawn == 1)) print $1
    }
  ' "$SCRIPT_DIR/disabled-jobs.conf"
}

job_is_disabled() {
  local dom="$1" label="$2"
  launchctl print-disabled "$dom" 2>/dev/null | awk -v l="$label" '
    $2 == "=>" { gsub(/"/, "", $1); if ($1 == l) { print ($3 == "disabled" || $3 == "true") ? "true" : "false"; found=1 } }
    END { if (!found) print "default" }
  '
}

apply_launchd_quiet() {
  local dry="$1"
  local receipt="$RECEIPT_DIR/launchd.tsv"
  local entry kind label dom cur uid _home

  while read -r entry; do
    [[ -n "$entry" ]] || continue
    kind="${entry%%/*}"
    label="${entry#*/}"
    if [[ "$kind" == "system" ]]; then
      dom="system"
      if [[ "$dry" -eq 1 ]]; then
        say "[dry-run] would disable $dom/$label"
        continue
      fi
      cur=$(job_is_disabled "$dom" "$label")
      if ! grep -Fq "${dom}	${label}	" "$receipt" 2>/dev/null; then
        printf '%s\t%s\t%s\n' "$dom" "$label" "$cur" >> "$receipt"
      fi
      launchctl disable "$dom/$label" >/dev/null 2>&1 || true
      launchctl bootout "$dom/$label" >/dev/null 2>&1 || true
      say "disabled $dom/$label (was: $cur)"
    elif [[ "$kind" == "gui" ]]; then
      while IFS=$'\t' read -r uid _home; do
        dom="gui/$uid"
        if [[ "$dry" -eq 1 ]]; then
          say "[dry-run] would disable $dom/$label"
          continue
        fi
        cur=$(job_is_disabled "$dom" "$label")
        if ! grep -Fq "${dom}	${label}	" "$receipt" 2>/dev/null; then
          printf '%s\t%s\t%s\n' "$dom" "$label" "$cur" >> "$receipt"
        fi
        launchctl disable "$dom/$label" >/dev/null 2>&1 || true
        launchctl bootout "$dom/$label" >/dev/null 2>&1 || true
        say "disabled $dom/$label (was: $cur)"
      done < <(iter_uids)
    fi
  done < <(parse_disabled_jobs)
}

rollback_launchd_quiet() {
  local receipt="$RECEIPT_DIR/launchd.tsv"
  [[ -f "$receipt" ]] || return 0
  local dom label orig
  while IFS=$'\t' read -r dom label orig; do
    [[ -n "$dom" && -n "$label" ]] || continue
    if [[ "$orig" != "true" ]]; then
      launchctl enable "$dom/$label" >/dev/null 2>&1 || true
      say "re-enabled $dom/$label (will load on next boot/login)"
    fi
  done < "$receipt"
  rm -f "$receipt"
}

# ---- 5. Install event-driven battery-saver daemon + panel-rate helper ----
install_agent() {
  local dry="$1"
  [[ "$SKIP_AGENT" -eq 0 ]] || { say "skipping battery-saver daemon (--skip-agent)"; return 0; }
  if [[ "$dry" -eq 1 ]]; then
    say "[dry-run] would compile panel-rate.c, install $LIBEXEC/redmibook-battery-saver, and load $DAEMON_PLIST"
    return 0
  fi

  install -d -o root -g wheel -m 755 "$LIBEXEC"
  if command -v clang >/dev/null 2>&1; then
    if clang -O2 -Wall -Wextra -o "$LIBEXEC/redmibook-panel-rate" "$SCRIPT_DIR/panel-rate.c" \
        -framework CoreFoundation -framework CoreGraphics 2>/dev/null; then
      chown root:wheel "$LIBEXEC/redmibook-panel-rate"
      chmod 755 "$LIBEXEC/redmibook-panel-rate"
      say "compiled and installed $LIBEXEC/redmibook-panel-rate"
    else
      say "WARN: clang failed to compile panel-rate.c (install Command Line Tools: xcode-select --install); continuing without auto refresh-rate drop"
    fi
    if [[ -f "$SCRIPT_DIR/amd-cpu-pm.c" ]]; then
      if clang -O2 -Wall -Wextra -Werror -o "$LIBEXEC/redmibook-amd-cpu-pm" "$SCRIPT_DIR/amd-cpu-pm.c" \
          -framework CoreFoundation -framework IOKit 2>/dev/null; then
        chown root:wheel "$LIBEXEC/redmibook-amd-cpu-pm"
        chmod 755 "$LIBEXEC/redmibook-amd-cpu-pm"
        say "compiled and installed $LIBEXEC/redmibook-amd-cpu-pm"
      else
        say "WARN: clang failed to compile amd-cpu-pm.c; continuing without AMDRyzenCPUPowerManagement CLI"
      fi
    fi
  else
    say "WARN: clang not found; skipping native helpers"
  fi

  install -o root -g wheel -m 755 "$SCRIPT_DIR/battery-saver-agent.sh" "$LIBEXEC/redmibook-battery-saver"
  install -o root -g wheel -m 644 "$SCRIPT_DIR/com.redmibook.battery-saver.plist" "$DAEMON_PLIST"

  if [[ ! -f "$STATE_DIR/conf" ]]; then
    cat > "$STATE_DIR/conf" <<'EOF'
# Redmi Book Pro 15 2023 battery-saver-agent configuration (Stage B verified)
rate=0
battery_hz=60
defer=1
awdl=0
lw_audiomxd=1
gpu_cg=1
gpu_gfxoff=1
ac_gfxoff=1
ac_gfxoff_delay_ms=80
bat_gfxoff_delay_ms=50
gpu_ip_pg=1
dcn_lp=1
dcn_pg=1
vbl_idle_coalesce=1
drr=1
drr_min_hz=48
ac_drr_max_hz=120
bat_drr_max_hz=60
drr_idle_ms=120
gpu_smu=1
dark_smu=1
bat_gfx_mhz=400
bat_fclk_mhz=400
bat_soc_mhz=400
dark_gfx_mhz=400
dark_fclk_mhz=400
dark_soc_mhz=400
ac_gfx_mhz=2700
ac_fclk_mhz=1600
ac_soc_mhz=1200
vbl_unstaged=1
bat_wait_spin_us=10
ac_wait_spin_us=50
cpu_cc6=1
cpu_epp=1
cpu_cppc_cap=1
bat_cppc_min=16
bat_cppc_max=75
dark_cppc_max=42
bat_epp=240
dark_epp=255
ac_epp=0
cpu_cpb=0
bat_cpb=0
dark_cpb=0
ac_cpb=1
cpu_stapm=0
bat_stapm_mw=15000
dark_stapm_mw=12000
ac_stapm_mw=0
EOF
    chmod 644 "$STATE_DIR/conf"
  else
    # Add any newly introduced keys without overwriting existing user preferences
    local kv k
    for kv in \
      "gpu_cg=1" "gpu_gfxoff=1" "ac_gfxoff=1" \
      "ac_gfxoff_delay_ms=80" "bat_gfxoff_delay_ms=50" \
      "gpu_ip_pg=1" "dcn_lp=1" "dcn_pg=1" \
      "vbl_idle_coalesce=1" "drr=1" "drr_min_hz=48" \
      "ac_drr_max_hz=120" "bat_drr_max_hz=60" "drr_idle_ms=120" \
      "gpu_smu=1" "dark_smu=1" \
      "bat_gfx_mhz=400" "bat_fclk_mhz=400" "bat_soc_mhz=400" \
      "dark_gfx_mhz=400" "dark_fclk_mhz=400" "dark_soc_mhz=400" \
      "ac_gfx_mhz=2700" "ac_fclk_mhz=1600" "ac_soc_mhz=1200" \
      "vbl_unstaged=1" "bat_wait_spin_us=10" "ac_wait_spin_us=50" "cpu_cc6=1" "cpu_epp=1" \
      "cpu_cppc_cap=1" "bat_cppc_min=16" "bat_cppc_max=75" "dark_cppc_max=42" \
      "bat_epp=240" "dark_epp=255" "ac_epp=0" \
      "cpu_cpb=0" "bat_cpb=0" "dark_cpb=0" "ac_cpb=1" \
      "cpu_stapm=0" "bat_stapm_mw=15000" "dark_stapm_mw=12000" "ac_stapm_mw=0"; do
      k="${kv%%=*}"
      if ! grep -Eq "^[[:space:]]*${k}[[:space:]]*=" "$STATE_DIR/conf" 2>/dev/null; then
        printf '%s\n' "$kv" >> "$STATE_DIR/conf"
      fi
    done
  fi

  launchctl bootout "system/$DAEMON_LABEL" >/dev/null 2>&1 || true
  launchctl enable "system/$DAEMON_LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap system "$DAEMON_PLIST"
  say "installed and started $DAEMON_LABEL"
}

remove_agent() {
  if [[ -x "$LIBEXEC/redmibook-battery-saver" ]]; then
    "$LIBEXEC/redmibook-battery-saver" --restore >/dev/null 2>&1 || true
  fi
  launchctl bootout "system/$DAEMON_LABEL" >/dev/null 2>&1 || true
  rm -f "$DAEMON_PLIST" "$LIBEXEC/redmibook-battery-saver" "$LIBEXEC/redmibook-panel-rate" "$LIBEXEC/redmibook-amd-cpu-pm"
  say "stopped and removed $DAEMON_LABEL"
}

# ---- Commands ----
cmd_status() {
  echo "=== Battery pmset ==="
  pmset -g custom 2>/dev/null | awk '/^Battery Power:/{p=1} /^[A-Z]/ && !/^Battery Power:/{p=0} p' || true
  echo ""
  echo "=== Wallpaper ==="
  bash "$SCRIPT_DIR/still-wallpaper.sh" --status || true
  echo ""
  echo "=== Battery Saver Daemon ==="
  if [[ -x "$LIBEXEC/redmibook-battery-saver" ]]; then
    "$LIBEXEC/redmibook-battery-saver" --status 15 || true
  else
    echo "not installed"
  fi
  echo ""
  echo "=== Receipts ($RECEIPT_DIR) ==="
  ls -la "$RECEIPT_DIR" 2>/dev/null || echo "none"
}

case "$MODE" in
  --status)
    cmd_status
    ;;
  --dry-run)
    apply_pmset 1
    apply_swu 1
    apply_siri 1
    apply_launchd_quiet 1
    [[ "$SKIP_WALLPAPER" -eq 0 ]] && bash "$SCRIPT_DIR/still-wallpaper.sh" --dry-run || say "skipping wallpaper (--skip-wallpaper)"
    install_agent 1
    ;;
  --apply)
    require_root
    install -d -o root -g wheel -m 700 "$STATE_DIR" "$RECEIPT_DIR"
    apply_pmset 0
    apply_swu 0
    apply_siri 0
    apply_launchd_quiet 0
    if [[ "$SKIP_WALLPAPER" -eq 0 ]]; then
      bash "$SCRIPT_DIR/still-wallpaper.sh" --apply
    else
      say "skipping wallpaper (--skip-wallpaper)"
    fi
    install_agent 0
    say "all optimizations applied. Run 'sudo bash Tools/power/power-audit.sh' on battery to measure before/after."
    ;;
  --rollback)
    require_root
    remove_agent
    bash "$SCRIPT_DIR/still-wallpaper.sh" --restore || true
    rollback_launchd_quiet
    rollback_siri
    rollback_swu
    rollback_pmset
    say "rollback complete (reboot recommended so re-enabled launchd jobs reload cleanly)."
    ;;
esac
