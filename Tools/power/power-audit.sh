#!/bin/bash
# Read-only power, wakeup, and hardware PM audit for Redmi Book Pro 15 2023 (Ryzen 7 7840HS + nullarc).
# Adapted from UniXNU-xiaomipad8pro's A/B power measurement methodology: measure first, then verify each change.
#
# Usage:
#   bash Tools/power/power-audit.sh            # quick user-level audit (saves log to ~/Documents/)
#   sudo bash Tools/power/power-audit.sh       # full audit including powermetrics & launchd respawn scan
#   sudo bash Tools/power/power-audit.sh --stdout   # print only, do not write log file
set -u

WRITE_LOG=1
[[ "${1:-}" == "--stdout" ]] && WRITE_LOG=0

REAL_USER="${SUDO_USER:-${USER:-$(stat -f %Su /dev/console 2>/dev/null || echo root)}}"
REAL_HOME=$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')
[[ -n "$REAL_HOME" ]] || REAL_HOME="${HOME:-/tmp}"

LOG_FILE=""
if [[ "$WRITE_LOG" -eq 1 && -d "$REAL_HOME/Documents" ]]; then
  LOG_FILE="$REAL_HOME/Documents/power-audit-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee "$LOG_FILE") 2>&1
fi

section() {
  printf '\n================================================================\n'
  printf '== %s\n' "$1"
  printf '================================================================\n'
}

section "System & Kernel"
sw_vers 2>/dev/null || true
uname -a
nvram boot-args 2>/dev/null || true
uptime

section "Battery & Live Power Draw"
pmset -g batt 2>/dev/null || true
BATT_RAW=$(ioreg -r -c AppleSmartBattery -d 1 2>/dev/null || true)
if [[ -n "$BATT_RAW" ]]; then
  printf '%s\n' "$BATT_RAW" | grep -E '"(ExternalConnected|IsCharging|FullyCharged|CurrentCapacity|MaxCapacity|DesignCapacity|CycleCount|Voltage|InstantAmperage|Amperage|Temperature|TimeRemaining)"' || true
  python3 -I - <<'PY' "$BATT_RAW"
import re, sys
txt = sys.argv[1]
def grab(key):
    m = re.search(rf'"{key}"\s*=\s*(-?\d+|Yes|No)', txt)
    return m.group(1) if m else None
mv = grab("Voltage")
ma = grab("InstantAmperage") or grab("Amperage")
ext = grab("ExternalConnected")
chg = grab("IsCharging")
if mv and ma:
    v = int(mv) / 1000.0
    a = int(ma)
    # Signed 64-bit wraparound guard (IORegistry sometimes prints unsigned 64-bit for negative current)
    if a > (1 << 62):
        a -= (1 << 64)
    a_amp = a / 1000.0
    w = v * a_amp
    print(f"\n>>> Computed battery power: {v:.2f} V * {a_amp:+.3f} A = {w:+.2f} W (negative = discharging)")
if ext == "Yes" and chg == "No":
    print(">>> NOTE: ExternalConnected=Yes & IsCharging=No. If AC is UNPLUGGED right now, check ECEnabler.kext / ACAD._PSR!")
PY
else
  echo "WARNING: AppleSmartBattery not found in IORegistry (check SMCBatteryManager + ECEnabler)."
fi

section "pmset Settings, Capabilities & Assertions"
echo "-- pmset -g cap --"
pmset -g cap 2>/dev/null || true
echo "-- pmset -g custom --"
pmset -g custom 2>/dev/null || true
echo "-- pmset -g assertions --"
pmset -g assertions 2>/dev/null || true

section "Display, Refresh Rate & Wallpaper Check"
system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Chipset Model|Metal Support|Resolution|UI Looks like|Refresh Rate|Display Type' || true
WP_IDX="$REAL_HOME/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
if [[ -f "$WP_IDX" ]]; then
  if plutil -p "$WP_IDX" 2>/dev/null | grep -Eq 'WallpaperAerials|com\.apple\.wallpaper\.choice\.(aerials|sequoia|tahoe|sonoma|dynamic|macintosh)|"Provider" => "default"'; then
    echo ">>> WARNING: Dynamic/Aerial wallpaper detected in $WP_IDX (causes CPU software video decode without VCN!)."
    echo ">>> Run: sudo bash Tools/power/still-wallpaper.sh --apply"
  else
    echo "Wallpaper Store ($WP_IDX): static image (good)."
  fi
else
  echo "Wallpaper Store ($WP_IDX): not present yet (macOS may fall back to default dynamic Aerial)."
fi

