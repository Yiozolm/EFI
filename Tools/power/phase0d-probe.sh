#!/bin/bash
# Read-only Phase 0d probe & reproducible baseline logger for Redmi Book Pro 15 2023.
# Covers open items in Tools/power/NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md (§5 Phase 0d & §7):
#   1. Live ESP vs repo PAT patch consistency check (NEVER prints or touches SMBIOS!)
#   2. Tianma TL156MDMP31-0 eDP DPCD read-only probe (0x0000..0x000F, 0x0070..0x0073, 0x0107, 0x0160, 0x0600, 0x0700..0x0704)
#   3. SMU 0x12 (GetEnabledSmuFeatures) & RLC bootload status registers (0xEE7E vs 0xEE82)
#   4. Phoenix SMU PM Table (0x004C0007) snapshot + optional 10-minute baseline recorder (--baseline [seconds])
#
# Usage:
#   sudo bash Tools/power/phase0d-probe.sh                      # run read-only hardware/ESP probes
#   sudo bash Tools/power/phase0d-probe.sh --baseline 600       # 10-min battery baseline (default 600 s, 10 s interval)
#   sudo bash Tools/power/phase0d-probe.sh --baseline-dark 600  # sleep display first, then record 10-min dark baseline
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[[ -n "$REAL_HOME" ]] || REAL_HOME="${HOME:-/tmp}"

AMD_PM="/usr/local/libexec/redmibook-amd-cpu-pm"
PHXAUX="/usr/local/libexec/phxaux"
PHXCTL="/Users/Shared/gpu/phxctl/phxctl"

MODE="probe"
DURATION=600
INTERVAL=10

