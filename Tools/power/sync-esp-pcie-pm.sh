#!/bin/sh
# Safe, SMBIOS-preserving staged PCIe ASPM / CLKREQ# / LTR / L1.2 ESP sync & rollback script
# for Redmi Book Pro 15 2023 (AMD Phoenix + Intel AX210 WLAN + KIOXIA BG5 NVMe).
#
# Golden Rule: apply ONE step per reboot, verify live ioreg & stability, keep fallback USB EFI ready.
# NEVER uses 4-byte pci-l1ss-enable (avoids Tahoe IOPCIBridge::calculateL1PMParameters T_PON bug).
#
# Usage:
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --step1       # GPP6/WLAN CLKREQ# (<02010000>) + prune dead GPP7/DEV0
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --step2       # + GPP6/WLAN LTR (<03100310>) & 8B pci-l1pm-control (150us T_PON)
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-step1  # + GPP8/NVME CLKREQ# (<02010000>) [only after WLAN passes]
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-step2  # + GPP8/NVME LTR & 8B pci-l1pm-control [only after nvme-step1 passes]
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --nvme-rollback  # GPP8/NVME back to baseline L1 (<02000000>); GPP6/WLAN stays as it is
#   sudo sh Tools/power/sync-esp-pcie-pm.sh --rollback    # restore baseline L1 (<02000000>) on GPP6/WLAN/GPP8/NVME
#   sh Tools/power/sync-esp-pcie-pm.sh --test-file <plist> <mode>  # offline dry-test against a non-ESP plist copy
set -eu

REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -n "$REAL_HOME" ] || REAL_HOME="${HOME:-/tmp}"

TEST_FILE=""
if [ "${1:-}" = "--test-file" ]; then
  TEST_FILE="${2:-}"
  MODE="${3:-}"
else
  MODE="${1:-}"
fi

case "$MODE" in
  --step1|--step2|--nvme-step1|--nvme-step2|--nvme-rollback|--rollback) ;;
  *)
    echo "Usage: sudo sh $0 --step1 | --step2 | --nvme-step1 | --nvme-step2 | --nvme-rollback | --rollback" >&2
    echo "       sh $0 --test-file <copy-of-config.plist> <mode>" >&2
    exit 1
    ;;
esac