section "Kexts & Hardware Power States (GPU / EC / NVMe / Touchpad / USB / Wi-Fi)"
kmutil showloaded --list-only 2>/dev/null | grep -Ei 'ECEnabler|SMCBattery|PhxBringup|PhxAccel|NVMeFix|VoodooI2C|VoodooGPIO|AirportItlwm|itlwm|XHCILagFix|ForgedInvariant|AppleALC|Realtek|AMDRyzen|SMCAMDProcessor' || true
echo "-- PhxBringup properties --"
ioreg -r -c PhxBringup -d 1 2>/dev/null | grep -E '"(phx-build|phx-debug|phx-fb-size|phx-topology-cu|IOPowerManagement)"' || echo "PhxBringup not loaded"
echo "-- PhxBringup / PhxAccel sysctl telemetry --"
sysctl debug.phx_gfxoff debug.phx_gfxoff_delay_ms debug.phx_gfxoff_active debug.phx_gfxoff_entries debug.phx_gfxoff_exits \
       debug.phx_cgpg debug.phx_wait_spin_us debug.phx_fence_irq debug.phx_irq_count debug.phx_irq_wakeups debug.phx_irq_polls debug.phx_irq_overflows \
       debug.phx_hang_kills debug.phxfb_drr debug.phxfb_drr_min_hz debug.phxfb_drr_max_hz debug.phxfb_drr_cur_hz \
       debug.phxfb_dcn_pg debug.phxfb_vbl_staged debug.phxfb_vbl_slot1_idle_hz debug.phxfb_vbl_en_mask \
       debug.phxfb_zerocopy debug.phxfb_zc_state debug.phxfb_zc_fallbacks 2>/dev/null || true
if [[ "$EUID" -eq 0 && -x /Users/Shared/gpu/phxctl/phxctl ]]; then
  echo "-- Radeon 780M SMU / GC 11.0.1 Clock Gating / Tctl --"
  /Users/Shared/gpu/phxctl/phxctl smu 0x17 0 2>/dev/null | tail -n 1 || true
  /Users/Shared/gpu/phxctl/phxctl smu 0x18 0 2>/dev/null | tail -n 1 || true
  /Users/Shared/gpu/phxctl/phxctl regs 0x16600 0xec48 0xee6b 2>/dev/null || true
fi
if [[ -x /usr/local/libexec/redmibook-amd-cpu-pm ]]; then
  echo "-- AMDRyzenCPUPowerManagement (CC6 / CPPC / Package Power) --"
  /usr/local/libexec/redmibook-amd-cpu-pm status 2>/dev/null || echo "AMDRyzenCPUPowerManagement not loaded"
  echo "-- Phoenix SMU PM Table (Per-Domain Power / Clocks / Core CC6) --"
  /usr/local/libexec/redmibook-amd-cpu-pm pmtable 2>/dev/null || echo "pmtable subcommand unavailable (re-run tune-macos-power.sh --apply to rebuild redmibook-amd-cpu-pm)"
fi
echo "-- External PCIe PM (GPP6/WLAN & GPP8/NVME) --"
ioreg -r -c IOPCIDevice -d 1 -w 0 2>/dev/null | awk '
  /\+-o (GPP6|GPP7|GPP8|WLAN|NVME|DEV0)@/ { show=1; print; next }
  show && /\+-o / { show=0 }
  show && /"(pci-aspm-default|pci-max-latency|pci-l1pm-control|pci-l1ss-enable|IOPowerManagement)"/ { print }
' || true
echo "-- NVMeFix / APST --"
ioreg -r -c IONVMeController -d 2 2>/dev/null | grep -Ei 'APST|Autonomous|Power State|CurrentPowerState|Model' | head -n 20 || true
echo "-- USB Controllers (XHC0/1/3/4) Power States --"
ioreg -l 2>/dev/null | awk '/\+-o XHC[0-4]@/{p=1; c=0} p{print; c++; if(c>12 || /IOPowerManagement/){if(/IOPowerManagement/) p=0}}' | grep -E 'XHC[0-4]@|CurrentPowerState|MaxPowerState' || true
echo "-- Touchpad (VoodooI2C) --"
ioreg -r -c VoodooI2CHIDDevice -d 1 2>/dev/null | grep -E '"(VoodooI2C|Polling|GPIO|Interrupt|IOName)"' || true
echo "-- Network interfaces (check awdl0) --"
ifconfig -u 2>/dev/null | grep -E '^(en[0-9]|awdl[0-9]|llw[0-9]):' || true

section "Top Processes by Idle Wakeups (10 s window)"
top -l 2 -s 10 -o idlew -n 20 -stats pid,command,cpu,csw,idlew 2>/dev/null | awk '/^Processes:/{n++} n==2' || true

section "Top Processes by CPU (5 s window)"
top -l 2 -s 5 -o cpu -n 15 -stats pid,command,cpu,csw,idlew 2>/dev/null | awk '/^Processes:/{n++} n==2' || true

if [[ "$EUID" -eq 0 ]]; then
  section "powermetrics (2 x 5 s: tasks, interrupts, cpu_power)"
  powermetrics --samplers tasks,interrupts,cpu_power -i 5000 -n 2 --show-process-energy 2>/dev/null | tail -n 120 || true

  section "launchd Respawn / Crash-Loop / Burning-CPU Scan (last 3 min)"
  log show --last 3m --predicate 'process == "launchd" OR eventMessage CONTAINS "respawn" OR eventMessage CONTAINS "burning CPU" OR eventMessage CONTAINS "Service exited"' --style compact 2>/dev/null | tail -n 60 || true
else
  section "Skipped Root-Only Checks (powermetrics & launchd scan)"
  echo "Re-run with: sudo bash Tools/power/power-audit.sh"
fi

if [[ -n "$LOG_FILE" ]]; then
  chown "$REAL_USER" "$LOG_FILE" 2>/dev/null || true
  printf '\nSaved audit log to: %s\n' "$LOG_FILE"
fi
