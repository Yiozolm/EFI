#!/bin/sh
# Event-driven, zero-polling battery & Low Power Mode saver for Redmi Book Pro 15 2023.
# Adapted from UniXNU-xiaomipad8pro's piano-battery-saver.sh, piano-policy-agent.sh, and piano-lw-quiet.sh.
#
# Stock macOS tools only (notifyutil, pmset, taskpolicy, launchctl, ifconfig, pgrep, ps, logger)
# plus the optional local panel-rate binary compiled from Tools/power/panel-rate.c.
#
# Behavior:
#   - Listens on Darwin notifications (0 polling while logged in):
#       com.apple.system.powersources.source
#       com.apple.system.lowpowermode
#       com.apple.iokit.hid.displayStatus
#       com.apple.powerd.assertionpolicy
#       com.apple.system.powermanagement.useractivity
#   - Enables GC 11.0.1 MGCG + FGCG clock gating (0xec48 via RLC safe mode) whenever nullarc
#     RLC is active (~15 W / -10 C idle savings with zero performance cost).
#   - Three power modes:
#       normal: AC power, LPM off, display awake -> full SMU clocks (2700/1600/1200 MHz), VBL staged
#       save:   Battery or LPM on, display awake -> SMU tri-clock cap (400/400/400 MHz),
#               unstaged VBL (debug.phxfb_vbl_staged=0), PhxDRR 48..120 Hz, CPPC cap, taskpolicy -b
#       dark:   Display asleep (battery or AC)   -> deep-idle SMU clocks (400/400/400 MHz),
#               unstaged VBL, PhxDRR kept at 48 Hz, tighter CPPC cap, instant restore on display wake (0 s delay)
#   - Every start/restart restores any prior run's actions first, so a crash or reboot never
#     leaves the system throttled or stuck at 60 Hz.
#   - Kill switch: `sudo touch /private/var/db/redmibook-power/off` (restores all & disarms).
#   - Per-feature toggles in `/private/var/db/redmibook-power/conf`:
#       rate=0          # opt-in (1): drop built-in panel to battery_hz via CoreGraphics (redundant when drr=1)
#       battery_hz=60   # target refresh rate in Save mode (when rate=1)
#       defer=1         # taskpolicy -b on heavy background daemons listed in defer.list
#       awdl=0          # opt-in (1): bring awdl0 down in Save mode (if AWDL causes >250 wakeups/s)
#       lw_audiomxd=1   # stop spinning audiomxd ONLY while nobody is logged in; SIGCONT on login
#       gpu_cg=1        # enable GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG (build 36) or 0xec48 fallback
#       gpu_gfxoff=0    # opt-in (1): kernel-managed GC 11.0.1 GFXOFF (default 0 pending B-73 Core 0/1 C0 audit)
#       ac_gfxoff=1     # keep GFXOFF enabled on AC as well (delay=ac_gfxoff_delay_ms)
#       ac_gfxoff_delay_ms=80   # AC idle debounce before AllowGfxOff
#       bat_gfxoff_delay_ms=50  # Battery/Save idle debounce before AllowGfxOff
#       gpu_ip_pg=1     # send AllowZstates (0x25) + MmhubPgEn (0x30) via SMU (VCN/JPEG/ISP are already off by default)
#       dcn_lp=1        # configure VBIOSSMC DCFCLK=200/DeepSleep=100/Z9|Z10 (ODM2) or Z8|Z9|Z10 (single-pipe)
#       dcn_pg=1        # power-gate unused DCN 3.1.4 blocks via debug.phxfb_dcn_pg
#       drr=1           # enable kernel PhxDRR dynamic refresh rate (48..max Hz via OTG_V_TOTAL)
#       drr_min_hz=48   # idle refresh rate floor (Hz) when DRR is active
#       ac_drr_max_hz=120  # AC active refresh rate ceiling (clamped to current base Hz)
#       bat_drr_max_hz=60  # Battery active refresh rate ceiling (48..60 Hz; set 120 to keep 120 Hz on battery)
#       drr_idle_ms=120 # ms without frame present before DRR drops to drr_min_hz
#       gpu_smu=1       # apply SMU 13.0.4 tri-clock caps (GFX/FCLK/SOC) in Save/Dark modes
#       dark_smu=1      # apply deep-idle SMU clocks while display is asleep
#       bat_gfx_mhz=400 # Save-mode GFX soft max MHz
#       bat_fclk_mhz=400# Save-mode FCLK soft max MHz
#       bat_soc_mhz=400 # Save-mode SOCCLK soft max MHz
#       dark_gfx_mhz=400# Dark-mode GFX soft max MHz
#       dark_fclk_mhz=400# Dark-mode FCLK soft max MHz
#       dark_soc_mhz=400# Dark-mode SOCCLK soft max MHz
#       ac_gfx_mhz=2700 # Normal-mode GFX soft max MHz
#       ac_fclk_mhz=1600# Normal-mode FCLK soft max MHz
#       ac_soc_mhz=1200 # Normal-mode SOCCLK soft max MHz
#       vbl_unstaged=1  # set debug.phxfb_vbl_staged=0 in Save/Dark (~-140 TMR IRQs/s)
#       vbl_idle_coalesce=1 # enable debug.phxfb_vbl_idle_coalesce=1 in all modes
#       bat_wait_spin_us=10 # Save/Dark debug.phx_wait_spin_us (microsecond busy-spin before C-state sleep)
#       ac_wait_spin_us=50  # Normal-mode debug.phx_wait_spin_us (restored on AC / --restore)
#       cpu_cc6=1       # enable AMD CC6 deep idle when AMDRyzenCPUPowerManagement is loaded
#       cpu_epp=1       # set Zen 4 CPPC EPP (Save=240, Dark=255, Normal=0) when loaded
#       cpu_cppc_cap=1  # hold Zen 4 CPPC MaxPerf cap in Save/Dark (keeps shared VDDCR_VDD at 0.72V!)
#       bat_cppc_min=16 # Save/Dark CPPC min perf (16 = ~400 MHz)
#       bat_cppc_max=75 # Save CPPC max perf (75 = ~1.9 GHz across 8C/16T; lifted to 5.125 GHz on AC)
#       dark_cppc_max=42# Dark CPPC max perf (42 = lowNL ~1.1 GHz)
#       bat_epp=240     # Save-mode CPPC EPP (0=perf .. 255=power-save)
#       dark_epp=255    # Dark-mode CPPC EPP
#       ac_epp=0        # Normal-mode CPPC EPP
#       cpu_cpb=0       # opt-in (1): manage AMD Core Performance Boost (MSR 0xC0010015[25]) per mode
#       bat_cpb=0       # Save-mode CPB (0=boost OFF <=3.8 GHz base, 1=boost ON)
#       dark_cpb=0      # Dark-mode CPB (0=boost OFF)
#       ac_cpb=1        # Normal-mode (AC) CPB (1=boost ON; set 0 for cool/quiet AC ceiling)
#       cpu_stapm=0     # opt-in (1): manage Phoenix SMU STAPM/Fast/Slow PPT ceiling (mW) per mode
#       bat_stapm_mw=15000  # Save-mode STAPM/Fast/Slow ceiling (5000..65000 mW; never raises above Fn+K)
#       dark_stapm_mw=12000 # Dark-mode STAPM/Fast/Slow ceiling (5000..65000 mW)
#       ac_stapm_mw=0       # Normal-mode STAPM ceiling (0=auto-restore saved Fn+K/BIOS limit; or 5000..65000 mW)
#
# Usage (root):
#   redmibook-battery-saver                   # run event loop (invoked by LaunchDaemon)
#   redmibook-battery-saver --status [N]      # show state, applied actions, and last N log lines
#   redmibook-battery-saver --apply           # force Save mode immediately (A/B testing)
#   redmibook-battery-saver --restore         # undo all actions immediately
#   redmibook-battery-saver --event           # evaluate current power state once
#   redmibook-battery-saver --reload          # restore all and re-evaluate conf immediately (for bisecting)
set -u

