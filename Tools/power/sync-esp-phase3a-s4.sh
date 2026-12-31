#!/bin/sh
# Safe, SMBIOS-preserving staged Phase 3A (Bare-GOP macOS Tahoe S4 Hibernation) ESP sync & rollback script
# for Redmi Book Pro 15 2023 (AMD Ryzen 7 7840HS / Phoenix, BIOS XMCC2209, OpenCore 1.0.8).
#
# Phase 3A isolates the non-GPU S4 hibernation stack using PhxAMDFB in pure UEFI GOP mode
# (-phxbringupoff -phxacceloff + /Users/Shared/gpu/phxboot-off; NO -phxfboff because Apple's
# bare IONDRVFramebuffer/.Display_boot hardcodes kIOPMPreventSystemSleep=0x8010 in initForPM):
#   1. Installs verified official HibernationFixup 1.5.4 (RELEASE) right after Lilu.kext (MinKernel=25.0.0)
#   2. Adds 1-byte com.apple.driver.AppleACPIPlatform _S4 patch (shrb $3 -> $4 in resolveSystemStateSupport;
#      avoids injecting a fake _S3 method into ACPI)
#   3. Enables Kernel->Quirks->DisableRtcChecksum=True, Misc->Boot->HibernateMode=NVRAM, HibernateSkipsPicker=True
#   4. Keeps Booter->Quirks->DiscardHibernateMap=False initially (--discard-map-true switches to True on handoff panic)
#   5. Appends Phase 3A boot-args: hbfx-ahbm=65 -hbfxdbg -phxbringupoff -phxacceloff (drops -phxfboff)
#
# Leaves PlatformInfo (SMBIOS), DeviceProperties (GPP6/WLAN L1.2), ACPI, PhxBringup.kext (b43),
# and all other NVRAM keys byte-for-byte untouched. Always keep a fallback USB EFI ready.
#
# Usage:
#   sudo sh Tools/power/sync-esp-phase3a-s4.sh --apply            # Stage Phase 3A (DiscardHibernateMap=False)
#   sudo sh Tools/power/sync-esp-phase3a-s4.sh --discard-map-true # Fallback if boot.efi->XNU handoff panics
#   sudo sh Tools/power/sync-esp-phase3a-s4.sh --rollback         # Cleanly revert Phase 3A on live ESP
#   sudo sh Tools/power/sync-esp-phase3a-s4.sh --status           # Read-only Phase 3A status on live ESP (no SMBIOS)
#   sh Tools/power/sync-esp-phase3a-s4.sh --test-file <plist> <mode>
set -eu
export COPYFILE_DISABLE=1

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
HBFX_SRC="$SCRIPT_DIR/phase3a/HibernationFixup.kext"
HBFX_EXPECTED_BIN_SHA256="b188829df4a24da1122e843bc1c7442681742bb42a34120226d692dbd4294630"
HBFX_EXPECTED_TREE_SHA256="879788603909a1055689c65ff697b986760b0ff25539b1b28b5c03ccdf156c79"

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
  --apply|--discard-map-true|--rollback|--status) ;;
  *)
    echo "Usage: sudo sh $0 --apply | --discard-map-true | --rollback | --status" >&2
    echo "       sh $0 --test-file <copy-of-config.plist> <mode>" >&2
    exit 1
    ;;
esac

tree_sha256() {
  (cd "$1" && find . -type f ! -name '._*' | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 "$f"; done | shasum -a 256 | awk '{print $1}')
}

verify_hbfx_bundle() {
  bundle="$1"
  bin="$bundle/Contents/MacOS/HibernationFixup"
  if [ ! -f "$bin" ]; then
    echo "ERROR: HibernationFixup binary missing at $bin" >&2
    exit 1
  fi
  got_bin="$(shasum -a 256 "$bin" | awk '{print $1}')"
  if [ "$got_bin" != "$HBFX_EXPECTED_BIN_SHA256" ]; then
    echo "ERROR: HibernationFixup binary SHA-256 mismatch: got $got_bin expected $HBFX_EXPECTED_BIN_SHA256" >&2
    exit 1
  fi
  got_tree="$(tree_sha256 "$bundle")"
  if [ "$got_tree" != "$HBFX_EXPECTED_TREE_SHA256" ]; then
    echo "ERROR: HibernationFixup bundle tree SHA-256 mismatch: got $got_tree expected $HBFX_EXPECTED_TREE_SHA256" >&2
    exit 1
  fi
}