patch_plist() {
  target_plist="$1"
  mode="$2"
  python3 - "$target_plist" "$mode" <<'PY'
import hashlib, json, plistlib, sys

path, mode = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    cfg = plistlib.load(f)

def section_hash(obj):
    # Deterministic hash to prove PlatformInfo & NVRAM are byte-for-byte untouched
    return hashlib.sha256(plistlib.dumps(obj, sort_keys=True)).hexdigest()

pi_before = section_hash(cfg.get("PlatformInfo", {}))
nv_before = section_hash(cfg.get("NVRAM", {}))

dp = cfg.setdefault("DeviceProperties", {}).setdefault("Add", {})

GPP6 = "PciRoot(0x1)/Pci(0x2,0x2)"
WLAN = "PciRoot(0x1)/Pci(0x2,0x2)/Pci(0x0,0x0)"
GPP7 = "PciRoot(0x1)/Pci(0x2,0x3)"
DEV0 = "PciRoot(0x1)/Pci(0x2,0x3)/Pci(0x0,0x0)"
GPP8 = "PciRoot(0x1)/Pci(0x2,0x4)"
NVME = "PciRoot(0x1)/Pci(0x2,0x4)/Pci(0x0,0x0)"

ASPM_L1        = bytes.fromhex("02000000")
ASPM_L1_CLKREQ = bytes.fromhex("02010000")
LTR_314MS      = bytes.fromhex("03100310")
L1PM_GPP6      = bytes.fromhex("0f1e004179000000")  # CMRT=30us, T_PON=150us (0x79), L1.1+L1.2
L1PM_WLAN      = bytes.fromhex("0f00004179000000")  # T_PON=150us (0x79), L1.1+L1.2
L1PM_GPP8      = bytes.fromhex("073c004179000000")  # CMRT=60us, T_PON=150us (0x79), PCI-PM L1.1/1.2 + ASPM L1.2
L1PM_NVME      = bytes.fromhex("0700004179000000")  # T_PON=150us (0x79)

# Always remove dead GPP7/DEV0 entries (BIOS locks GPP7 LinkCap ASPM=0; RealtekCardReader manages idle/D3).
dp.pop(GPP7, None)
dp.pop(DEV0, None)

if mode == "--step1":
    dp[GPP6] = {"pci-aspm-default": ASPM_L1_CLKREQ}
    dp[WLAN] = {"pci-aspm-default": ASPM_L1_CLKREQ}
    dp.setdefault(GPP8, {"pci-aspm-default": ASPM_L1})
    dp.setdefault(NVME, {"pci-aspm-default": ASPM_L1})
elif mode == "--step2":
    dp[GPP6] = {
        "pci-aspm-default": ASPM_L1_CLKREQ,
        "pci-max-latency": LTR_314MS,
        "pci-l1pm-control": L1PM_GPP6,
    }
    dp[WLAN] = {
        "pci-aspm-default": ASPM_L1_CLKREQ,
        "pci-max-latency": LTR_314MS,
        "pci-l1pm-control": L1PM_WLAN,
    }
    dp.setdefault(GPP8, {"pci-aspm-default": ASPM_L1})
    dp.setdefault(NVME, {"pci-aspm-default": ASPM_L1})
elif mode == "--nvme-step1":
    dp.setdefault(GPP6, {"pci-aspm-default": ASPM_L1_CLKREQ})
    dp.setdefault(WLAN, {"pci-aspm-default": ASPM_L1_CLKREQ})
    dp[GPP8] = {"pci-aspm-default": ASPM_L1_CLKREQ}
    dp[NVME] = {"pci-aspm-default": ASPM_L1_CLKREQ}
elif mode == "--nvme-step2":
    dp.setdefault(GPP6, {"pci-aspm-default": ASPM_L1_CLKREQ})
    dp.setdefault(WLAN, {"pci-aspm-default": ASPM_L1_CLKREQ})
    dp[GPP8] = {
        "pci-aspm-default": ASPM_L1_CLKREQ,
        "pci-max-latency": LTR_314MS,
        "pci-l1pm-control": L1PM_GPP8,
    }
    dp[NVME] = {
        "pci-aspm-default": ASPM_L1_CLKREQ,
        "pci-max-latency": LTR_314MS,
        "pci-l1pm-control": L1PM_NVME,
    }
elif mode == "--nvme-rollback":
    dp[GPP8] = {"pci-aspm-default": ASPM_L1}
    dp[NVME] = {"pci-aspm-default": ASPM_L1}
elif mode == "--rollback":
    dp[GPP6] = {"pci-aspm-default": ASPM_L1}
    dp[WLAN] = {"pci-aspm-default": ASPM_L1}
    dp[GPP8] = {"pci-aspm-default": ASPM_L1}
    dp[NVME] = {"pci-aspm-default": ASPM_L1}

pi_after = section_hash(cfg.get("PlatformInfo", {}))
nv_after = section_hash(cfg.get("NVRAM", {}))
assert pi_before == pi_after, "ABORT: PlatformInfo unexpectedly changed!"
assert nv_before == nv_after, "ABORT: NVRAM unexpectedly changed!"

with open(path, "wb") as f:
    plistlib.dump(cfg, f, sort_keys=True)

print(f"Patched {path} ({mode}); PlatformInfo & NVRAM verified unchanged.")
for k in sorted(dp):
    if "Pci(0x2," in k:
        pretty = {pk: pv.hex() if isinstance(pv, bytes) else pv for pk, pv in dp[k].items()}
        print(f"  {k}: {pretty}")
PY
  plutil -lint "$target_plist"
}

if [ -n "$TEST_FILE" ]; then
  patch_plist "$TEST_FILE" "$MODE"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo so disk0s1 (ESP) can be mounted safely." >&2
  exit 1
fi

ESP_DEV="disk0s1"
WAS_MOUNTED=0
MNT="$(mount | awk -v d="/dev/$ESP_DEV" '$1 == d { print $3; exit }')"
if [ -n "$MNT" ]; then
  WAS_MOUNTED=1
else
  diskutil mount "$ESP_DEV" >/dev/null
  MNT="$(mount | awk -v d="/dev/$ESP_DEV" '$1 == d { print $3; exit }')"
fi

if [ -z "$MNT" ] || [ ! -f "$MNT/EFI/OC/config.plist" ]; then
  echo "ERROR: ESP config.plist not found at ${MNT:-<unmounted>}/EFI/OC/config.plist" >&2
  exit 1
fi

cleanup() {
  if [ "$WAS_MOUNTED" -eq 0 ] && [ -n "$MNT" ]; then
    diskutil unmount "$ESP_DEV" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

ESP_CFG="$MNT/EFI/OC/config.plist"
TS="$(date '+%Y%m%d-%H%M%S')"
BAK="$REAL_HOME/Documents/EFI-backup-pcie-pm-$TS"
mkdir -p "$BAK"
cp -p "$ESP_CFG" "$BAK/config.plist"
chown -R "$REAL_USER" "$BAK" 2>/dev/null || true
echo "Backed up live ESP config.plist to: $BAK/config.plist"

patch_plist "$ESP_CFG" "$MODE"
echo "DONE ($MODE). Reboot and verify live ioreg + stability before advancing to the next step."
case "$MODE" in
  --nvme-*) BACK=--nvme-rollback ;;
  *) BACK=--rollback ;;
esac
echo "Rollback command (or fallback USB EFI): sudo sh Tools/power/sync-esp-pcie-pm.sh $BACK"
