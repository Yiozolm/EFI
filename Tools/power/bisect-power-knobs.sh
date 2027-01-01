#!/bin/bash
# Isolated single-knob hardware stability & power bisect harness for Redmi Book Pro 15 2023.
# Verifies Track 1.1 defaults one knob at a time (CC6, GPU CGPG/GFXOFF, SMU 800/800/400 vs
# 400/400/400, combined Stage B Save, and optional Dark display-sleep/wake) with automatic
# trap-backed restoration to the user's configured policy on exit or Ctrl-C.
#
# Usage:
#   bash Tools/power/bisect-power-knobs.sh --dry-run
#   sudo bash Tools/power/bisect-power-knobs.sh [--soak 15] [--with-dark] [--stages LIST] [--no-log]
set -u

STATE_DIR="/private/var/db/redmibook-power"
CONF="$STATE_DIR/conf"
SAVER="/usr/local/libexec/redmibook-battery-saver"
AMD_CPU_PM="/usr/local/libexec/redmibook-amd-cpu-pm"
PHXCTL="/Users/Shared/gpu/phxctl/phxctl"
DIAG_DIR="/Library/Logs/DiagnosticReports"

SOAK_SEC=15
WITH_DARK=0
DRY_RUN=0
WRITE_LOG=1
STAGES_CSV=""

usage() {
  cat <<'EOF'
Usage:
  bash Tools/power/bisect-power-knobs.sh --dry-run
  sudo bash Tools/power/bisect-power-knobs.sh [options]

Options:
  --soak N        Seconds per stage (4..300, default: 15)
  --with-dark     Append the display-sleep/wake Dark-mode verification stage
  --stages LIST   Comma-separated stages to run (default:
                  baseline,cc6,gpu_cg,gpu_cg_gfxoff,smu_800,smu_400,combined)
                  Valid stages: baseline, cc6, cpb_off, stapm_15w, gpu_cg,
                                gpu_cg_gfxoff, smu_800, smu_400, combined, dark
  --dry-run       Show planned stages and checks without touching hardware
  --no-log        Do not save report to ~/Documents/bisect-power-knobs-*.log
  -h, --help      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --soak)
      shift
      [[ $# -gt 0 && "$1" =~ ^[0-9]+$ && "$1" -ge 4 && "$1" -le 300 ]] || {
        echo "bisect: --soak requires an integer in 4..300" >&2
        exit 2
      }
      SOAK_SEC="$1"
      ;;
    --stages)
      shift
      [[ $# -gt 0 && -n "$1" ]] || { echo "bisect: --stages requires a comma-separated list" >&2; exit 2; }
      STAGES_CSV="$1"
      ;;
    --with-dark) WITH_DARK=1 ;;
    --dry-run)   DRY_RUN=1 ;;
    --no-log)    WRITE_LOG=0 ;;
    -h|--help)   usage; exit 0 ;;
    *)           echo "bisect: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [[ -z "$STAGES_CSV" ]]; then
  STAGES_CSV="baseline,cc6,gpu_cg,gpu_cg_gfxoff,smu_800,smu_400,combined"
fi
if [[ "$WITH_DARK" -eq 1 && ",$STAGES_CSV," != *",dark,"* ]]; then
  STAGES_CSV="${STAGES_CSV},dark"
fi

IFS=',' read -r -a STAGES <<< "$STAGES_CSV"
for st in "${STAGES[@]}"; do
  case "$st" in
    baseline|cc6|cpb_off|stapm_15w|gpu_cg|gpu_cg_gfxoff|smu_800|smu_400|combined|dark) ;;
    *) echo "bisect: invalid stage '$st'" >&2; exit 2 ;;
  esac
done

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "=== Dry-run: Track 1.1 single-knob bisect plan ==="
  echo "Soak per stage: ${SOAK_SEC}s"
  echo "Stages: ${STAGES[*]}"
  echo "Safety protocol:"
  echo "  1. Disarm LaunchDaemon via $STATE_DIR/off (recording prior state) + --restore"
  echo "  2. Force neutral baseline (cc6=0, phx_cgpg=0, phx_gfxoff=0, drr=0, SMU 2700/1600/1200)"
  echo "  3. Enable ONE knob per stage, soak + active wake poke, check WindowServer PID / phx_hang_kills / crash reports / SMU OK / power"
  echo "  4. Reset back to neutral after each stage"
  echo "  5. EXIT trap restores AC clocks, removes temporary kill switch, and reloads daemon policy"
  exit 0