SRC_NOTE="com.apple.system.powersources.source"
LPM_NOTE="com.apple.system.lowpowermode"
DISP_NOTE="com.apple.iokit.hid.displayStatus"
POLICY_NOTE="com.apple.powerd.assertionpolicy"
USERACT_NOTE="com.apple.system.powermanagement.useractivity"
STATE_DIR="/private/var/db/redmibook-power"
CONF="$STATE_DIR/conf"
DEFER_LIST="$STATE_DIR/defer.list"
PANEL_RATE="/usr/local/libexec/redmibook-panel-rate"
AMD_CPU_PM="/usr/local/libexec/redmibook-amd-cpu-pm"
PHXCTL="/Users/Shared/gpu/phxctl/phxctl"
LOCK_DIR="$STATE_DIR/lock"

DEBOUNCE="${REDMIBOOK_SAVER_DEBOUNCE:-15}"
DARK_DEBOUNCE="${REDMIBOOK_SAVER_DARK_DEBOUNCE:-5}"
MIN_UP="${REDMIBOOK_SAVER_MIN_UP:-45}"
BOOT_RETRY_MAX="${REDMIBOOK_SAVER_BOOT_RETRIES:-6}"
BOOT_RETRY_INTERVAL="${REDMIBOOK_SAVER_BOOT_RETRY_SEC:-10}"

notify_pid=""
notify_dir=""
lw_pid=""
retry_pid=""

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
  # pmset -g reports the live active lowpowermode for the current power source;
  # notifyutil -g com.apple.system.lowpowermode can stay 1 after plugging in AC.
  v=$(pmset -g 2>/dev/null | awk '$1 == "lowpowermode" { print $2; exit }')
  case "$v" in
    0|1) echo "$v" ;;
    *)
      v=$(notifyutil -g "$LPM_NOTE" 2>/dev/null | awk '{print $2}')
      case "$v" in
        0|1) echo "$v" ;;
        *)   echo 0 ;;
      esac
      ;;
  esac
}

display_status() {
  # On nullarc PhxAMDFB, com.apple.iokit.hid.displayStatus can stay 0 forever.
  # IODisplayWrangler CurrentPowerState is authoritative:
  #   0=off, 1=display sleep (pmset displaysleepnow), 2=standby/doze -> asleep (0)
  #   3=dimmed, 4=full on -> awake (1)
  ps=$(ioreg -r -c IODisplayWrangler -d 1 2>/dev/null | sed -n 's/.*"CurrentPowerState"=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  case "$ps" in
    0|1|2) echo 0 ;;
    [3-9]*) echo 1 ;;
    *) echo 1 ;;
  esac
}

cur_state() { cat "$STATE_DIR/state" 2>/dev/null || echo normal; }
set_state() { printf '%s\n' "$1" > "$STATE_DIR/state.new" && mv -f "$STATE_DIR/state.new" "$STATE_DIR/state"; }

acquire_lock() {
  _tries=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    _owner=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$_owner" ] && ! kill -0 "$_owner" 2>/dev/null; then
      rm -rf "$LOCK_DIR" 2>/dev/null || true
      continue
    fi
    _tries=$((_tries + 1))
    [ "$_tries" -ge 100 ] && return 1
    sleep 0.1 2>/dev/null || sleep 1
  done
  printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
  return 0
}

release_lock() {
  _owner=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  if [ -z "$_owner" ] || [ "$_owner" = "$$" ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
  fi
}

# ---- 1. Refresh rate (120 Hz <-> 60 Hz) via CoreGraphics in console Aqua session ----
rate_apply() {
  [ "$(conf_get rate 0)" = 1 ] || return 0
  [ -x "$PANEL_RATE" ] || return 0
  uid=$(console_uid)
  [ "$uid" -ge 501 ] || return 0

  target_hz=$(conf_get battery_hz 60)
  created_saved=0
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
    created_saved=1
  fi
  out=$(launchctl asuser "$uid" "$PANEL_RATE" set "$target_hz" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    say "rate: $out"
  else
    [ "$created_saved" -eq 1 ] && rm -f "$STATE_DIR/saved.hz"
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
    trap - EXIT HUP INT TERM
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
  ) </dev/null >/dev/null 2>&1 3<&- &
  lw_pid=$!
}

# ---- 5. GC 11.0.1 MGCG + FGCG clock gating (0xec48 via RLC safe mode 0xa980) ----
phx_read_reg() {
  [ -x "$PHXCTL" ] || return 1
  "$PHXCTL" regs "$1" 2>/dev/null | awk -F': ' '/0x[0-9a-fA-F]+:/ { print $2; exit }'
}

phx_reg_valid() {
  # Reject empty, non-hex, and PCI unmapped/reset/D3 sentinel 0xffffffff
  case "${1:-}" in
    0x|0X) return 1 ;;
    0x*[!0-9a-fA-F]*|0X*[!0-9a-fA-F]*) return 1 ;;
    0x*|0X*)
      [ "$(($1))" -ne 4294967295 ] 2>/dev/null && return 0
      ;;
  esac
  return 1
}

phx_rlc_ready() {
  v=$(phx_read_reg 0xec00) || return 1
  phx_reg_valid "$v" || return 1
  [ $((v & 1)) -eq 1 ] && return 0
  return 1
}

rlc_write_mgcg() {
  # $1 = target hex value for regRLC_CGTT_MGCG_OVERRIDE (0xec48)
  target="$1"
  "$PHXCTL" wreg 0xa980 0x3 >/dev/null 2>&1 || return 1
  i=0
  ready=0
  while [ "$i" -lt 20 ]; do
    sm=$(phx_read_reg 0xa980) || break
    phx_reg_valid "$sm" || break
    if [ $((sm & 1)) -eq 0 ]; then
      ready=1
      break
    fi
    i=$((i + 1))
    sleep 0.01 2>/dev/null || sleep 1
  done
  rc=1
  if [ "$ready" -eq 1 ]; then
    "$PHXCTL" wreg 0xec48 "$target" >/dev/null 2>&1 && rc=0
  fi
  "$PHXCTL" wreg 0xa980 0x1 >/dev/null 2>&1 || true
  return "$rc"
}

gpu_cg_apply() {
  [ "$(conf_get gpu_cg 1)" = 1 ] || return 0
  # Prefer kernel-managed full GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG (PhxBringup build 36+)
  kcg=$(sysctl -n debug.phx_cgpg 2>/dev/null || true)
  if [ "$kcg" = 0 ] || [ "$kcg" = 1 ]; then
    [ "$kcg" = 1 ] && { [ -f "$STATE_DIR/gpu_cg.kernel" ] || printf '1\n' > "$STATE_DIR/gpu_cg.kernel"; return 0; }
    if sysctl -w debug.phx_cgpg=1 >/dev/null 2>&1; then
      printf '1\n' > "$STATE_DIR/gpu_cg.kernel"
      say "gpu-cg: kernel GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG enabled (debug.phx_cgpg=1)"
    fi
    return 0
  fi
  phx_rlc_ready || return 0
  cur=$(phx_read_reg 0xec48) || return 0
  phx_reg_valid "$cur" || return 0
  [ "$((cur))" -ne 0 ] || return 0
  # Clear MGCG (0x0026) + SRAM FGCG (0x0100) + Repeater FGCG (0x0200) + PerfClk (0x0400) = 0x0726
  want_num=$((cur & ~0x0726))
  want=$(printf '0x%08x' "$want_num")
  if [ "$((cur))" -eq "$((want_num))" ]; then
    [ -f "$STATE_DIR/saved.gpu_cg" ] || printf '%s\n' "$cur" > "$STATE_DIR/saved.gpu_cg"
    return 0
  fi
  if rlc_write_mgcg "$want"; then
    [ -f "$STATE_DIR/saved.gpu_cg" ] || printf '%s\n' "$cur" > "$STATE_DIR/saved.gpu_cg"
    say "gpu-cg: GC 11.0.1 MGCG+FGCG enabled (0xec48: $cur -> $want)"
  else
    say "gpu-cg: failed to write 0xec48 (safe mode busy)"
  fi
}

gpu_cg_restore() {
  if [ -f "$STATE_DIR/gpu_cg.kernel" ]; then
    rm -f "$STATE_DIR/gpu_cg.kernel"
    sysctl -w debug.phx_cgpg=0 >/dev/null 2>&1 && say "gpu-cg: restored debug.phx_cgpg=0" || true
  fi
  [ -f "$STATE_DIR/saved.gpu_cg" ] || return 0
  orig=$(cat "$STATE_DIR/saved.gpu_cg" 2>/dev/null || true)
  rm -f "$STATE_DIR/saved.gpu_cg"
  phx_reg_valid "$orig" || return 0
  [ "$((orig))" -ne 0 ] || return 0
  phx_rlc_ready || return 0
  if rlc_write_mgcg "$orig"; then
    say "gpu-cg: restored 0xec48 -> $orig"
  fi
}

