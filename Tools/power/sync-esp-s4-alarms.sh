#!/bin/sh
# Stops the alarms that wake a closed laptop out of S4 (Redmi Book Pro 15 2023, macOS Tahoe 26.7.3).
#
# powerd sets two waking alarms before every sleep:
#   1. GaugingMitigationActions, every 5 minutes: battery at 96 % or more, on AC, but never reported as full.
#      The EC ends the charge below the full capacity and SMCBatteryManager wants them equal.
#      Fix: SSDT-BATT-FULL.aml + DSDT rename _BST -> XBST on the ESP (powerd then asks for 60 minutes, no wake).
#   2. CSPNEvaluation (CoreSmartPowerNap), about 2 hours after going to sleep; pmset powernap 0 does not cover it.
#      Fix: the feature flag powerd/CoreSmartPowerNap is set to off in /Library/Preferences/FeatureFlags/Domain.
# Both take effect at the next boot.
#
#   sudo sh Tools/power/sync-esp-s4-alarms.sh --apply      both fixes (config.plist is backed up first)
#   sudo sh Tools/power/sync-esp-s4-alarms.sh --rollback   takes both out again
#   sudo sh Tools/power/sync-esp-s4-alarms.sh --status     read-only, prints no SMBIOS data
#   sh Tools/power/sync-esp-s4-alarms.sh --test-file <copy of config.plist> --apply|--rollback|--status
#
# Only ACPI.Add and ACPI.Patch of the live config.plist are touched; every other section is compared before and after.
set -eu
export COPYFILE_DISABLE=1
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SSDT_SRC="$HERE/../../EFI/OC/ACPI/SSDT-BATT-FULL.aml"
SSDT_SHA256="9e73a0c005a28247fa38fac7aeab6a90a027d52a527635a41bfb66517357d4c6"
FLAGS="${FLAGS_FILE:-/Library/Preferences/FeatureFlags/Domain/powerd.plist}"

TEST_FILE=""
if [ "${1:-}" = "--test-file" ]; then TEST_FILE="${2:-}"; MODE="${3:-}"; else MODE="${1:-}"; fi
case "$MODE" in
  --apply|--rollback|--status) ;;
  *) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 1 ;;
esac