fi

if [[ "$EUID" -ne 0 ]]; then
  echo "bisect: run with sudo (or use --dry-run to preview)" >&2
  exit 1
fi

for bin in "$SAVER" "$AMD_CPU_PM" "$PHXCTL"; do
  if [[ ! -x "$bin" ]]; then
    echo "bisect: required executable not found: $bin" >&2
    exit 1
  fi
done

REAL_USER="${SUDO_USER:-${USER:-$(stat -f %Su /dev/console 2>/dev/null || echo root)}}"
REAL_HOME=$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
[[ -n "$REAL_HOME" ]] || REAL_HOME="${HOME:-/tmp}"

LOG_FILE=""
if [[ "$WRITE_LOG" -eq 1 && -d "$REAL_HOME/Documents" ]]; then
  LOG_FILE="$REAL_HOME/Documents/bisect-power-knobs-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee "$LOG_FILE") 2>&1
fi

HAD_OFF=0
[[ -e "$STATE_DIR/off" ]] && HAD_OFF=1
CAP_PID=""
ORIG_STAPM_MW=""
TOUCHED_STAPM=0
SUMMARY_ROWS=()
FAIL_COUNT=0
CLEANED_UP=0

sysctl_get() {
  sysctl -n "$1" 2>/dev/null || echo "na"
}

sysctl_set() {
  sysctl -w "$1=$2" >/dev/null 2>&1 || true
}

smu_set() {
  "$PHXCTL" smu "$1" "$2" 2>/dev/null | grep -q 'resp 0x01 (OK)'
}

smu_get_mhz() {
  local op="$1" line hex
  line=$("$PHXCTL" smu "$op" 0 2>/dev/null | tail -n 1 || true)
  if [[ "$line" == *"resp 0x01 (OK)"* ]]; then
    hex=$(printf '%s\n' "$line" | sed -n 's/.*out \(0x[0-9a-fA-F]*\).*/\1/p')
    if [[ -n "$hex" ]]; then
      printf '%d\n' "$((hex))"
      return 0
    fi
  fi
  echo "err"
  return 1
}

read_reg_hex() {
  "$PHXCTL" regs "$1" 2>/dev/null | awk -F': ' '/0x[0-9a-fA-F]+:/ { print $2; exit }'
}

windowserver_pid() {
  pgrep -x WindowServer 2>/dev/null | head -n 1 || echo "none"
}

count_diag_crashes() {
  find "$DIAG_DIR" -maxdepth 1 \( -name 'WindowServer*.ips' -o -name 'WindowServer*.spin' -o -name '*.panic' \) 2>/dev/null | wc -l | tr -dc '0-9'
}

cpu_pm_field() {
  local line="$1" key="$2"
  printf '%s\n' "$line" | awk -v k="$key" '{
    for (i = 1; i <= NF; i++) {
      split($i, a, "=")
      if (a[1] == k) { print a[2]; exit }
    }
  }'
}

read_batt_watts() {
  local raw
  raw=$(ioreg -r -c AppleSmartBattery -d 1 2>/dev/null || true)
  [[ -n "$raw" ]] || { echo "na"; return 0; }
  python3 -I - <<'PY' "$raw"
import re, sys
txt = sys.argv[1]
def grab(k):
    m = re.search(rf'"{k}"\s*=\s*(-?\d+|Yes|No)', txt)
    return m.group(1) if m else None
ext = grab("ExternalConnected")
mv = grab("Voltage")
ma = grab("InstantAmperage") or grab("Amperage")
if ext == "Yes":
    print("AC")
elif mv and ma:
    v = int(mv) / 1000.0
    a = int(ma)
    if a > (1 << 62):
        a -= (1 << 64)
    print(f"{v * (a / 1000.0):+.2f}W")
else:
    print("na")
PY
}

stop_cap_helper() {
  if [[ -n "$CAP_PID" ]]; then
    kill "$CAP_PID" 2>/dev/null || true
    wait "$CAP_PID" 2>/dev/null || true
    CAP_PID=""
  fi
}