# ---- 5b. Kernel-managed GFXOFF (PhxBringup build 36+) ----
gpu_gfxoff_apply() {
  # $1 = profile (normal | save | dark)
  [ "$(conf_get gpu_gfxoff 0)" = 1 ] || return 0
  cur=$(sysctl -n debug.phx_gfxoff 2>/dev/null || true)
  case "$cur" in 0|1) ;; *) return 0 ;; esac
  prof="$1"
  if [ "$prof" = normal ] && [ "$(conf_get ac_gfxoff 1)" != 1 ]; then
    gpu_gfxoff_restore
    return 0
  fi
  case "$prof" in
    dark)   delay=50 ;;
    save)   delay=$(conf_get bat_gfxoff_delay_ms 50) ;;
    *)      delay=$(conf_get ac_gfxoff_delay_ms 80) ;;
  esac
  sysctl -w "debug.phx_gfxoff_delay_ms=$delay" >/dev/null 2>&1 || true
  prev=$(cat "$STATE_DIR/gpu_gfxoff.profile" 2>/dev/null || true)
  if [ "$cur" = 0 ] || [ "$prev" != "$prof" ]; then
    if sysctl -w debug.phx_gfxoff=1 >/dev/null 2>&1; then
      printf '%s\n' "$prof" > "$STATE_DIR/gpu_gfxoff.profile"
      say "gpu-gfxoff: enabled (profile=$prof delay=${delay}ms)"
    fi
  fi
}

gpu_gfxoff_restore() {
  [ -f "$STATE_DIR/gpu_gfxoff.profile" ] || return 0
  rm -f "$STATE_DIR/gpu_gfxoff.profile"
  sysctl -w debug.phx_gfxoff=0 >/dev/null 2>&1 && say "gpu-gfxoff: disabled (GPU awake)" || true
}

# ---- 5c. SMU 13.0.4 Zstates / MMHUB PG (NEVER send PowerDownVcn/Jpeg/Isp/Umsch) ----
gpu_ip_pg_apply() {
  [ "$(conf_get gpu_ip_pg 1)" = 1 ] || return 0
  [ -f "$STATE_DIR/gpu_ip_pg.on" ] && return 0
  cur=$(sysctl -n debug.phx_gfxoff 2>/dev/null || true)
  case "$cur" in 0|1) ;; *) return 0 ;; esac
  [ -x "$PHXCTL" ] || return 0
  applied=""
  for pair in "0x30:0:MMHUB_PG" "0x25:9:ZSTATES"; do
    op=${pair%%:*}
    rest=${pair#*:}
    arg=${rest%%:*}
    tag=${rest#*:}
    if phx_smu_ok "$op" "$arg"; then
      applied="${applied:+$applied }$tag"
    fi
  done
  if [ -n "$applied" ]; then
    printf '%s\n' "$applied" > "$STATE_DIR/gpu_ip_pg.on"
    say "gpu-ip-pg: SMU applied [$applied]"
  fi
}

# ---- 5d. DCN 3.1.4 VBIOSSMC low-power states + unused-block power-gating ----
vbios_smc_send() {
  # $1 = msg hex, $2 = arg hex/dec (MP1 VBIOSSMC regs 0x16283/0x16293/0x1629b; non-GC)
  [ -x "$PHXCTL" ] || return 1
  i=0
  idle=0
  while [ "$i" -lt 20 ]; do
    r=$(phx_read_reg 0x1629b) || return 1
    phx_reg_valid "$r" || return 1
    if [ "$((r))" -ne 0 ]; then
      idle=1
      break
    fi
    i=$((i + 1))
    sleep 0.01 2>/dev/null || sleep 1
  done
  [ "$idle" -eq 1 ] || return 1
  "$PHXCTL" wreg 0x1629b 0 >/dev/null 2>&1 || return 1
  "$PHXCTL" wreg 0x16293 "$2" >/dev/null 2>&1 || return 1
  "$PHXCTL" wreg 0x16283 "$1" >/dev/null 2>&1 || return 1
  i=0
  while [ "$i" -lt 50 ]; do
    r=$(phx_read_reg 0x1629b) || return 1
    phx_reg_valid "$r" || return 1
    if [ "$((r))" -ne 0 ]; then
      [ "$((r))" -eq 1 ] && return 0
      return 1
    fi
    i=$((i + 1))
    sleep 0.01 2>/dev/null || sleep 1
  done
  return 1
}

dcn_lp_apply() {
  [ "$(conf_get dcn_lp 1)" = 1 ] || return 0
  # Detect ODM 2:1 (ODM0_DATA_SRC_SEL 0x4f8b bits [1:0] != 0): use Z9|Z10 (0x0600) on ODM 2:1
  # to avoid Z8's 268 us exit latency underflow at 120 Hz active; single-pipe 48 Hz uses Z8|Z9|Z10 (0x0700).
  odm_raw=$(phx_read_reg 0x4f8b 2>/dev/null || true)
  zmask=0x0700; ztag="Z8|Z9|Z10"
  if phx_reg_valid "$odm_raw" && [ $((odm_raw & 3)) -ne 0 ]; then
    zmask=0x0600; ztag="Z9|Z10"
  fi
  want_tag="DCFCLK=200 DeepSleep=100 $ztag"
  prev_tag=$(cat "$STATE_DIR/dcn_lp.on" 2>/dev/null || true)
  if [ "$prev_tag" != "$want_tag" ]; then
    ok=""
    vbios_smc_send 0x07 200 && ok="${ok:+$ok }DCFCLK=200"
    vbios_smc_send 0x08 100 && ok="${ok:+$ok }DeepSleep=100"
    vbios_smc_send 0x15 "$zmask" && ok="${ok:+$ok }$ztag"
    if [ -n "$ok" ]; then
      printf '%s\n' "$ok" > "$STATE_DIR/dcn_lp.on"
      say "dcn-lp: VBIOSSMC [$ok]"
    fi
  fi
  if [ "$(conf_get dcn_pg 1)" = 1 ]; then
    cur=$(sysctl -n debug.phxfb_dcn_pg 2>/dev/null || true)
    if [ "$cur" = 0 ]; then
      if sysctl -w debug.phxfb_dcn_pg=1 >/dev/null 2>&1; then
        printf '1\n' > "$STATE_DIR/dcn_pg.on"
        say "dcn-pg: unused DCN blocks power-gated (debug.phxfb_dcn_pg=1)"
      fi
    elif [ "$cur" = 1 ]; then
      [ -f "$STATE_DIR/dcn_pg.on" ] || printf '1\n' > "$STATE_DIR/dcn_pg.on"
    fi
  fi
}

dcn_pg_restore() {
  if [ -f "$STATE_DIR/dcn_pg.on" ]; then
    rm -f "$STATE_DIR/dcn_pg.on"
    sysctl -w debug.phxfb_dcn_pg=0 >/dev/null 2>&1 && say "dcn-pg: restored debug.phxfb_dcn_pg=0" || true
  fi
}

# ---- 5e. PhxDRR dynamic refresh rate (48..120 Hz via OTG_V_TOTAL) ----
drr_apply() {
  # $1 = profile (normal | save | dark)
  if [ "$(conf_get vbl_idle_coalesce 1)" = 1 ]; then
    ic=$(sysctl -n debug.phxfb_vbl_idle_coalesce 2>/dev/null || true)
    [ "$ic" = 0 ] && sysctl -w debug.phxfb_vbl_idle_coalesce=1 >/dev/null 2>&1 || true
  fi
  [ "$(conf_get drr 1)" = 1 ] || return 0
  cur=$(sysctl -n debug.phxfb_drr 2>/dev/null || true)
  case "$cur" in 0|1) ;; *) return 0 ;; esac
  prof="$1"
  min_hz=$(conf_get drr_min_hz 48)
  idle_ms=$(conf_get drr_idle_ms 120)
  if [ "$prof" = dark ] || [ "$prof" = save ]; then
    max_hz=$(conf_get bat_drr_max_hz 60)
  else
    max_hz=$(conf_get ac_drr_max_hz 120)
  fi
  cur_max=$(sysctl -n debug.phxfb_drr_max_hz 2>/dev/null || true)
  cur_min=$(sysctl -n debug.phxfb_drr_min_hz 2>/dev/null || true)
  cur_hz=$(sysctl -n debug.phxfb_drr_cur_hz 2>/dev/null || true)
  sysctl -w "debug.phxfb_drr_min_hz=$min_hz" "debug.phxfb_drr_max_hz=$max_hz" "debug.phxfb_drr_idle_ms=$idle_ms" >/dev/null 2>&1 || true
  prev=$(cat "$STATE_DIR/drr.profile" 2>/dev/null || true)
  # Keep debug.phxfb_drr=1 in dark mode too so PhxAMDFB::displayPower(false) holds OTG0 at drr_min_hz (48 Hz)
  # instead of snapping hardware scanout back up to 120 Hz while asleep.
  # Re-writing debug.phxfb_drr=1 on profile/ceiling change invokes PhxAMDFB::setDrrEnabled(true),
  # immediately applying gDrrMaxHz (e.g. 120 -> 60 Hz on battery, 60 -> 120 Hz on AC) without touching eDP AUX.
  need_rearm=0
  if [ "$cur" = 0 ] || [ "$prev" != "$prof" ] || [ "$cur_max" != "$max_hz" ] || [ "$cur_min" != "$min_hz" ]; then
    need_rearm=1
  elif [ "$prof" != dark ] && [ -n "$cur_hz" ] && [ "$cur_hz" -gt "$max_hz" ] 2>/dev/null; then
    need_rearm=1
  fi
  if [ "$need_rearm" = 1 ]; then
    if sysctl -w debug.phxfb_drr=1 >/dev/null 2>&1; then
      printf '%s\n' "$prof" > "$STATE_DIR/drr.profile"
      say "drr: profile=$prof (range=${min_hz}..${max_hz}Hz idle=${idle_ms}ms cur=$(sysctl -n debug.phxfb_drr_cur_hz 2>/dev/null || echo ?))"
    fi
  fi
}