die() { echo "STOPPED: $1" >&2; exit 1; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

patch_plist() {
  /usr/bin/python3 -I - "$1" "$2" <<'PY' || return 1
import os, plistlib, sys
path, mode = sys.argv[1:3]
with open(path, "rb") as f:
    raw = f.read()
cfg, before = plistlib.loads(raw), plistlib.loads(raw)
SSDT, FIND, REPLACE = "SSDT-BATT-FULL.aml", bytes.fromhex("5f42535408"), bytes.fromhex("5842535408")
add, patch = cfg["ACPI"]["Add"], cfg["ACPI"]["Patch"]
def ours(p): return p.get("Find") == FIND and p.get("Replace") == REPLACE
if mode == "--status":
    print("  ACPI.Add   SSDT-BATT-FULL :", [a["Enabled"] for a in add if a["Path"] == SSDT] or "absent")
    print("  ACPI.Patch _BST -> XBST   :", [p["Enabled"] for p in patch if ours(p)] or "absent")
    sys.exit(0)
add[:] = [a for a in add if a["Path"] != SSDT]
patch[:] = [p for p in patch if not ours(p)]
if mode == "--apply":
    add.append({"Comment": "Report a full battery when the EC has ended the charge, so powerd sets no 5-minute wake alarm - "
                           "requires BATT _BST to XBST", "Enabled": True, "Path": SSDT})
    patch.append({"Base": "", "BaseSkip": 0, "Comment": "BATT _BST to XBST (unique Method (_BST, 0, Serialized) in DSDT) - "
                  "requires SSDT-BATT-FULL.aml", "Count": 1, "Enabled": True, "Find": FIND, "Limit": 0, "Mask": b"",
                  "OemTableId": b"", "Replace": REPLACE, "ReplaceMask": b"", "Skip": 0, "TableLength": 0,
                  "TableSignature": b"DSDT"})
def rest(c):
    c = dict(c); c["ACPI"] = {k: v for k, v in c["ACPI"].items() if k not in ("Add", "Patch")}; return c
assert rest(cfg) == rest(before), "another section changed"
old = [a for a in before["ACPI"]["Add"] if a["Path"] != SSDT], [p for p in before["ACPI"]["Patch"] if not ours(p)]
assert (add[:len(old[0])], patch[:len(old[1])]) == old, "another ACPI entry changed"
tmp = path + ".new"
with open(tmp, "wb") as f:
    plistlib.dump(cfg, f, sort_keys=True); f.flush(); os.fsync(f.fileno())
with open(tmp, "rb") as f:
    assert plistlib.load(f) == cfg, "the written file does not read back"
os.replace(tmp, path)
print("  config.plist: only ACPI.Add and ACPI.Patch changed")
PY
  [ "$2" = --status ] || plutil -lint "$1" >/dev/null || die "config.plist does not pass plutil"
}

flags() {
  /usr/bin/python3 -I - "$FLAGS" "$1" <<'PY'
import os, plistlib, sys
path, mode = sys.argv[1:3]
cur = {}
if os.path.exists(path):
    with open(path, "rb") as f: cur = plistlib.load(f)
if mode == "--status":
    print("  feature powerd/CoreSmartPowerNap :", cur.get("CoreSmartPowerNap", "system default (on)")); sys.exit(0)
cur.pop("CoreSmartPowerNap", None)
if mode == "--apply": cur["CoreSmartPowerNap"] = {"Enabled": False}
if cur:
    os.makedirs(os.path.dirname(path), mode=0o755, exist_ok=True)
    with open(path + ".new", "wb") as f: plistlib.dump(cur, f)
    os.chmod(path + ".new", 0o644); os.replace(path + ".new", path)
elif os.path.exists(path): os.remove(path)
print("  feature powerd/CoreSmartPowerNap :", cur.get("CoreSmartPowerNap", "system default (on)"))
PY
}

if [ -n "$TEST_FILE" ]; then patch_plist "$TEST_FILE" "$MODE"; [ -z "${FLAGS_FILE:-}" ] || flags "$MODE"; exit 0; fi
DEV="${ESP_DEV:-disk0s1}"; MOUNTED=0   # ESP_DEV: a test image, together with FLAGS_FILE
[ "$DEV" != disk0s1 ] || [ "$(id -u)" = 0 ] || die "run with sudo, the boot partition has to be mounted"
[ "$MODE" != --apply ] || [ "$(sha "$SSDT_SRC")" = "$SSDT_SHA256" ] || die "SSDT-BATT-FULL.aml is not the tested file"

where() { mount | awk -v d="/dev/$DEV" '$1 == d { sub(/^[^ ]+ on /, ""); sub(/ \(.*/, ""); print; exit }'; }
MNT="$(where)"
if [ -n "$MNT" ]; then MOUNTED=1; else diskutil mount "$DEV" >/dev/null; MNT="$(where)"; fi
OC="$MNT/EFI/OC"
done_() { sync; [ "$MOUNTED" = 1 ] || diskutil unmount "$DEV" >/dev/null 2>&1 || true; }
trap done_ EXIT
[ -n "$MNT" ] && [ -f "$OC/config.plist" ] || die "no OpenCore config.plist on $DEV"

if [ "$MODE" = --status ]; then
  patch_plist "$OC/config.plist" --status
  if [ -f "$OC/ACPI/SSDT-BATT-FULL.aml" ]; then echo "  SSDT on the ESP            : $(sha "$OC/ACPI/SSDT-BATT-FULL.aml" | cut -c1-12)"; else echo "  SSDT on the ESP            : absent"; fi
  flags --status; exit 0
fi

[ "$(plutil -extract Misc.Security.Vault raw -o - "$OC/config.plist")" = Optional ] || die "OpenCore vault is on"
[ "$(df -k "$MNT" | awk 'NR==2 {print $4}')" -ge 4096 ] || die "less than 4 MB free on the ESP"
USER_="${SUDO_USER:-$(id -un)}"; HOME_="$(dscl . -read "/Users/$USER_" NFSHomeDirectory | awk '{print $2}')"
BAK="$HOME_/Documents/EFI-backup-s4-alarms-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BAK"; cp "$OC/config.plist" "$BAK/config.plist"; chmod 600 "$BAK/config.plist"; chown -R "$USER_" "$BAK"
cmp -s "$OC/config.plist" "$BAK/config.plist" || die "the backup differs; nothing was changed"
echo "  backup: $BAK/config.plist"
if [ "$MODE" = --apply ]; then
  cp -X "$SSDT_SRC" "$OC/ACPI/SSDT-BATT-FULL.aml"; sync   # the table first: a config that names a missing file is an error
  [ "$(sha "$OC/ACPI/SSDT-BATT-FULL.aml")" = "$SSDT_SHA256" ] || die "the table on the ESP is damaged; config.plist was not changed"
fi
patch_plist "$OC/config.plist" "$MODE" || { cp "$BAK/config.plist" "$OC/config.plist"; sync; die "config.plist put back from the backup"; }
[ "$MODE" = --apply ] || rm -f "$OC/ACPI/SSDT-BATT-FULL.aml"
flags "$MODE"
echo "DONE: $MODE. Takes effect at the next boot."