reset_neutral() {
  stop_cap_helper
  "$AMD_CPU_PM" c6 0 >/dev/null 2>&1 || true
  "$AMD_CPU_PM" cpb 1 >/dev/null 2>&1 || true
  if [[ "$TOUCHED_STAPM" -eq 1 && "$ORIG_STAPM_MW" =~ ^[0-9]+$ && "$ORIG_STAPM_MW" -ge 5000 && "$ORIG_STAPM_MW" -le 65000 ]]; then
    "$AMD_CPU_PM" stapm "$ORIG_STAPM_MW" >/dev/null 2>&1 || true
  fi
  "$AMD_CPU_PM" epp 0 >/dev/null 2>&1 || true
  sysctl_set debug.phx_gfxoff 0
  sysctl_set debug.phx_cgpg 0
  sysctl_set debug.phxfb_drr 0
  sysctl_set debug.phxfb_vbl_staged 1
  smu_set 0x1b 2700 || true
  smu_set 0x1e 1600 || true
  smu_set 0x1d 1200 || true
}

reload_daemon() {
  if "$SAVER" --reload >/dev/null 2>&1; then
    return 0
  fi
  "$SAVER" --restore >/dev/null 2>&1 || true
  "$SAVER" --event >/dev/null 2>&1 || true
}