drr_restore() {
  [ -f "$STATE_DIR/drr.profile" ] || return 0
  rm -f "$STATE_DIR/drr.profile"
  sysctl -w debug.phxfb_drr=0 >/dev/null 2>&1 && say "drr: disabled (fixed base refresh)" || true
}

# ---- 6. SMU 13.0.4 tri-clock soft caps (GFX=0x1B, FCLK=0x1E, SOC=0x1D) ----
phx_smu_ok() {
  "$PHXCTL" smu "$1" "$2" 2>/dev/null | grep -q 'resp 0x01 (OK)'
}

gpu_smu_apply() {
  # $1 = profile (save | dark)
  [ "$(conf_get gpu_smu 1)" = 1 ] || return 0
  prof="$1"
  prev=$(cat "$STATE_DIR/gpu_smu.profile" 2>/dev/null || true)
  [ "$prev" = "$prof" ] && return 0
  phx_rlc_ready || return 0
  if [ "$prof" = dark ]; then
    gfx=$(conf_get dark_gfx_mhz 400)
    fclk=$(conf_get dark_fclk_mhz 400)
    soc=$(conf_get dark_soc_mhz 400)
  else
    gfx=$(conf_get bat_gfx_mhz 400)
    fclk=$(conf_get bat_fclk_mhz 400)
    soc=$(conf_get bat_soc_mhz 400)
  fi
  ok_cnt=0
  applied=""
  if phx_smu_ok 0x1b "$gfx"; then ok_cnt=$((ok_cnt + 1)); applied="${applied:+$applied }GFX<=${gfx}"; fi
  if phx_smu_ok 0x1e "$fclk"; then ok_cnt=$((ok_cnt + 1)); applied="${applied:+$applied }FCLK<=${fclk}"; fi
  if phx_smu_ok 0x1d "$soc"; then ok_cnt=$((ok_cnt + 1)); applied="${applied:+$applied }SOC<=${soc}"; fi
  if [ "$ok_cnt" -eq 3 ]; then
    printf '%s\n' "$prof" > "$STATE_DIR/gpu_smu.profile"
    say "gpu-smu: profile=$prof ($applied MHz)"
  elif [ "$ok_cnt" -gt 0 ]; then
    printf 'partial\n' > "$STATE_DIR/gpu_smu.profile"
    say "gpu-smu: partial profile=$prof ($applied MHz; will retry & restore on AC)"
  else
    say "gpu-smu: failed to apply profile=$prof"
  fi
}

gpu_smu_restore() {
  [ -f "$STATE_DIR/gpu_smu.profile" ] || return 0
  rm -f "$STATE_DIR/gpu_smu.profile"
  phx_rlc_ready || return 0
  gfx=$(conf_get ac_gfx_mhz 2700)
  fclk=$(conf_get ac_fclk_mhz 1600)
  soc=$(conf_get ac_soc_mhz 1200)
  ok_cnt=0
  phx_smu_ok 0x1b "$gfx" && ok_cnt=$((ok_cnt + 1))
  phx_smu_ok 0x1e "$fclk" && ok_cnt=$((ok_cnt + 1))
  phx_smu_ok 0x1d "$soc" && ok_cnt=$((ok_cnt + 1))
  if [ "$ok_cnt" -eq 3 ]; then
    say "gpu-smu: restored normal clocks (GFX<=${gfx} FCLK<=${fclk} SOC<=${soc} MHz)"
  else
    say "gpu-smu: warn: restored $ok_cnt/3 clocks (GFX<=${gfx} FCLK<=${fclk} SOC<=${soc} MHz)"
  fi
}

# ---- 7. PhxAMDFB unstaged VBL timer (cuts ~140 TMR IRQs/s) ----
vbl_apply() {
  [ "$(conf_get vbl_unstaged 1)" = 1 ] || return 0
  cur=$(sysctl -n debug.phxfb_vbl_staged 2>/dev/null || true)
  case "$cur" in
    0|1) ;;
    *) return 0 ;;
  esac
  [ "$cur" = 0 ] && return 0
  if sysctl -w debug.phxfb_vbl_staged=0 >/dev/null 2>&1; then
    [ -f "$STATE_DIR/saved.vbl_staged" ] || printf '%s\n' "$cur" > "$STATE_DIR/saved.vbl_staged"
    say "vbl: debug.phxfb_vbl_staged=0 (was $cur)"
  fi
}

vbl_restore() {
  [ -f "$STATE_DIR/saved.vbl_staged" ] || return 0
  orig=$(cat "$STATE_DIR/saved.vbl_staged" 2>/dev/null || true)
  rm -f "$STATE_DIR/saved.vbl_staged"
  case "$orig" in
    0|1) sysctl -w "debug.phxfb_vbl_staged=$orig" >/dev/null 2>&1 && say "vbl: restored debug.phxfb_vbl_staged=$orig" || true ;;
  esac
}

# ---- 7b. PhxBringup fence wait busy-spin threshold (debug.phx_wait_spin_us) ----
wait_spin_apply() {
  # $1 = profile (save | dark | normal)
  cur=$(sysctl -n debug.phx_wait_spin_us 2>/dev/null || true)
  case "$cur" in ''|*[!0-9]*) return 0 ;; esac
  prof="$1"
  if [ "$prof" = normal ]; then
    target=$(conf_get ac_wait_spin_us 50)
  else
    target=$(conf_get bat_wait_spin_us 10)
  fi
  case "$target" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$prof" != normal ] && [ ! -f "$STATE_DIR/saved.wait_spin_us" ]; then
    printf '%s\n' "$cur" > "$STATE_DIR/saved.wait_spin_us"
  fi
  if [ "$cur" != "$target" ]; then
    if sysctl -w "debug.phx_wait_spin_us=$target" >/dev/null 2>&1; then
      say "wait-spin: debug.phx_wait_spin_us=$target (profile=$prof was=$cur)"
    fi
  fi
  [ "$prof" = normal ] && rm -f "$STATE_DIR/saved.wait_spin_us"
}