patch_plist() {
  target_plist="$1"
  mode="$2"
  python3 - "$target_plist" "$mode" <<'PY'
import copy, hashlib, plistlib, sys

path, mode = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    cfg = plistlib.load(f)

APPLE_BOOT_GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
HBFX_BUNDLE = "HibernationFixup.kext"
ACPI_PATCH_ID = "com.apple.driver.AppleACPIPlatform"
ACPI_FIND = bytes.fromhex("89c1c0e90380e101a8010fb6c9ba010000000f44d1")
ACPI_REPLACE = bytes.fromhex("89c1c0e90480e101a8010fb6c9ba010000000f44d1")
ACPI_COMMENT = "Phase3A | AppleACPIPlatform | Allow S4 sleep without fake _S3 (shrb $3 -> $4 in resolveSystemStateSupport) | 26.x"
PHASE3A_ARGS = ["hbfx-ahbm=65", "-hbfxdbg", "-phxbringupoff", "-phxacceloff"]
PHASE3A_LEGACY_STRIP = {"-phxfboff"}

def section_hash(obj):
    return hashlib.sha256(plistlib.dumps(obj, sort_keys=True)).hexdigest()

def nvram_without_boot_args(nv):
    nv_copy = copy.deepcopy(nv)
    add_7c43 = nv_copy.get("Add", {}).get(APPLE_BOOT_GUID)
    if isinstance(add_7c43, dict):
        add_7c43.pop("boot-args", None)
    return nv_copy

def print_status(c, label):
    k_add = c.get("Kernel", {}).get("Add", [])
    hbfx_idx = [i for i, k in enumerate(k_add) if k.get("BundlePath") == HBFX_BUNDLE]
    k_patch = c.get("Kernel", {}).get("Patch", [])
    acpi_idx = [i for i, p in enumerate(k_patch) if p.get("Identifier") == ACPI_PATCH_ID and p.get("Find") == ACPI_FIND]
    kq = c.get("Kernel", {}).get("Quirks", {})
    mb = c.get("Misc", {}).get("Boot", {})
    bq = c.get("Booter", {}).get("Quirks", {})
    ba = c.get("NVRAM", {}).get("Add", {}).get(APPLE_BOOT_GUID, {}).get("boot-args", "")
    print(f"=== {label} ===")
    print(f"  HibernationFixup.kext in Kernel.Add : indices={hbfx_idx} enabled={[k_add[i].get('Enabled') for i in hbfx_idx]}")
    print(f"  AppleACPIPlatform _S4 Kernel.Patch  : indices={acpi_idx} enabled={[k_patch[i].get('Enabled') for i in acpi_idx]}")
    print(f"  Kernel.Quirks.DisableRtcChecksum    : {kq.get('DisableRtcChecksum')}")
    print(f"  Misc.Boot.HibernateMode             : {mb.get('HibernateMode')}")
    print(f"  Misc.Boot.HibernateSkipsPicker      : {mb.get('HibernateSkipsPicker')}")
    print(f"  Booter.Quirks.DiscardHibernateMap   : {bq.get('DiscardHibernateMap')}")
    print(f"  NVRAM.Add boot-args                 : {ba}")

if mode == "--status":
    print_status(cfg, f"Phase 3A Status ({path})")
    sys.exit(0)

# Invariance guards (SMBIOS, DeviceProperties, ACPI, non-boot-args NVRAM)
pi_before = section_hash(cfg.get("PlatformInfo", {}))
dp_before = section_hash(cfg.get("DeviceProperties", {}))
acpi_before = section_hash(cfg.get("ACPI", {}))
nv_other_before = section_hash(nvram_without_boot_args(cfg.get("NVRAM", {})))

k_add = cfg.setdefault("Kernel", {}).setdefault("Add", [])
k_patch = cfg.setdefault("Kernel", {}).setdefault("Patch", [])
kq = cfg.setdefault("Kernel", {}).setdefault("Quirks", {})
mb = cfg.setdefault("Misc", {}).setdefault("Boot", {})
bq = cfg.setdefault("Booter", {}).setdefault("Quirks", {})
add_7c43 = cfg.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault(APPLE_BOOT_GUID, {})

cur_tokens = add_7c43.get("boot-args", "").split()

if mode in ("--apply", "--discard-map-true"):
    # 1. Insert/update HibernationFixup.kext immediately after Lilu.kext
    hbfx_entry = {
        "Arch": "x86_64",
        "BundlePath": HBFX_BUNDLE,
        "Comment": "HibernationFixup 1.5.4 (RELEASE) - Phase 3A S4 NVRAM RTC persistence & PCIe dehibernate fix (hbfx-ahbm=65; off: -hbfxoff)",
        "Enabled": True,
        "ExecutablePath": "Contents/MacOS/HibernationFixup",
        "MaxKernel": "",
        "MinKernel": "25.0.0",
        "PlistPath": "Contents/Info.plist",
    }
    k_add[:] = [k for k in k_add if k.get("BundlePath") != HBFX_BUNDLE]
    lilu_idx = next((i for i, k in enumerate(k_add) if k.get("BundlePath") == "Lilu.kext"), None)
    assert lilu_idx is not None, "ABORT: Lilu.kext not found in Kernel.Add!"
    k_add.insert(lilu_idx + 1, hbfx_entry)

    # 2. Append/update 1-byte AppleACPIPlatform _S4 patch
    acpi_entry = {
        "Arch": "x86_64",
        "Base": "",
        "Comment": ACPI_COMMENT,
        "Count": 1,
        "Enabled": True,
        "Find": ACPI_FIND,
        "Identifier": ACPI_PATCH_ID,
        "Limit": 0,
        "Mask": b"",
        "MaxKernel": "25.99.99",
        "MinKernel": "25.0.0",
        "Replace": ACPI_REPLACE,
        "ReplaceMask": b"",
        "Skip": 0,
    }
    k_patch[:] = [
        p for p in k_patch
        if not (p.get("Identifier") == ACPI_PATCH_ID and p.get("Find") == ACPI_FIND)
    ]
    k_patch.append(acpi_entry)

    # 3. Quirks & HibernateMode
    kq["DisableRtcChecksum"] = True
    mb["HibernateMode"] = "NVRAM"
    mb["HibernateSkipsPicker"] = True
    bq["DiscardHibernateMap"] = (mode == "--discard-map-true")

    # 4. Append Phase 3A boot-args idempotently (and strip legacy -phxfboff if present)
    cur_tokens = [t for t in cur_tokens if t not in PHASE3A_LEGACY_STRIP]
    for tok in PHASE3A_ARGS:
        if tok not in cur_tokens:
            cur_tokens.append(tok)
    add_7c43["boot-args"] = " ".join(cur_tokens)

elif mode == "--rollback":
    # 1. Remove HibernationFixup.kext from Kernel.Add
    k_add[:] = [k for k in k_add if k.get("BundlePath") != HBFX_BUNDLE]

    # 2. Remove Phase 3A AppleACPIPlatform _S4 patch
    k_patch[:] = [
        p for p in k_patch
        if not (p.get("Identifier") == ACPI_PATCH_ID and p.get("Find") == ACPI_FIND)
    ]

    # 3. Restore baseline Quirks & HibernateMode
    kq["DisableRtcChecksum"] = False
    mb["HibernateMode"] = "None"
    mb["HibernateSkipsPicker"] = False
    bq["DiscardHibernateMap"] = False

    # 4. Strip only Phase 3A boot-args tokens (including legacy -phxfboff)
    phase3a_set = set(PHASE3A_ARGS) | PHASE3A_LEGACY_STRIP
    add_7c43["boot-args"] = " ".join(t for t in cur_tokens if t not in phase3a_set)

pi_after = section_hash(cfg.get("PlatformInfo", {}))
dp_after = section_hash(cfg.get("DeviceProperties", {}))
acpi_after = section_hash(cfg.get("ACPI", {}))
nv_other_after = section_hash(nvram_without_boot_args(cfg.get("NVRAM", {})))

assert pi_before == pi_after, "ABORT: PlatformInfo unexpectedly changed!"
assert dp_before == dp_after, "ABORT: DeviceProperties unexpectedly changed!"
assert acpi_before == acpi_after, "ABORT: ACPI unexpectedly changed!"
assert nv_other_before == nv_other_after, "ABORT: Non-boot-args NVRAM unexpectedly changed!"

with open(path, "wb") as f:
    plistlib.dump(cfg, f, sort_keys=True)

print_status(cfg, f"Patched {path} ({mode})")
print("Verified unchanged: PlatformInfo (SMBIOS), DeviceProperties, ACPI, and all other NVRAM keys.")
PY
  if [ "$mode" != "--status" ]; then
    plutil -lint "$target_plist"
  fi
}