cleanup() {
  [[ "$CLEANED_UP" -eq 1 ]] && return 0
  CLEANED_UP=1
  echo ""
  echo "=== Cleanup & restore ==="
  reset_neutral
  if [[ "$HAD_OFF" -eq 0 ]]; then
    rm -f "$STATE_DIR/off"
    reload_daemon
    echo "Restored daemon policy ($STATE_DIR/off removed)."
  else
    echo "Kept pre-existing kill switch ($STATE_DIR/off) in place."
  fi
  if [[ -n "$LOG_FILE" ]]; then
    chown "$REAL_USER" "$LOG_FILE" 2>/dev/null || true
    echo "Saved bisect log to: $LOG_FILE"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

light_poke() {
  # Brief CPU + IOKit wake burst to verify clean exit from CC6 / CGPG / GFXOFF / low FCLK
  python3 -I - <<'PY' >/dev/null 2>&1 || true
s = 0
for i in range(400000):
    s += (i * 3) ^ (i >> 1)
PY
  ioreg -r -c PhxBringup -d 1 >/dev/null 2>&1 || true
}

sample_and_record() {
  local stage="$1" desc="$2" check_cmd="$3"
  local ws_before kills_before diag_before go_ent_before go_ex_before
  local ws_after kills_after diag_after go_ent_after go_ex_after
  local settle idle_wait w_sum=0 w_cnt=0 i st pw pt cc6 cpb epp lim batt_w
  local gfx_mhz fclk_mhz reg_ec48 cgpg_cur go_cur notes="" status="PASS"

  ws_before=$(windowserver_pid)
  kills_before=$(sysctl_get debug.phx_hang_kills)
  diag_before=$(count_diag_crashes)
  go_ent_before=$(sysctl_get debug.phx_gfxoff_entries)
  go_ex_before=$(sysctl_get debug.phx_gfxoff_exits)

  # Let clocks/idle timers settle, sample 3x idle package power without touching GPU MMIO
  settle=$((SOAK_SEC / 3))
  [[ "$settle" -lt 2 ]] && settle=2
  sleep "$settle"

  for i in 1 2 3; do
    st=$("$AMD_CPU_PM" status 2>/dev/null || true)
    pw=$(cpu_pm_field "$st" pkg_power_w)
    if [[ "$pw" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      w_sum=$(awk -v a="$w_sum" -v b="$pw" 'BEGIN { printf "%.3f", a + b }')
      w_cnt=$((w_cnt + 1))
    fi
    [[ "$i" -lt 3 ]] && sleep 2
  done
  batt_w=$(read_batt_watts)

  # Active wake poke + short post-poke settle
  light_poke
  idle_wait=$((SOAK_SEC - settle - 4))
  [[ "$idle_wait" -lt 2 ]] && idle_wait=2
  sleep "$idle_wait"

  st=$("$AMD_CPU_PM" status 2>/dev/null || true)
  pt=$(cpu_pm_field "$st" pkg_temp_c)
  cc6=$(cpu_pm_field "$st" cc6_on)
  cpb=$(cpu_pm_field "$st" cpb_on)
  epp=$(cpu_pm_field "$st" epp)
  lim=$(cpu_pm_field "$st" cppc_lim)
  cgpg_cur=$(sysctl_get debug.phx_cgpg)
  go_cur=$(sysctl_get debug.phx_gfxoff)
  go_ent_after=$(sysctl_get debug.phx_gfxoff_entries)
  go_ex_after=$(sysctl_get debug.phx_gfxoff_exits)

  # SMU responsiveness check (0x17=GetGfxclkFrequency, 0x18=GetFclkFrequency; also verifies GFXOFF wake)
  gfx_mhz=$(smu_get_mhz 0x17 || echo "err")
  fclk_mhz=$(smu_get_mhz 0x18 || echo "err")
  reg_ec48=$(read_reg_hex 0xec48 || echo "err")

  ws_after=$(windowserver_pid)
  kills_after=$(sysctl_get debug.phx_hang_kills)
  diag_after=$(count_diag_crashes)

  if [[ "$w_cnt" -gt 0 ]]; then
    pw=$(awk -v s="$w_sum" -v c="$w_cnt" 'BEGIN { printf "%.2fW", s / c }')
  else
    pw="na"
  fi

  local go_delta="0"
  if [[ "$go_ent_before" =~ ^[0-9]+$ && "$go_ent_after" =~ ^[0-9]+$ ]]; then
    go_delta=$((go_ent_after - go_ent_before))
  fi

  if [[ "$ws_before" != "$ws_after" || "$ws_after" == "none" ]]; then
    status="FAIL"
    notes="${notes} WS_PID(${ws_before}->${ws_after})"
  fi
  if [[ "$kills_before" =~ ^[0-9]+$ && "$kills_after" =~ ^[0-9]+$ && "$kills_after" -gt "$kills_before" ]]; then
    status="FAIL"
    notes="${notes} HANG_KILLS(${kills_before}->${kills_after})"
  fi
  if [[ "$diag_after" -gt "$diag_before" ]]; then
    status="FAIL"
    notes="${notes} NEW_CRASH(${diag_before}->${diag_after})"
  fi
  if [[ "$gfx_mhz" == "err" || "$fclk_mhz" == "err" ]]; then
    status="FAIL"
    notes="${notes} SMU_ERR(gfx=${gfx_mhz},fclk=${fclk_mhz})"
  fi
  if [[ "$reg_ec48" == "0xffffffff" || "$reg_ec48" == "0xFFFFFFFF" || "$reg_ec48" == "err" ]]; then
    status="FAIL"
    notes="${notes} MMIO_ERR($reg_ec48)"
  fi

  if [[ -n "$check_cmd" ]]; then
    local chk_err
    if ! chk_err=$(eval "$check_cmd" 2>&1); then
      status="FAIL"
      notes="${notes} ${chk_err:-CHECK_FAIL}"
    fi
  fi

  [[ "$status" == "FAIL" ]] && FAIL_COUNT=$((FAIL_COUNT + 1))

  printf '[%s] %-14s | pkg=%-7s batt=%-8s temp=%-5sC | cc6=%s cgpg=%s gfxoff=%s(+%s) gfx/fclk=%s/%sMHz | 0xec48=%s%s\n' \
    "$status" "$stage" "$pw" "$batt_w" "${pt:-na}" "${cc6:-?}" "$cgpg_cur" "$go_cur" "$go_delta" "$gfx_mhz" "$fclk_mhz" "$reg_ec48" "$notes"

  SUMMARY_ROWS+=("| $stage | $desc | $pw | $batt_w | ${pt:-na}°C | cc6=${cc6:-?} cgpg=$cgpg_cur go=$go_cur(+$go_delta) gfx/fclk=${gfx_mhz}/${fclk_mhz}MHz | **$status**${notes} |")
}

echo "================================================================"
echo "== Track 1.1 Single-Knob Power Defaults Bisect"
echo "================================================================"
echo "Date:     $(date '+%Y-%m-%d %H:%M:%S %z')"
echo "Source:   $(pmset -g batt | head -n 1)"
echo "Soak:     ${SOAK_SEC}s/stage"
echo "Stages:   ${STAGES[*]}"
echo "PhxBuild: $(ioreg -r -c PhxBringup -d 1 2>/dev/null | sed -n 's/.*"phx-build" = \([0-9]*\).*/\1/p' | head -n 1)"
echo ""
echo "--- Current daemon status (before bisect) ---"
"$SAVER" --status 10 2>&1 || true
if [[ -f "$CONF" ]]; then
  echo "--- Live $CONF ---"
  grep -v '^[[:space:]]*#' "$CONF" | grep -v '^[[:space:]]*$' || true
fi
echo ""

# Disarm daemon and start from neutral hardware baseline
touch "$STATE_DIR/off"
"$SAVER" --restore >/dev/null 2>&1 || true
reset_neutral
sleep 2

for st in "${STAGES[@]}"; do
  echo ""
  echo "--- Stage: $st ---"
  case "$st" in
    baseline)
      reset_neutral
      sample_and_record "baseline" "All knobs OFF (2700/1600/1200)" \
        '[[ "$cc6" == "0" && "$cgpg_cur" == "0" && "$go_cur" == "0" ]] || { echo "EXPECT(cc6=0,cgpg=0,go=0)"; false; }'
      ;;
    cc6)
      reset_neutral
      "$AMD_CPU_PM" c6 1 >/dev/null 2>&1 || true
      sample_and_record "cc6" "ONLY cpu_cc6=1" \
        '[[ "$cc6" == "1" && "$cgpg_cur" == "0" && "$go_cur" == "0" ]] || { echo "EXPECT(cc6=1,cgpg=0,go=0)"; false; }'
      reset_neutral
      ;;
    cpb_off)
      reset_neutral
      "$AMD_CPU_PM" cpb 0 >/dev/null 2>&1 || true
      sample_and_record "cpb_off" "ONLY cpu_cpb=0 (boost OFF, <=3.8 GHz base)" \
        '[[ "$cpb" == "0" && "$cc6" == "0" && "$cgpg_cur" == "0" && "$go_cur" == "0" ]] || { echo "EXPECT(cpb=0,cc6=0,cgpg=0,go=0)"; false; }'
      reset_neutral
      ;;
    stapm_15w)
      reset_neutral
      if [[ -z "$ORIG_STAPM_MW" ]]; then
        _st_line=$("$AMD_CPU_PM" stapm 2>/dev/null || true)
        _st_s=$(cpu_pm_field "$_st_line" stapm_lim_mw)
        _st_f=$(cpu_pm_field "$_st_line" fast_lim_mw)
        if [[ "$_st_s" =~ ^[0-9]+$ && "$_st_s" -ge 5000 && "$_st_s" -le 20000 ]]; then
          ORIG_STAPM_MW="$_st_s"
        elif [[ "$_st_f" =~ ^[0-9]+$ && "$_st_f" -ge 5000 && "$_st_f" -le 65000 ]]; then
          ORIG_STAPM_MW="$_st_f"
        elif [[ "$_st_s" =~ ^[0-9]+$ && "$_st_s" -ge 5000 && "$_st_s" -le 65000 ]]; then
          ORIG_STAPM_MW="$_st_s"
        else
          ORIG_STAPM_MW=50000
        fi
      fi
      ok=1
      "$AMD_CPU_PM" stapm 15000 >/dev/null 2>&1 && TOUCHED_STAPM=1 || ok=0
      # Phoenix PM Table 0x000 (stapm_lim_mw) slews gradually over the STAPM time constant,
      # whereas 0x008 (fast_lim_mw) & 0x010 (slow_lim_mw) snap immediately to 15000 mW.
      sample_and_record "stapm_15w" "ONLY SMU STAPM/Fast/Slow = 15000 mW" \
        '_sl=$("$AMD_CPU_PM" stapm 2>/dev/null || true); _fmw=$(cpu_pm_field "$_sl" fast_lim_mw); _smw=$(cpu_pm_field "$_sl" slow_lim_mw); _dmw=$(cpu_pm_field "$_sl" driver_set_mw); [[ "$ok" == "1" && "$_dmw" == "15000" && "$_fmw" =~ ^[0-9]+$ && "$_fmw" -le 15500 && "$_smw" =~ ^[0-9]+$ && "$_smw" -le 15500 ]] || { echo "EXPECT(stapm_ok=1,drv=15000,fast/slow<=15500,got=drv:${_dmw:-?}/fast:${_fmw:-?}/slow:${_smw:-?})"; false; }'
      reset_neutral
      ;;
    gpu_cg)
      reset_neutral
      sysctl_set debug.phx_cgpg 1
      sample_and_record "gpu_cg" "ONLY gpu_cg=1 (kernel phx_cgpg)" \
        '[[ "$cc6" == "0" && "$cgpg_cur" == "1" && "$go_cur" == "0" ]] || { echo "EXPECT(cc6=0,cgpg=1,go=0)"; false; }'
      reset_neutral
      ;;
    gpu_cg_gfxoff)
      reset_neutral
      sysctl_set debug.phx_cgpg 1
      sysctl_set debug.phx_gfxoff_delay_ms 50
      sysctl_set debug.phx_gfxoff 1
      sample_and_record "gpu_cg_gfxoff" "gpu_cg=1 + gpu_gfxoff=1 (50ms)" \
        '[[ "$cc6" == "0" && "$cgpg_cur" == "1" && "$go_cur" == "1" && "$go_delta" -gt 0 ]] || { echo "EXPECT(cgpg=1,go=1,entries>0)"; false; }'
      reset_neutral
      ;;
    smu_800)
      reset_neutral
      ok=1
      smu_set 0x1b 800 || ok=0
      smu_set 0x1e 800 || ok=0
      smu_set 0x1d 400 || ok=0
      sample_and_record "smu_800" "ONLY SMU 800/800/400 MHz" \
        '[[ "$ok" == "1" && "$cc6" == "0" && "$cgpg_cur" == "0" && "$go_cur" == "0" && "$gfx_mhz" =~ ^[0-9]+$ && "$gfx_mhz" -le 850 && "$fclk_mhz" =~ ^[0-9]+$ && "$fclk_mhz" -le 850 ]] || { echo "EXPECT(smu_ok=1,gfx<=850,fclk<=850)"; false; }'
      reset_neutral
      ;;
    smu_400)
      reset_neutral
      ok=1
      smu_set 0x1b 400 || ok=0
      smu_set 0x1e 400 || ok=0
      smu_set 0x1d 400 || ok=0
      # Phoenix SMU 13.0.4 accepts SetSoftMaxGfxClk(400) with OK and clamps live GFXCLK to its 800 MHz DPM0 floor,
      # while FCLK soft-max drops to 400 MHz.
      sample_and_record "smu_400" "ONLY SMU 400/400/400 MHz (GFX DPM0=800, FCLK=400)" \
        '[[ "$ok" == "1" && "$cc6" == "0" && "$cgpg_cur" == "0" && "$go_cur" == "0" && "$gfx_mhz" =~ ^[0-9]+$ && "$gfx_mhz" -le 850 && "$fclk_mhz" =~ ^[0-9]+$ && "$fclk_mhz" -le 450 ]] || { echo "EXPECT(smu_ok=1,gfx<=850,fclk<=450)"; false; }'
      reset_neutral
      ;;
    combined)
      reset_neutral
      "$AMD_CPU_PM" c6 1 >/dev/null 2>&1 || true
      "$AMD_CPU_PM" epp 240 >/dev/null 2>&1 || true
      "$AMD_CPU_PM" cap 16 75 </dev/null >/dev/null 2>&1 &
      CAP_PID=$!
      sleep 0.2
      sysctl_set debug.phx_cgpg 1
      sysctl_set debug.phx_gfxoff_delay_ms 50
      sysctl_set debug.phx_gfxoff 1
      sysctl_set debug.phxfb_drr 1
      sysctl_set debug.phxfb_dcn_pg 1
      sysctl_set debug.phxfb_vbl_staged 0
      ok=1
      smu_set 0x1b 400 || ok=0
      smu_set 0x1e 400 || ok=0
      smu_set 0x1d 400 || ok=0
      sample_and_record "combined" "Full Stage B Save (400/400/400+CC6+CGPG+GFXOFF+DRR+CPPC)" \
        '[[ "$ok" == "1" && "$cc6" == "1" && "$cgpg_cur" == "1" && "$go_cur" == "1" && "$gfx_mhz" =~ ^[0-9]+$ && "$gfx_mhz" -le 850 && "$fclk_mhz" =~ ^[0-9]+$ && "$fclk_mhz" -le 450 ]] || { echo "EXPECT(all_active,gfx<=850,fclk<=450)"; false; }'
      reset_neutral
      ;;
    dark)
      reset_neutral
      # Exercise real daemon Dark transition (display sleep 14s -> wake)
      rm -f "$STATE_DIR/off"
      reload_daemon
      sleep 2
      ws_before=$(windowserver_pid)
      kills_before=$(sysctl_get debug.phx_hang_kills)
      diag_before=$(count_diag_crashes)
      echo "Putting display to sleep (waiting up to 25s for Dark mode: 400/400/400 + EPP=255 + CPPC 16..42)..."
      pmset displaysleepnow
      dark_state="?"
      for _t in $(seq 1 25); do
        sleep 1
        dark_state=$(cat "$STATE_DIR/state" 2>/dev/null || echo "?")
        [[ "$dark_state" == "dark" ]] && { sleep 2; break; }
      done
      dark_disp=$(ioreg -r -c IODisplayWrangler -d 1 2>/dev/null | sed -n 's/.*"CurrentPowerState"=\([0-9][0-9]*\).*/\1/p' | head -n 1)
      dark_cpu=$("$AMD_CPU_PM" status 2>/dev/null || true)
      dark_pw=$(cpu_pm_field "$dark_cpu" pkg_power_w)
      dark_pt=$(cpu_pm_field "$dark_cpu" pkg_temp_c)
      dark_epp=$(cpu_pm_field "$dark_cpu" epp)
      dark_lim=$(cpu_pm_field "$dark_cpu" cppc_lim)
      dark_batt=$(read_batt_watts)
      dark_gfx=$(smu_get_mhz 0x17 || echo "err")
      dark_fclk=$(smu_get_mhz 0x18 || echo "err")
      # Wake display and wait up to 20s for daemon to leave dark mode
      caffeinate -u -t 2 >/dev/null 2>&1 || true
      wake_state="dark"
      for _t in $(seq 1 20); do
        sleep 1
        wake_state=$(cat "$STATE_DIR/state" 2>/dev/null || echo "?")
        [[ "$wake_state" != "dark" ]] && break
      done
      ws_after=$(windowserver_pid)
      kills_after=$(sysctl_get debug.phx_hang_kills)
      diag_after=$(count_diag_crashes)
      touch "$STATE_DIR/off"
      d_status="PASS"
      d_notes=""
      [[ "$dark_state" != "dark" ]] && { d_status="FAIL"; d_notes="${d_notes} DARK_STATE($dark_state,wrangler=${dark_disp:-?})"; }
      [[ "$wake_state" == "dark" ]] && { d_status="FAIL"; d_notes="${d_notes} STUCK_DARK"; }
      [[ "$ws_before" != "$ws_after" || "$ws_after" == "none" ]] && { d_status="FAIL"; d_notes="${d_notes} WS_PID(${ws_before}->${ws_after})"; }
      if [[ "$kills_before" =~ ^[0-9]+$ && "$kills_after" =~ ^[0-9]+$ && "$kills_after" -gt "$kills_before" ]]; then
        d_status="FAIL"; d_notes="${d_notes} HANG_KILLS(${kills_before}->${kills_after})"
      fi
      [[ "$diag_after" -gt "$diag_before" ]] && { d_status="FAIL"; d_notes="${d_notes} NEW_CRASH(${diag_before}->${diag_after})"; }
      [[ "$d_status" == "FAIL" ]] && FAIL_COUNT=$((FAIL_COUNT + 1))
      printf '[%s] %-14s | dark_state=%s->%s wrangler=%s pkg=%sW batt=%s temp=%sC epp=%s lim=%s gfx/fclk=%s/%sMHz%s\n' \
        "$d_status" "dark" "${dark_state}" "${wake_state}" "${dark_disp:-?}" "${dark_pw:-na}" "$dark_batt" "${dark_pt:-na}" "${dark_epp:-?}" "${dark_lim:-?}" "$dark_gfx" "$dark_fclk" "$d_notes"
      SUMMARY_ROWS+=("| dark | Real daemon Dark sleep 14s -> wake | ${dark_pw:-na}W | $dark_batt | ${dark_pt:-na}°C | state=${dark_state}->${wake_state} epp=${dark_epp:-?} gfx/fclk=${dark_gfx}/${dark_fclk}MHz | **$d_status**${d_notes} |")
      ;;
  esac
done

echo ""
echo "================================================================"
echo "== Bisect Summary"
echo "================================================================"
echo "| Stage | Knob Tested | Avg Pkg | Batt | Temp | Verified State | Result |"
echo "| :--- | :--- | ---: | ---: | ---: | :--- | :--- |"
for row in "${SUMMARY_ROWS[@]}"; do
  printf '%s\n' "$row"
done
echo ""
if [[ "$FAIL_COUNT" -eq 0 ]]; then
  echo "OVERALL: PASS (0 failures across ${#STAGES[@]} stages)"
else
  echo "OVERALL: FAIL ($FAIL_COUNT failure(s) across ${#STAGES[@]} stages)"
fi
exit "$FAIL_COUNT"