wait_spin_restore() {
  [ -f "$STATE_DIR/saved.wait_spin_us" ] || return 0
  orig=$(cat "$STATE_DIR/saved.wait_spin_us" 2>/dev/null || true)
  rm -f "$STATE_DIR/saved.wait_spin_us"
  case "$orig" in
    ''|*[!0-9]*) ;;
    *) sysctl -w "debug.phx_wait_spin_us=$orig" >/dev/null 2>&1 && say "wait-spin: restored debug.phx_wait_spin_us=$orig" || true ;;
  esac
}

# ---- 8. AMD Zen 4 CPU CC6 deep idle & CPPC EPP (when AMDRyzenCPUPowerManagement is loaded) ----
cpu_cc6_apply() {
  [ "$(conf_get cpu_cc6 1)" = 1 ] || return 0
  [ -x "$AMD_CPU_PM" ] || return 0
  [ -f "$STATE_DIR/cpu_cc6.on" ] && return 0
  if "$AMD_CPU_PM" c6 1 >/dev/null 2>&1; then
    printf '1\n' > "$STATE_DIR/cpu_cc6.on"
    say "cpu-pm: AMD CC6 deep idle enabled"
  fi
}

cpu_cc6_restore() {
  [ -f "$STATE_DIR/cpu_cc6.on" ] || return 0
  rm -f "$STATE_DIR/cpu_cc6.on"
  [ -x "$AMD_CPU_PM" ] || return 0
  "$AMD_CPU_PM" c6 0 >/dev/null 2>&1 && say "cpu-pm: AMD CC6 deep idle disabled" || true
}

cpu_epp_apply() {
  # $1 = profile (save | dark | normal)
  [ "$(conf_get cpu_epp 1)" = 1 ] || return 0
  [ -x "$AMD_CPU_PM" ] || return 0
  prof="$1"
  prev=$(cat "$STATE_DIR/cpu_epp.profile" 2>/dev/null || true)
  [ "$prev" = "$prof" ] && return 0
  case "$prof" in
    dark)   epp=$(conf_get dark_epp 255) ;;
    save)   epp=$(conf_get bat_epp 240) ;;
    *)      epp=$(conf_get ac_epp 0) ;;
  esac
  if "$AMD_CPU_PM" epp "$epp" >/dev/null 2>&1; then
    if [ "$prof" = normal ]; then
      rm -f "$STATE_DIR/cpu_epp.profile"
    else
      printf '%s\n' "$prof" > "$STATE_DIR/cpu_epp.profile"
    fi
    say "cpu-pm: CPPC EPP=$epp (profile=$prof)"
  fi
}

cpu_epp_restore() {
  [ -f "$STATE_DIR/cpu_epp.profile" ] || return 0
  rm -f "$STATE_DIR/cpu_epp.profile"
  [ -x "$AMD_CPU_PM" ] || return 0
  epp=$(conf_get ac_epp 0)
  "$AMD_CPU_PM" epp "$epp" >/dev/null 2>&1 && say "cpu-pm: restored CPPC EPP=$epp" || true
}

cpu_cppc_cap_restore() {
  [ -f "$STATE_DIR/cpu_cppc_cap.pid" ] || return 0
  cpid=$(awk '{print $1}' "$STATE_DIR/cpu_cppc_cap.pid" 2>/dev/null || true)
  rm -f "$STATE_DIR/cpu_cppc_cap.pid"
  if [ -n "$cpid" ] && pgrep -x redmibook-amd-cpu-pm 2>/dev/null | grep -qx "$cpid"; then
    kill "$cpid" 2>/dev/null || true
    say "cpu-pm: lifted CPPC perf cap (stopped pid $cpid -> unbounded boost)"
  fi
}

cpu_cppc_cap_apply() {
  # $1 = profile (save | dark)
  [ "$(conf_get cpu_cppc_cap 1)" = 1 ] || return 0
  [ -x "$AMD_CPU_PM" ] || return 0
  prof="$1"
  minp=$(conf_get bat_cppc_min 16)
  if [ "$prof" = dark ]; then
    maxp=$(conf_get dark_cppc_max 42)
  else
    maxp=$(conf_get bat_cppc_max 75)
  fi
  if [ -f "$STATE_DIR/cpu_cppc_cap.pid" ]; then
    old_pid=$(awk '{print $1}' "$STATE_DIR/cpu_cppc_cap.pid" 2>/dev/null || true)
    old_prof=$(awk '{print $2}' "$STATE_DIR/cpu_cppc_cap.pid" 2>/dev/null || true)
    if [ "$old_prof" = "$prof" ] && [ -n "$old_pid" ] && pgrep -x redmibook-amd-cpu-pm 2>/dev/null | grep -qx "$old_pid"; then
      return 0
    fi
    cpu_cppc_cap_restore
  fi
  "$AMD_CPU_PM" cap "$minp" "$maxp" </dev/null >/dev/null 2>&1 3<&- &
  cpid=$!
  sleep 0.1 2>/dev/null || sleep 1
  if kill -0 "$cpid" 2>/dev/null; then
    printf '%s %s %s %s\n' "$cpid" "$prof" "$minp" "$maxp" > "$STATE_DIR/cpu_cppc_cap.pid"
    say "cpu-pm: CPPC perf cap=${minp}..${maxp} active (profile=$prof pid=$cpid)"
  fi
}

cpu_cpb_restore() {
  [ -f "$STATE_DIR/cpu_cpb.profile" ] || return 0
  rm -f "$STATE_DIR/cpu_cpb.profile"
  [ -x "$AMD_CPU_PM" ] || return 0
  "$AMD_CPU_PM" cpb 1 >/dev/null 2>&1 && say "cpu-pm: restored AMD CPB=1 (boost ON)" || true
}

cpu_cpb_apply() {
  # $1 = profile (save | dark | normal)
  [ "$(conf_get cpu_cpb 0)" = 1 ] || return 0
  [ -x "$AMD_CPU_PM" ] || return 0
  prof="$1"
  case "$prof" in
    dark)   want=$(conf_get dark_cpb 0) ;;
    save)   want=$(conf_get bat_cpb 0) ;;
    *)      want=$(conf_get ac_cpb 1) ;;
  esac
  case "$want" in 0|1) ;; *) return 0 ;; esac
  if [ "$prof" = normal ] && [ "$want" = 1 ]; then
    cpu_cpb_restore
    return 0
  fi
  prev=$(cat "$STATE_DIR/cpu_cpb.profile" 2>/dev/null || true)
  [ "$prev" = "$prof $want" ] && return 0
  prev_val="${prev#* }"
  if [ -n "$prev" ] && [ "$prev_val" = "$want" ]; then
    printf '%s %s\n' "$prof" "$want" > "$STATE_DIR/cpu_cpb.profile"
    return 0
  fi
  if "$AMD_CPU_PM" cpb "$want" >/dev/null 2>&1; then
    printf '%s %s\n' "$prof" "$want" > "$STATE_DIR/cpu_cpb.profile"
    say "cpu-pm: AMD CPB=$want (profile=$prof)"
  fi
}

cpu_stapm_read_hw_mw() {
  _line=$("$AMD_CPU_PM" stapm 2>/dev/null || true)
  # On Phoenix PM Table 0x004C0007, 0x000 (stapm_lim_mw) slews with STT skin temp,
  # while 0x008 (fast_lim_mw) stays static (60000 Balanced / 65000 Turbo / 35000 Quiet).
  # Preserve Fn+K Quiet (stapm_lim_mw <= 20000); otherwise save fast_lim_mw to avoid STT drift.
  _mw=$(printf '%s\n' "$_line" | awk '{
    s=""; f=""
    for (i = 1; i <= NF; i++) {
      split($i, a, "=")
      if (a[1] == "stapm_lim_mw") s = a[2]
      else if (a[1] == "fast_lim_mw") f = a[2]
    }
    if (s ~ /^[0-9]+$/ && s >= 5000 && s <= 20000) print s
    else if (f ~ /^[0-9]+$/ && f >= 5000) print f
    else if (s ~ /^[0-9]+$/ && s >= 5000) print s
  }')
  case "$_mw" in
    ''|*[!0-9]*) echo "" ;;
    *)
      if [ "$_mw" -gt 65000 ]; then
        echo 65000
      elif [ "$_mw" -lt 5000 ]; then
        echo ""
      else
        echo "$_mw"
      fi
      ;;
  esac
}

