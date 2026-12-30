#!/bin/sh
# Safe, SMBIOS-preserving live ESP sync & rollback script for VoodooGPIO 1.2.0 (AMD Phoenix AMDI0030 IRQ fix).
#
# Usage:
#   sudo sh Tools/voodoogpio-amd/sync-esp.sh --apply
#   sudo sh Tools/voodoogpio-amd/sync-esp.sh --rollback
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REAL_USER="${SUDO_USER:-${USER:-root}}"
REAL_HOME="$(dscl . -read "/Users/$REAL_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -n "$REAL_HOME" ] || REAL_HOME="${HOME:-/tmp}"

MODE="${1:-}"
if [ "$MODE" != "--apply" ] && [ "$MODE" != "--rollback" ]; then
  echo "Usage: sudo sh $0 --apply | --rollback" >&2
  exit 1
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

ESP_OC="$MNT/EFI/OC"
ESP_V2C="$ESP_OC/Kexts/VoodooI2C.kext"
ESP_VGPIO="$ESP_V2C/Contents/PlugIns/VoodooGPIO.kext"
ESP_CFG="$ESP_OC/config.plist"

if [ "$MODE" = "--apply" ]; then
  NEW_VGPIO="$REPO_ROOT/EFI/OC/Kexts/VoodooI2C.kext/Contents/PlugIns/VoodooGPIO.kext"
  NEW_V2C_PLIST="$REPO_ROOT/EFI/OC/Kexts/VoodooI2C.kext/Contents/Info.plist"
  test -f "$NEW_VGPIO/Contents/MacOS/VoodooGPIO"
  test -f "$NEW_V2C_PLIST"

  TS="$(date '+%Y%m%d-%H%M%S')"
  BAK="$REAL_HOME/Documents/EFI-backup-vgpio-$TS"
  mkdir -p "$BAK"
  cp -p "$ESP_CFG" "$BAK/config.plist"
  cp -p "$ESP_V2C/Contents/Info.plist" "$BAK/VoodooI2C-Info.plist"
  cp -R "$ESP_VGPIO" "$BAK/VoodooGPIO.kext"
  chown -R "$REAL_USER" "$BAK" 2>/dev/null || true
  echo "Backed up live ESP files to: $BAK"

  rm -rf "$ESP_VGPIO"
  cp -R "$NEW_VGPIO" "$ESP_VGPIO"
  cp "$NEW_V2C_PLIST" "$ESP_V2C/Contents/Info.plist"

  # Patch ONLY the 3 exact keys in-place on ESP config.plist (PlatformInfo/SMBIOS/NVRAM untouched!).
  python3 - "$ESP_CFG" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    cfg = plistlib.load(f)

found_vgpio = found_ssdt = found_patch = False
for e in cfg["Kernel"]["Add"]:
    if e.get("BundlePath") == "VoodooI2C.kext/Contents/PlugIns/VoodooGPIO.kext":
        e["Enabled"] = True
        e["Comment"] = "VoodooGPIO 1.2.0 (AMD Phoenix AMDI0030 IRQ fix; -vgpioamdoff kill switch)"
        found_vgpio = True
for e in cfg["ACPI"]["Add"]:
    if e.get("Path") == "SSDT-TPD0.aml":
        e["Enabled"] = False
        found_ssdt = True
for e in cfg["ACPI"]["Patch"]:
    if "TPD0 _CRS to XCRS" in e.get("Comment", ""):
        e["Enabled"] = False
        found_patch = True

assert found_vgpio and found_ssdt and found_patch, (found_vgpio, found_ssdt, found_patch)
with open(p, "wb") as f:
    plistlib.dump(cfg, f, sort_keys=True)
print("Patched ESP config.plist in-place: VoodooGPIO=True, SSDT-TPD0=False, TPD0_CRS_to_XCRS=False")
PY

  plutil -lint "$ESP_CFG"
  plutil -lint "$ESP_V2C/Contents/Info.plist"
  plutil -lint "$ESP_VGPIO/Contents/Info.plist"
  echo "DONE (--apply). Safe to reboot and verify live GPIO IRQ."
  echo "Emergency rollback boot-args (if needed): -vgpioamdoff -vi2c-force-polling"
else
  STOCK_VGPIO="$REPO_ROOT/Tools/backup/VoodooGPIO-1.1.0-stock.kext"
  STOCK_V2C_PLIST="$REPO_ROOT/Tools/backup/VoodooI2C-Info.plist.stock"
  test -d "$STOCK_VGPIO"
  test -f "$STOCK_V2C_PLIST"

  rm -rf "$ESP_VGPIO"
  cp -R "$STOCK_VGPIO" "$ESP_VGPIO"
  cp "$STOCK_V2C_PLIST" "$ESP_V2C/Contents/Info.plist"

  python3 - "$ESP_CFG" <<'PY'
import plistlib, sys
p = sys.argv[1]
with open(p, "rb") as f:
    cfg = plistlib.load(f)

for e in cfg["Kernel"]["Add"]:
    if e.get("BundlePath") == "VoodooI2C.kext/Contents/PlugIns/VoodooGPIO.kext":
        e["Enabled"] = False
        e["Comment"] = "VoodooGPIO.kext"
for e in cfg["ACPI"]["Add"]:
    if e.get("Path") == "SSDT-TPD0.aml":
        e["Enabled"] = True
for e in cfg["ACPI"]["Patch"]:
    if "TPD0 _CRS to XCRS" in e.get("Comment", ""):
        e["Enabled"] = True

with open(p, "wb") as f:
    plistlib.dump(cfg, f, sort_keys=True)
print("Rolled back ESP config.plist in-place: VoodooGPIO=False, SSDT-TPD0=True, TPD0_CRS_to_XCRS=True")
PY

  plutil -lint "$ESP_CFG"
  plutil -lint "$ESP_V2C/Contents/Info.plist"
  echo "DONE (--rollback). Restored stock VoodooGPIO + SSDT-TPD0 polling mode."
fi