while [[ $# -gt 0 ]]; do
  case "$1" in
    --baseline)      MODE="baseline"; DURATION="${2:-600}"; shift; [[ $# -gt 0 ]] && shift || true ;;
    --baseline-dark) MODE="baseline-dark"; DURATION="${2:-600}"; shift; [[ $# -gt 0 ]] && shift || true ;;
    --interval)      INTERVAL="${2:-10}"; shift 2 ;;
    -h|--help)       sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "phase0d-probe: unknown arg '$1'" >&2; exit 2 ;;
  esac
done

section() {
  printf '\n================================================================\n'
  printf '== %s\n' "$1"
  printf '================================================================\n'
}

probe_esp_pat() {
  section "1. Live ESP vs Repo PAT Patch Consistency (Read-Only, Zero SMBIOS)"
  if [[ "$EUID" -ne 0 ]]; then
    echo "SKIP: run with sudo to mount disk0s1 read-only for PAT patch comparison."
    return 0
  fi

  local esp_dev="disk0s1"
  local was_mounted=0
  local mnt
  mnt="$(mount | awk -v d="/dev/$esp_dev" '$1 == d { print $3; exit }')"
  if [[ -n "$mnt" ]]; then
    was_mounted=1
  else
    diskutil mount readOnly "$esp_dev" >/dev/null
    mnt="$(mount | awk -v d="/dev/$esp_dev" '$1 == d { print $3; exit }')"
  fi

  cleanup_esp() {
    if [[ "$was_mounted" -eq 0 && -n "${mnt:-}" ]]; then
      diskutil unmount "$esp_dev" >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_esp RETURN

  if [[ -z "$mnt" || ! -f "$mnt/EFI/OC/config.plist" ]]; then
    echo "ERROR: ESP config.plist not found."
    return 1
  fi

  python3 - "$REPO_ROOT/EFI/OC/config.plist" "$mnt/EFI/OC/config.plist" <<'PY'
import plistlib, re, sys

def extract_pat(path):
    with open(path, "rb") as f:
        cfg = plistlib.load(f)
    out = []
    for p in cfg.get("Kernel", {}).get("Patch", []):
        if re.search(r"\bPAT\b", p.get("Comment", ""), re.I):
            out.append({
                "Comment": p.get("Comment"),
                "Enabled": p.get("Enabled"),
                "Count": p.get("Count"),
                "MinKernel": p.get("MinKernel"),
                "MaxKernel": p.get("MaxKernel"),
                "Find": p.get("Find", b"").hex(),
                "Mask": p.get("Mask", b"").hex(),
                "Replace": p.get("Replace", b"").hex(),
            })
    dp = cfg.get("DeviceProperties", {}).get("Add", {})
    pcie = {k: {pk: pv.hex() if isinstance(pv, bytes) else pv for pk, pv in v.items()}
            for k, v in dp.items() if "Pci(0x2," in k}
    boot = cfg.get("Misc", {}).get("Boot", {})
    hib = {
        "HibernateMode": boot.get("HibernateMode"),
        "HibernateSkipsPicker": boot.get("HibernateSkipsPicker"),
        "DiscardHibernateMap": cfg.get("Booter", {}).get("Quirks", {}).get("DiscardHibernateMap"),
    }
    return out, pcie, hib

repo_pat, repo_pcie, repo_hib = extract_pat(sys.argv[1])
esp_pat, esp_pcie, esp_hib = extract_pat(sys.argv[2])

print("PAT patches match repo == live ESP:", repo_pat == esp_pat)
for p in esp_pat:
    if p["Enabled"]:
        print(f"  [LIVE ENABLED] {p['Comment']} | Count={p['Count']} | {p['MinKernel']}..{p['MaxKernel']} | Replace={p['Replace']}")
if repo_pat != esp_pat:
    print("  DIFF DETECTED between repo and live ESP PAT patches!")
print("Live ESP Hibernate config:", esp_hib)
print("Live ESP PCIe DeviceProperties (0:2.x):")
for k in sorted(esp_pcie):
    print(f"  {k}: {esp_pcie[k]}")
PY
}

probe_dpcd() {
  section "2. Tianma TL156MDMP31-0 eDP DPCD Read-Only Probe"
  if [[ "$EUID" -ne 0 ]]; then
    echo "SKIP: run with sudo to access phxaux."
    return 0
  fi
  if [[ ! -x "$PHXAUX" ]]; then
    echo "SKIP: $PHXAUX not found."
    return 0
  fi
  echo "-- DPCD 0x0000..0x000F (DPCD rev, MaxLinkRate, MaxLaneCount, FastLinkTraining=0x0003[6]) --"
  "$PHXAUX" read 0x0000 16 || true
  echo "-- DPCD 0x0060..0x006F (DSC capabilities) --"
  "$PHXAUX" read 0x0060 16 || true
  echo "-- DPCD 0x0070..0x0073 (PSR caps) --"
  "$PHXAUX" read 0x0070 4 || true
  echo "-- DPCD 0x0100..0x0108 (Link config & 0x0107 DOWNSPREAD/MSA_TIMING_PAR_IGNORE) --"
  "$PHXAUX" read 0x0100 9 || true
  echo "-- DPCD 0x0160 (DSC enable) & 0x0600 (SET_POWER) --"
  "$PHXAUX" read 0x0160 1 || true
  "$PHXAUX" read 0x0600 1 || true
  echo "-- DPCD 0x0700..0x0704 (eDP rev & general caps) --"
  "$PHXAUX" read 0x0700 5 || true
}

probe_smu_rlc() {
  section "3. Radeon 780M SMU Features (0x12) & RLC Status Regs (0xEE7E vs 0xEE82)"
  if [[ "$EUID" -ne 0 ]]; then
    echo "SKIP: run with sudo to access phxctl."
    return 0
  fi
  if [[ ! -x "$PHXCTL" ]]; then
    echo "SKIP: $PHXCTL not found."
    return 0
  fi
  echo "-- SMU 0x12 (GetEnabledSmuFeatures, read-only) --"
  "$PHXCTL" smu 0x12 0 || true
  echo "-- SMU 0x17 (GfxClk) & 0x18 (Fclk) --"
  "$PHXCTL" smu 0x17 0 | tail -n 1 || true
  "$PHXCTL" smu 0x18 0 | tail -n 1 || true
  echo "-- RLC Bootload Status candidate offsets (0xEE7E vs 0xEE82) + CG/PG regs --"
  "$PHXCTL" regs 0xee7e 0xee82 0xec48 0xec49 0xecc5 0xec43 0x1a6cd || true
}

probe_pmtable() {
  section "4. Phoenix SMU PM Table (0x004C0007) & External PCIe IOReg"
  if [[ -x "$AMD_PM" ]]; then
    "$AMD_PM" status || true
    "$AMD_PM" pmtable || true
  else
    echo "WARN: $AMD_PM not installed (compile Tools/power/amd-cpu-pm.c first)."
  fi
  echo "-- External PCIe IOReg (GPP6/WLAN, GPP7/DEV0, GPP8/NVME) --"
  ioreg -r -c IOPCIDevice -d 1 -w 0 2>/dev/null | awk '
    /\+-o (GPP6|GPP7|GPP8|WLAN|NVME|DEV0)@/ { show=1; print; next }
    show && /\+-o / { show=0 }
    show && /"(pci-aspm-default|pci-max-latency|pci-l1pm-control|pci-l1ss-enable|IOPowerManagement)"/ { print }
  ' || true
  echo "-- Note on §7 Item 3 (IA32_PAT 0x277 & MTRR live readout) --"
  echo "macOS Tahoe has no stock userland rdmsr CLI; verify live PAT/MTRR consistency via OpenCore UEFI Shell or a Phase 3A debug kext probe."
}

run_baseline() {
  local dark="$1"
  local tag="awake"
  [[ "$dark" -eq 1 ]] && tag="dark"
  local out="$REAL_HOME/Documents/phase0d-baseline-${tag}-$(date +%Y%m%d-%H%M%S).log"
  echo "Recording ${DURATION}s (${INTERVAL}s interval) ${tag} baseline to: $out"

  if [[ "$dark" -eq 1 ]]; then
    echo "Putting display to sleep in 5 s (leave mouse/keyboard untouched)..."
    sleep 5
    pmset displaysleepnow || true
    sleep 15
  else
    echo "Keeping display awake via caffeinate -d; writing silently to log to avoid Terminal GPU wakeups..."
  fi

  local caf_pid=""
  if [[ "$dark" -eq 0 ]]; then
    caffeinate -d -t $((DURATION + 30)) >/dev/null 2>&1 &
    caf_pid=$!
    trap 'kill "$caf_pid" 2>/dev/null || true' RETURN
  fi

  python3 - "$AMD_PM" "$DURATION" "$INTERVAL" "$out" "$tag" <<'PY'
import math, re, subprocess, sys, time

amd_pm, dur, iv, out_path, tag = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], sys.argv[5]

def read_batt():
    raw = subprocess.check_output(["ioreg", "-r", "-c", "AppleSmartBattery", "-d", "1"], text=True)
    def g(k):
        m = re.search(rf'"{k}"\s*=\s*(-?\d+|Yes|No)', raw)
        return m.group(1) if m else None
    mv = int(g("Voltage") or 0)
    ma = int(g("InstantAmperage") or g("Amperage") or 0)
    if ma > (1 << 62):
        ma -= (1 << 64)
    ext = g("ExternalConnected")
    cap = int(g("CurrentCapacity") or 0)
    return (mv / 1000.0) * (ma / 1000.0), mv / 1000.0, ext, cap

def read_pmt():
    try:
        txt = subprocess.check_output([amd_pm, "pmtable", "--nowait"], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return {}
    res = {}
    for pat, k in [
        (r"socket=([0-9.-]+)W", "socket"),
        (r"vdd=([0-9.-]+)W", "vdd"),
        (r"cores=([0-9.-]+)W", "cores"),
        (r"noncore=([0-9.-]+)W", "noncore"),
        (r"soc=([0-9.-]+)W", "soc"),
        (r"other=([0-9.-]+)W", "other"),
        (r"avg_cc6=([0-9.-]+)%", "cc6"),
        (r"fclk=([0-9.-]+)/", "fclk"),
        (r"gfx=([0-9.-]+)MHz", "gfx"),
    ]:
        m = re.search(pat, txt)
        if m:
            res[k] = float(m.group(1))
    return res

def read_sys():
    try:
        vals = subprocess.check_output(
            ["sysctl", "-n", "debug.phx_gfxoff_active", "debug.phx_gfxoff_entries",
             "debug.phxfb_drr_cur_hz", "debug.phx_irq_count"],
            text=True, stderr=subprocess.DEVNULL
        ).split()
        return [int(x) for x in vals]
    except Exception:
        return [0, 0, 0, 0]

# Prime PMTable consumer heartbeat once
subprocess.run([amd_pm, "pmtable"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

n_samples = max(1, dur // iv)
batt_ws, volts, caps, sock_ws, nonc_ws, soc_ws, cc6s = [], [], [], [], [], [], []
s0 = read_sys()
t_start = time.monotonic()

with open(out_path, "w") as f:
    hdr = f"# Phase 0d {tag} baseline | duration={dur}s interval={iv}s samples={n_samples} | start={time.strftime('%Y-%m-%d %H:%M:%S')}\n"
    hdr += "t_s\tbatt_w\text\tcap_mah\tsocket_w\tvdd_w\tcores_w\tnoncore_w\tsoc_w\tother_w\tcc6_pct\tgfx_mhz\tfclk_mhz\tdrr_hz\tgfxoff_act\tgfxoff_ent\tirq_cnt\n"
    f.write(hdr)

    for idx in range(n_samples):
        t_now = time.monotonic() - t_start
        bw, v_bat, ext, cap = read_batt()
        pmt = read_pmt()
        sc = read_sys()
        batt_ws.append(bw)
        volts.append(v_bat)
        caps.append(cap)
        if "socket" in pmt: sock_ws.append(pmt["socket"])
        if "noncore" in pmt: nonc_ws.append(pmt["noncore"])
        if "soc" in pmt: soc_ws.append(pmt["soc"])
        if "cc6" in pmt: cc6s.append(pmt["cc6"])
        line = (
            f"{t_now:6.1f}\t{bw:+6.2f}\t{ext}\t{cap}\t"
            f"{pmt.get('socket', float('nan')):6.2f}\t{pmt.get('vdd', float('nan')):5.2f}\t"
            f"{pmt.get('cores', float('nan')):5.2f}\t{pmt.get('noncore', float('nan')):6.2f}\t"
            f"{pmt.get('soc', float('nan')):4.2f}\t{pmt.get('other', float('nan')):5.2f}\t"
            f"{pmt.get('cc6', float('nan')):5.1f}\t{pmt.get('gfx', float('nan')):5.0f}\t"
            f"{pmt.get('fclk', float('nan')):5.0f}\t{sc[2]}\t{sc[0]}\t{sc[1]}\t{sc[3]}\n"
        )
        f.write(line)
        f.flush()
        if idx + 1 < n_samples:
            nxt = t_start + (idx + 1) * iv
            dt = nxt - time.monotonic()
            if dt > 0:
                time.sleep(dt)

    def stats(xs):
        if not xs: return "n/a"
        m = sum(xs) / len(xs)
        sd = math.sqrt(sum((x - m) ** 2 for x in xs) / len(xs))
        return f"mean={m:+.2f} std={sd:.2f} min={min(xs):+.2f} max={max(xs):+.2f}"

    elapsed = max(1.0, time.monotonic() - t_start)
    v_avg = sum(volts) / len(volts) if volts else 0.0
    dmah = caps[-1] - caps[0] if len(caps) >= 2 else 0
    coulomb_w = (dmah / 1000.0) * v_avg * (3600.0 / elapsed)
    settled_batt = batt_ws[6:] if len(batt_ws) > 6 else batt_ws
    s1 = read_sys()
    summary = (
        f"\n# SUMMARY ({tag}, {len(batt_ws)} samples, {elapsed:.0f}s):\n"
        f"#   battery_w (all)     : {stats(batt_ws)}\n"
        f"#   battery_w (t>=60s)  : {stats(settled_batt)}\n"
        f"#   coulomb_w (d_mAh)   : {coulomb_w:+.2f}W (delta={dmah:+d} mAh @ {v_avg:.2f}V)\n"
        f"#   socket_w            : {stats(sock_ws)}\n"
        f"#   noncore_w           : {stats(nonc_ws)}\n"
        f"#   soc_w               : {stats(soc_ws)}\n"
        f"#   avg_cc6%            : {stats(cc6s)}\n"
        f"#   delta gfxoff_entries={s1[1]-s0[1]} irq_count={s1[3]-s0[3]}\n"
    )
    f.write(summary)
    sys.stdout.write(summary)
PY
  chown "$REAL_USER" "$out" 2>/dev/null || true
}

case "$MODE" in
  probe)
    probe_esp_pat
    probe_dpcd
    probe_smu_rlc
    probe_pmtable
    ;;
  baseline)
    run_baseline 0
    ;;
  baseline-dark)
    run_baseline 1
    ;;
esac