cpu_stapm_restore() {
  [ -f "$STATE_DIR/cpu_stapm.profile" ] || return 0
  orig=$(cat "$STATE_DIR/saved.stapm_mw" 2>/dev/null || true)
  rm -f "$STATE_DIR/cpu_stapm.profile" "$STATE_DIR/saved.stapm_mw"
  [ -x "$AMD_CPU_PM" ] || return 0
  case "$orig" in ''|*[!0-9]*) orig=50000 ;; esac
  [ "$orig" -lt 5000 ] && orig=5000
  [ "$orig" -gt 65000 ] && orig=65000
  "$AMD_CPU_PM" stapm "$orig" >/dev/null 2>&1 && say "cpu-pm: restored SMU STAPM/Fast/Slow=${orig}mW" || true
}

cpu_stapm_apply() {
  # $1 = profile (save | dark | normal)
  [ "$(conf_get cpu_stapm 0)" = 1 ] || return 0
  [ -x "$AMD_CPU_PM" ] || return 0
  prof="$1"
  case "$prof" in
    dark)   want=$(conf_get dark_stapm_mw 12000) ;;
    save)   want=$(conf_get bat_stapm_mw 15000) ;;
    *)      want=$(conf_get ac_stapm_mw 0) ;;
  esac
  case "$want" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$prof" = normal ] && [ "$want" = 0 ]; then
    cpu_stapm_restore
    return 0
  fi
  if [ "$want" -lt 5000 ] || [ "$want" -gt 65000 ]; then
    say "cpu-pm: ignoring out-of-range STAPM target ${want}mW (profile=$prof, valid 5000..65000)"
    return 0
  fi
  saved=""
  if [ -f "$STATE_DIR/saved.stapm_mw" ]; then
    saved=$(cat "$STATE_DIR/saved.stapm_mw" 2>/dev/null || true)
  else
    saved=$(cpu_stapm_read_hw_mw)
    [ -n "$saved" ] || saved=50000
  fi
  case "$saved" in ''|*[!0-9]*) saved=50000 ;; esac
  target="$want"
  # In Save/Dark mode, never raise above an already-lower hardware/Fn+K Quiet limit
  if [ "$prof" != normal ] && [ "$target" -gt "$saved" ]; then
    target="$saved"
  fi
  prev=$(cat "$STATE_DIR/cpu_stapm.profile" 2>/dev/null || true)
  [ "$prev" = "$prof $target" ] && return 0
  prev_mw="${prev#* }"
  if [ -n "$prev" ] && [ "$prev_mw" = "$target" ]; then
    printf '%s %s\n' "$prof" "$target" > "$STATE_DIR/cpu_stapm.profile"
    return 0
  fi
  if "$AMD_CPU_PM" stapm "$target" >/dev/null 2>&1; then
    [ -f "$STATE_DIR/saved.stapm_mw" ] || printf '%s\n' "$saved" > "$STATE_DIR/saved.stapm_mw"
    printf '%s %s\n' "$prof" "$target" > "$STATE_DIR/cpu_stapm.profile"
    say "cpu-pm: SMU STAPM/Fast/Slow=${target}mW (profile=$prof, saved=${saved}mW)"
  fi
}

profile_is_non_normal() {
  [ -f "$1" ] || return 1
  case "$(cat "$1" 2>/dev/null || true)" in
    normal|'normal '*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---- State transitions ----
applied_save_any() {
  [ -f "$STATE_DIR/saved.hz" ] || [ -f "$STATE_DIR/deferred.pids" ] || [ -f "$STATE_DIR/awdl.down" ] \
    || [ -f "$STATE_DIR/gpu_smu.profile" ] || [ -f "$STATE_DIR/saved.vbl_staged" ] \
    || [ -f "$STATE_DIR/saved.wait_spin_us" ] \
    || [ -f "$STATE_DIR/cpu_epp.profile" ] || [ -f "$STATE_DIR/cpu_cppc_cap.pid" ] \
    || profile_is_non_normal "$STATE_DIR/cpu_cpb.profile" \
    || profile_is_non_normal "$STATE_DIR/cpu_stapm.profile"
}

applied_any() {
  applied_save_any || [ -f "$STATE_DIR/saved.gpu_cg" ] || [ -f "$STATE_DIR/gpu_cg.kernel" ] \
    || [ -f "$STATE_DIR/gpu_gfxoff.profile" ] || [ -f "$STATE_DIR/gpu_ip_pg.on" ] \
    || [ -f "$STATE_DIR/dcn_lp.on" ] || [ -f "$STATE_DIR/dcn_pg.on" ] \
    || [ -f "$STATE_DIR/drr.profile" ] || [ -f "$STATE_DIR/cpu_cc6.on" ] \
    || [ -f "$STATE_DIR/cpu_cpb.profile" ] || [ -f "$STATE_DIR/cpu_stapm.profile" ]
}

apply_save() {
  acquire_lock || return 0
  # Lift dark CPPC/EPP/CPB/STAPM throttle first so wake transitions (dark -> save) run at full Save speed
  cpu_cc6_apply
  cpu_cpb_apply save
  cpu_stapm_apply save
  cpu_epp_apply save
  cpu_cppc_cap_apply save
  gpu_cg_apply
  gpu_ip_pg_apply
  gpu_gfxoff_apply save
  dcn_lp_apply
  drr_apply save
  gpu_smu_apply save
  vbl_apply
  wait_spin_apply save
  rate_apply
  defer_apply
  awdl_apply
  set_state save
  release_lock
}

apply_dark() {
  acquire_lock || return 0
  gpu_cg_apply
  gpu_ip_pg_apply
  gpu_gfxoff_apply dark
  dcn_lp_apply
  drr_apply dark
  gpu_smu_apply dark
  vbl_apply
  wait_spin_apply dark
  src=$(power_source)
  lpm=$(lpm_state)
  if [ "$src" = battery ] || [ "$lpm" = 1 ]; then
    defer_apply
    awdl_apply
  fi
  # Apply tight dark CPU throttles last so the shell commands above do not crawl at 1.1 GHz
  cpu_cc6_apply
  cpu_epp_apply dark
  cpu_cppc_cap_apply dark
  cpu_cpb_apply dark
  cpu_stapm_apply dark
  set_state dark
  release_lock
}

restore_normal() {
  acquire_lock || return 0
  gpu_smu_restore
  cpu_cppc_cap_restore
  cpu_cpb_apply normal
  [ "$(conf_get cpu_cpb 0)" = 1 ] || cpu_cpb_restore
  cpu_stapm_apply normal
  [ "$(conf_get cpu_stapm 0)" = 1 ] || cpu_stapm_restore
  cpu_epp_restore
  vbl_restore
  wait_spin_apply normal
  rate_restore
  defer_restore
  awdl_restore
  audiomxd_resume
  gpu_gfxoff_apply normal
  dcn_lp_apply
  drr_apply normal
  set_state normal
  release_lock
}

restore_all() {
  acquire_lock || return 0
  gpu_smu_restore
  cpu_cppc_cap_restore
  cpu_cpb_restore
  cpu_stapm_restore
  cpu_epp_restore
  cpu_cc6_restore
  vbl_restore
  wait_spin_restore
  drr_restore
  dcn_pg_restore
  rate_restore
  defer_restore
  awdl_restore
  audiomxd_resume
  gpu_gfxoff_restore
  gpu_cg_restore
  rm -f "$STATE_DIR/gpu_ip_pg.on" "$STATE_DIR/dcn_lp.on"
  set_state normal
  release_lock
}

want_mode() {
  [ -e "$STATE_DIR/off" ] && { echo off; return 0; }
  if [ "$(conf_get dark_smu 1)" = 1 ] && [ "$(display_status)" = 0 ]; then
    echo dark
    return 0
  fi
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

wait_min_up() {
  up=$(uptime_s)
  if [ "$up" -lt "$MIN_UP" ]; then
    sleep $((MIN_UP - up))
  fi
}

always_on_pending() {
  _mode="${1:-$(want_mode)}"
  [ "$_mode" = off ] && return 1
  if [ "$(conf_get gpu_cg 1)" = 1 ] && [ ! -f "$STATE_DIR/saved.gpu_cg" ] && [ ! -f "$STATE_DIR/gpu_cg.kernel" ]; then
    return 0
  fi
  if [ "$(conf_get gpu_ip_pg 1)" = 1 ] && [ ! -f "$STATE_DIR/gpu_ip_pg.on" ]; then
    return 0
  fi
  if [ "$(conf_get gpu_gfxoff 0)" = 1 ] && [ ! -f "$STATE_DIR/gpu_gfxoff.profile" ]; then
    if [ "$_mode" != normal ] || [ "$(conf_get ac_gfxoff 1)" = 1 ]; then
      return 0
    fi
  fi
  if [ "$(conf_get dcn_lp 1)" = 1 ] && [ ! -f "$STATE_DIR/dcn_lp.on" ]; then
    return 0
  fi
  if [ "$(conf_get dcn_lp 1)" = 1 ] && [ "$(conf_get dcn_pg 1)" = 1 ] && [ ! -f "$STATE_DIR/dcn_pg.on" ]; then
    return 0
  fi
  if [ "$(conf_get drr 1)" = 1 ] && [ ! -f "$STATE_DIR/drr.profile" ]; then
    return 0
  fi
  if [ "$(conf_get cpu_cc6 1)" = 1 ] && [ ! -f "$STATE_DIR/cpu_cc6.on" ]; then
    return 0
  fi
  if [ "$(conf_get cpu_cpb 0)" = 1 ] && [ "$_mode" = normal ] && [ "$(conf_get ac_cpb 1)" = 0 ] && [ ! -f "$STATE_DIR/cpu_cpb.profile" ]; then
    return 0
  fi
  if [ "$(conf_get cpu_stapm 0)" = 1 ] && [ "$_mode" = normal ] && [ "$(conf_get ac_stapm_mw 0)" != 0 ] && [ ! -f "$STATE_DIR/cpu_stapm.profile" ]; then
    return 0
  fi
  return 1
}

apply_always_on() {
  # $1 = profile (normal | save | dark)
  _prof="$1"
  gpu_cg_apply
  gpu_ip_pg_apply
  gpu_gfxoff_apply "$_prof"
  dcn_lp_apply
  drr_apply "$_prof"
  cpu_cc6_apply
  if [ "$_prof" = normal ]; then
    cpu_cpb_apply normal
    cpu_stapm_apply normal
  fi
}

start_boot_retry_if_needed() {
  [ "${BOOT_RETRY_MAX:-0}" -gt 0 ] 2>/dev/null || return 0
  always_on_pending || return 0
  # Bounded one-shot startup retry for AC/boot races when bringup5.sh finishes after MIN_UP.
  # Exits immediately once applied (0 steady-state polling).
  (
    trap - EXIT HUP INT TERM
    _n=0
    while [ "$_n" -lt "$BOOT_RETRY_MAX" ]; do
      sleep "$BOOT_RETRY_INTERVAL"
      [ -e "$STATE_DIR/off" ] && exit 0
      _m=$(want_mode)
      always_on_pending "$_m" || exit 0
      case "$_m" in
        normal|save|dark)
          if acquire_lock; then
            apply_always_on "$_m"
            release_lock
          fi
          ;;
      esac
      always_on_pending "$(want_mode)" || exit 0
      _n=$((_n + 1))
    done
  ) </dev/null >/dev/null 2>&1 3<&- &
  retry_pid=$!
}

hibernate_count() {
  _hc=$(sysctl -n kern.hibernatecount 2>/dev/null || true)
  case "$_hc" in ''|*[!0-9]*) echo 0 ;; *) echo "$_hc" ;; esac
}