if [ -n "$TEST_FILE" ]; then
  if [ "$MODE" = "--apply" ] || [ "$MODE" = "--discard-map-true" ]; then
    verify_hbfx_bundle "$HBFX_SRC"
    echo "Verified staged HibernationFixup 1.5.4 RELEASE bundle checksum."
  fi
  patch_plist "$TEST_FILE" "$MODE"
  exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run with sudo so disk0s1 (ESP) can be mounted safely." >&2
  exit 1
fi

if [ "$MODE" = "--apply" ] || [ "$MODE" = "--discard-map-true" ]; then
  verify_hbfx_bundle "$HBFX_SRC"
fi

ESP_DEV="disk0s1"
WAS_MOUNTED=0
MNT="$(mount | awk -v d="/dev/$ESP_DEV" '$1 == d { sub(/^[^ ]+ on /, ""); sub(/ \(.*/, ""); print; exit }')"
if [ -n "$MNT" ]; then
  WAS_MOUNTED=1
else
  diskutil mount "$ESP_DEV" >/dev/null
  MNT="$(mount | awk -v d="/dev/$ESP_DEV" '$1 == d { sub(/^[^ ]+ on /, ""); sub(/ \(.*/, ""); print; exit }')"
fi

if [ -z "$MNT" ] || [ ! -f "$MNT/EFI/OC/config.plist" ]; then
  echo "ERROR: ESP config.plist not found at ${MNT:-<unmounted>}/EFI/OC/config.plist" >&2
  exit 1