wait_gpu_awake() {
  _i=0
  while [ "$_i" -lt 25 ]; do
    _pm=$(sysctl -n debug.phx_pm_state 2>/dev/null || true)
    case "$_pm" in
      0) _i=$((_i + 1)); sleep 0.2 2>/dev/null || sleep 1 ;;
      *) return 0 ;;
    esac
  done
  return 0
}

resync_after_hibernate() {
  _cur_hc=$(hibernate_count)
  if [ ! -f "$STATE_DIR/hibernate.count" ]; then
    printf '%s\n' "$_cur_hc" > "$STATE_DIR/hibernate.count"
    return 1
  fi
  _prev_hc=$(cat "$STATE_DIR/hibernate.count" 2>/dev/null || echo 0)
  case "$_prev_hc" in ''|*[!0-9]*) _prev_hc=0 ;; esac
  [ "$_cur_hc" -gt "$_prev_hc" ] || return 1
  printf '%s\n' "$_cur_hc" > "$STATE_DIR/hibernate.count"
  # Wait for PhxBringup/PhxAMDFB kernel S4 rebuild to settle before touching VBIOSSMC/SMU
  wait_gpu_awake
  if acquire_lock; then
    # PhxBringup b44 restores CGPG, ip_cg, GFXOFF, and SMU 0x30/0x25/0x1B/0x1E/0x1D;
    # PhxAMDFB restores DSC120, dcn_pg, MSA ignore, DRR, Zero-Copy, and VBIOSSMC 0x07/0x15.
    # Clear caches for hardware registers NOT restored by nullarc after S4 power-off:
    #   - AMDRyzenCPUPowerManagement CC6 / EPP / CPPC cap / CPB / SMU STAPM (BIOS/EC resets on cold wake)
    #   - VBIOSSMC 0x08 (DeepSleep=100) via dcn_lp.on
    rm -f "$STATE_DIR/cpu_cc6.on" "$STATE_DIR/cpu_epp.profile" "$STATE_DIR/cpu_cpb.profile" \
          "$STATE_DIR/cpu_stapm.profile" "$STATE_DIR/saved.stapm_mw" "$STATE_DIR/dcn_lp.on"
    cpu_cppc_cap_restore
    release_lock
  fi
  say "s4-wake: detected kern.hibernatecount $_prev_hc -> $_cur_hc; cleared stale CPU PM & VBIOSSMC caches"
  return 0
}

evaluate() {
  # $1 = wait | nowait
  hib_woke=0
  resync_after_hibernate && hib_woke=1
  w=$(want_mode)
  prev=$(cur_state)
  case "$w" in
    off)
      if applied_any || [ "$prev" != normal ]; then
        restore_all
        say "kill switch ($STATE_DIR/off): all actions restored and saver disarmed"
      fi
      ;;
    normal)
      if applied_save_any || [ "$prev" != normal ]; then
        restore_normal
        say "normal mode (AC, LPM=0, display=1): restored full clocks & normal policy"
      fi
      if [ "$hib_woke" = 1 ] || always_on_pending normal; then
        [ "$1" = wait ] && wait_min_up
        if [ "$(want_mode)" != off ] && acquire_lock; then
          apply_always_on normal
          [ "$hib_woke" = 1 ] && cpu_epp_apply normal
          release_lock
        fi
      fi
      ;;
    save)
      if [ "$prev" = save ]; then
        apply_save
        return 0
      fi
      # Apply always-on zero-downside GPU/DCN/CPU features immediately once boot settles
      [ "$1" = wait ] && wait_min_up
      [ "$(want_mode)" = save ] || return 0
      if acquire_lock; then
        apply_always_on save
        release_lock
      fi
      # Immediate transition when waking from dark -> save; debounce only from normal -> save
      if [ "$1" = wait ] && [ "$prev" != dark ]; then
        sleep "$DEBOUNCE"
        [ "$(want_mode)" = save ] || return 0
      fi
      apply_save
      say "save mode active (source=$(power_source) lpm=$(lpm_state) display=$(display_status))"
      ;;
    dark)
      if [ "$prev" = dark ]; then
        apply_dark
        return 0
      fi
      if [ "$1" = wait ]; then
        up=$(uptime_s)
        hold="$DARK_DEBOUNCE"
        if [ "$up" -lt "$MIN_UP" ] && [ $((MIN_UP - up)) -gt "$hold" ]; then
          hold=$((MIN_UP - up))
        fi
        sleep "$hold"
        [ "$(want_mode)" = dark ] || return 0
      fi
      apply_dark
      say "dark mode active (source=$(power_source) lpm=$(lpm_state) display=0)"
      ;;
    *) : ;;
  esac
}

cleanup() {
  [ -n "$notify_pid" ] && kill "$notify_pid" 2>/dev/null || true
  [ -n "$lw_pid" ] && kill "$lw_pid" 2>/dev/null || true
  [ -n "$retry_pid" ] && kill "$retry_pid" 2>/dev/null || true
  if [ -n "$notify_dir" ]; then
    rm -f "$notify_dir/events"
    rmdir "$notify_dir" 2>/dev/null || true
  fi
  audiomxd_resume
  cpu_cppc_cap_restore
  release_lock
  return 0
}

mkdir -p "$STATE_DIR" 2>/dev/null || { echo "redmibook-battery-saver: cannot create $STATE_DIR" >&2; exit 1; }
chmod 700 "$STATE_DIR" 2>/dev/null || true

case "${1:-}" in
  '') ;;
  --status)
    if [ ! -r "$STATE_DIR" ]; then
      echo "note: $STATE_DIR is not readable (re-run with sudo for live conf/state/log)"
    fi
    echo "state=$(cur_state) source=$(power_source) lpm=$(lpm_state) display=$(display_status) hibernate_count=$(hibernate_count) kill_switch=$([ -e "$STATE_DIR/off" ] && echo on || echo off)"
    echo "conf: rate=$(conf_get rate 0) battery_hz=$(conf_get battery_hz 60) defer=$(conf_get defer 1) awdl=$(conf_get awdl 0) lw_audiomxd=$(conf_get lw_audiomxd 1) gpu_cg=$(conf_get gpu_cg 1) gpu_gfxoff=$(conf_get gpu_gfxoff 0) gpu_ip_pg=$(conf_get gpu_ip_pg 1) dcn_lp=$(conf_get dcn_lp 1) dcn_pg=$(conf_get dcn_pg 1) drr=$(conf_get drr 1) gpu_smu=$(conf_get gpu_smu 1) dark_smu=$(conf_get dark_smu 1) vbl_unstaged=$(conf_get vbl_unstaged 1) cpu_cc6=$(conf_get cpu_cc6 1) cpu_epp=$(conf_get cpu_epp 1) cpu_cppc_cap=$(conf_get cpu_cppc_cap 1) cpu_cpb=$(conf_get cpu_cpb 0) cpu_stapm=$(conf_get cpu_stapm 0)"
    echo "smu_targets: save=$(conf_get bat_gfx_mhz 400)/$(conf_get bat_fclk_mhz 400)/$(conf_get bat_soc_mhz 400) dark=$(conf_get dark_gfx_mhz 400)/$(conf_get dark_fclk_mhz 400)/$(conf_get dark_soc_mhz 400) ac=$(conf_get ac_gfx_mhz 2700)/$(conf_get ac_fclk_mhz 1600)/$(conf_get ac_soc_mhz 1200)"
    echo "cpu_thermal_targets: cpb(save=$(conf_get bat_cpb 0) dark=$(conf_get dark_cpb 0) ac=$(conf_get ac_cpb 1)) stapm_mw(save=$(conf_get bat_stapm_mw 15000) dark=$(conf_get dark_stapm_mw 12000) ac=$(conf_get ac_stapm_mw 0))"
    [ -f "$STATE_DIR/gpu_cg.kernel" ] && echo "gpu_cg_kernel=1 (debug.phx_cgpg=$(sysctl -n debug.phx_cgpg 2>/dev/null || echo ?))"
    [ -f "$STATE_DIR/saved.gpu_cg" ] && echo "gpu_cg_active=1 (orig=$(cat "$STATE_DIR/saved.gpu_cg") cur=$(phx_read_reg 0xec48 2>/dev/null || echo ?))"
    if sysctl -n debug.phx_gfxoff >/dev/null 2>&1; then
      echo "gfxoff: en=$(sysctl -n debug.phx_gfxoff) active=$(sysctl -n debug.phx_gfxoff_active) delay=$(sysctl -n debug.phx_gfxoff_delay_ms)ms entries=$(sysctl -n debug.phx_gfxoff_entries) exits=$(sysctl -n debug.phx_gfxoff_exits) wait_spin_us=$(sysctl -n debug.phx_wait_spin_us 2>/dev/null || echo ?)"
    fi
    [ -f "$STATE_DIR/gpu_ip_pg.on" ] && echo "gpu_ip_pg=[$(cat "$STATE_DIR/gpu_ip_pg.on")]"
    [ -f "$STATE_DIR/dcn_lp.on" ] && echo "dcn_lp=[$(cat "$STATE_DIR/dcn_lp.on")]"
    if sysctl -n debug.phxfb_drr >/dev/null 2>&1; then
      echo "drr: en=$(sysctl -n debug.phxfb_drr) cur=$(sysctl -n debug.phxfb_drr_cur_hz)Hz range=$(sysctl -n debug.phxfb_drr_min_hz)..$(sysctl -n debug.phxfb_drr_max_hz)Hz transitions=$(sysctl -n debug.phxfb_drr_transitions) dcn_pg=$(sysctl -n debug.phxfb_dcn_pg) slot1_idle_hz=$(sysctl -n debug.phxfb_vbl_slot1_idle_hz 2>/dev/null || echo n/a)"
    fi
    if sysctl -n debug.vi2c_amd_verified >/dev/null 2>&1; then
      echo "vi2c_amd_gate: en=$(sysctl -n debug.vi2c_amd_gate) verified=$(sysctl -n debug.vi2c_amd_verified) skips=$(sysctl -n debug.vi2c_skips) reads=$(sysctl -n debug.vi2c_reads)"
    fi
    [ -f "$STATE_DIR/gpu_smu.profile" ] && echo "gpu_smu_profile=$(cat "$STATE_DIR/gpu_smu.profile")"
    [ -f "$STATE_DIR/saved.vbl_staged" ] && echo "vbl_staged_orig=$(cat "$STATE_DIR/saved.vbl_staged") cur=$(sysctl -n debug.phxfb_vbl_staged 2>/dev/null || echo ?)"
    if [ -x "$AMD_CPU_PM" ]; then
      _cpu_st=$("$AMD_CPU_PM" status 2>/dev/null || true)
      [ -n "$_cpu_st" ] && echo "amd_cpu_pm: $_cpu_st" || echo "amd_cpu_pm: kext not loaded"
    fi
    [ -f "$STATE_DIR/cpu_cppc_cap.pid" ] && echo "cpu_cppc_cap: $(cat "$STATE_DIR/cpu_cppc_cap.pid")"
    [ -f "$STATE_DIR/cpu_cpb.profile" ] && echo "cpu_cpb_profile=$(cat "$STATE_DIR/cpu_cpb.profile")"
    [ -f "$STATE_DIR/cpu_stapm.profile" ] && echo "cpu_stapm_profile=$(cat "$STATE_DIR/cpu_stapm.profile") (saved_mw=$(cat "$STATE_DIR/saved.stapm_mw" 2>/dev/null || echo ?))"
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
  --reload)
    restore_all
    evaluate nowait
    say "manual reload: restored and re-evaluated conf"
    exit 0
    ;;
  *)
    echo "usage: redmibook-battery-saver [--status [N] | --apply | --restore | --event | --reload]" >&2
    exit 2
    ;;
esac

trap cleanup EXIT
trap 'exit 0' HUP INT TERM

if applied_any || [ "$(cur_state)" != normal ]; then
  restore_all
  say "start: restored stale state from previous run"
fi
printf '%s\n' "$(hibernate_count)" > "$STATE_DIR/hibernate.count"

ensure_default_defer_list
start_lw_guard_if_needed
say "started (pid $$): watching $SRC_NOTE, $LPM_NOTE, $DISP_NOTE, $POLICY_NOTE, and $USERACT_NOTE"

notify_dir=$(mktemp -d "${TMPDIR:-/tmp}/redmibook-saver.XXXXXXXX") || exit 1
mkfifo "$notify_dir/events" || exit 1
notifyutil -w "$SRC_NOTE" -w "$LPM_NOTE" -w "$DISP_NOTE" -w "$POLICY_NOTE" -w "$USERACT_NOTE" </dev/null > "$notify_dir/events" &
notify_pid=$!
exec 3< "$notify_dir/events"
rm -f "$notify_dir/events" && rmdir "$notify_dir" && notify_dir=""

evaluate wait
start_boot_retry_if_needed
while read -r _key _rest <&3; do
  evaluate wait
done
say "notifyutil exited; stopping (launchd will restart)"