fi

cleanup() {
  sync 2>/dev/null || true
  if [ "$WAS_MOUNTED" -eq 0 ] && [ -n "$MNT" ]; then
    diskutil unmount "$ESP_DEV" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

ESP_CFG="$MNT/EFI/OC/config.plist"
ESP_KEXTS="$MNT/EFI/OC/Kexts"
ESP_HBFX="$ESP_KEXTS/HibernationFixup.kext"

if [ "$MODE" = "--status" ]; then
  patch_plist "$ESP_CFG" --status
  if [ -d "$ESP_HBFX" ]; then
    echo "  ESP HibernationFixup.kext on disk   : PRESENT (tree_sha256=$(tree_sha256 "$ESP_HBFX"))"
  else
    echo "  ESP HibernationFixup.kext on disk   : absent"
  fi
  if [ -f "$ESP_KEXTS/PhxBringup.kext/Contents/MacOS/PhxBringup" ]; then
    echo "  ESP PhxBringup.kext UUID            : $(dwarfdump --uuid "$ESP_KEXTS/PhxBringup.kext/Contents/MacOS/PhxBringup" 2>/dev/null | awk '{print $2}')"
  fi
  exit 0
fi

# Safety guards before modifying ESP
VAULT="$(plutil -extract Misc.Security.Vault raw -o - "$ESP_CFG")"
if [ "$VAULT" != "Optional" ]; then
  echo "ERROR: OpenCore Misc.Security.Vault=$VAULT (expected Optional); aborting." >&2
  exit 1
fi
FREE_KB="$(df -k "$MNT" | awk 'NR==2 {print $4}')"
if [ "${FREE_KB:-0}" -lt 4096 ]; then
  echo "ERROR: less than 4 MB free on ESP (${FREE_KB:-0} KB); aborting." >&2
  exit 1
fi

# Timestamped private backup of live ESP config.plist
TS="$(date '+%Y%m%d-%H%M%S')"
BAK="$REAL_HOME/Documents/EFI-backup-phase3a-$TS"
mkdir -p "$BAK"
cp -p "$ESP_CFG" "$BAK/config.plist"
chmod 600 "$BAK/config.plist"
chown -R "$REAL_USER" "$BAK" 2>/dev/null || true
echo "Backed up live ESP config.plist to: $BAK/config.plist (mode 600)"

if [ "$MODE" = "--apply" ] || [ "$MODE" = "--discard-map-true" ]; then
  rm -rf "${ESP_HBFX}.tmp"
  cp -RX "$HBFX_SRC" "${ESP_HBFX}.tmp"
  verify_hbfx_bundle "${ESP_HBFX}.tmp"
  rm -rf "$ESP_HBFX"
  mv "${ESP_HBFX}.tmp" "$ESP_HBFX"
  verify_hbfx_bundle "$ESP_HBFX"
  echo "Installed & checksum-verified HibernationFixup.kext 1.5.4 on ESP."
  patch_plist "$ESP_CFG" "$MODE"
  sync
  echo ""
  echo "DONE ($MODE). Next steps for Phase 3A Bare-GOP S4 test:"
  echo "  1. Pause phxboot.sh cleanly:  sudo touch /Users/Shared/gpu/phxboot-off"
  echo "  2. Reboot into bare GOP (fallback USB EFI ready)."
  echo "  3. Verify HibernationFixup loaded & Phx* NOT loaded, save pmset, then test S4."
  echo "  Rollback anytime: sudo sh Tools/power/sync-esp-phase3a-s4.sh --rollback && sudo rm -f /Users/Shared/gpu/phxboot-off"
elif [ "$MODE" = "--rollback" ]; then
  patch_plist "$ESP_CFG" --rollback
  rm -rf "$ESP_HBFX" "${ESP_HBFX}.tmp"
  sync
  echo "Removed HibernationFixup.kext from ESP and restored baseline config.plist."
  echo "Remember to re-enable 780M boot if paused: sudo rm -f /Users/Shared/gpu/phxboot-off"
fi
