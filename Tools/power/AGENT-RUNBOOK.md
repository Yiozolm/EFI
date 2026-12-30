# Agent Runbook — Power Optimization & A/B Audit (Redmi Book Pro 15 2023)

> **Audience:** Another AI coding/ops agent running directly on the target **Redmi Book Pro 15 2023 (Ryzen 7 7840HS + Radeon 780M `nullarc`, macOS Tahoe 26.7.3)** laptop.
> **Goal:** Safely apply the EFI and macOS userland power optimizations in this repository, measure live idle battery power before and after, and identify any remaining hardware/driver power sinks (`nullarc` GFXOFF/SMU, `VoodooI2C` polling, `ACAD`, Wi-Fi, or unmapped PCIe devices).

---

## 0. Hard Safety Rules (DO NOT VIOLATE)

1. **NEVER wipe, overwrite with blanks, print in full, or commit private SMBIOS values** (`SystemSerialNumber`, `MLB`, `SystemUUID`, `ROM`). Always patch the live ESP's `config.plist` **in-place** (keeping its existing `PlatformInfo/Generic` intact) and verify `SystemSerialNumber` is non-empty before and after.
2. **NEVER modify the Sealed System Volume (SSV), OCLP-CustoMac Modern Wi-Fi root patches, or `/Users/Shared/gpu/` (`nullarc`)** during this runbook.
3. **NEVER assume `disk0s1` or `/Volumes/EFI`.** Dynamically discover the internal physical NVMe disk's `EFI` partition and its actual `Mount Point`.
4. **ALWAYS back up the live ESP's `config.plist`** to `~/Documents/EFI-backup-power/` (mode `600`, outside git) before editing, and **remind the user to keep a known-good EFI copy on a USB stick** before rebooting.
5. **ALWAYS run `plutil -lint` and verify every enabled kext exists on the live ESP** before unmounting ESP.
6. **Measure BEFORE and AFTER** with `Tools/power/power-audit.sh` at the same brightness on battery so every optimization is verified with real Watts.

---

## Phase 1 — Sync Repo & Inspect Live ESP

1. Ensure the repo checkout on this Mac is up to date on `nullarc-native-mode` (must include `Tools/power/`):
   ```bash
   git status --short
   git pull --ff-only
   ls -la Tools/power/
   ```
2. Discover the **internal physical** disk's `EFI` partition (look for `internal, physical`, KIOXIA BG5 — do **not** pick an external USB drive or synthesized APFS container):
   ```bash
   diskutil list
   ```
3. Set `ESP_DEV` to the real internal EFI slice (e.g. `disk0s1` or `disk1s1`), mount it, and resolve its **actual** mount point (which might be `/Volumes/EFI`, `/Volumes/EFI 1`, `/Volumes/SYSTEM`, `/Volumes/NO NAME`, etc.):
   ```bash
   ESP_DEV="diskXsY"   # REPLACE with the real internal EFI identifier from `diskutil list`
   sudo diskutil mount "$ESP_DEV"
   ESP_MNT="$(diskutil info "$ESP_DEV" | awk -F': *' '/Mount Point/{print $2}')"
   echo "ESP_MNT=$ESP_MNT"
   ls -la "$ESP_MNT/EFI/OC/config.plist"
   ```
   - **Gate:** Stop and verify with the user if `"$ESP_MNT/EFI/OC/config.plist"` does not exist or if multiple OpenCore ESPs exist.

---

## Phase 2 — Patch Live ESP `config.plist` In-Place (Zero SMBIOS Risk)

1. Back up the live `config.plist` (outside git, mode `600`):
   ```bash
   BK="$HOME/Documents/EFI-backup-power"
   mkdir -p "$BK"
   chmod 700 "$BK"
   cp -p "$ESP_MNT/EFI/OC/config.plist" "$BK/config.plist.orig"
   chmod 600 "$BK/config.plist.orig"
   ```
2. Ensure the power-related ACPI table and kexts are physically present on the live ESP (copy from this repo if missing):
   ```bash
   cp -p EFI/OC/ACPI/SSDT-PCI-PM.aml "$ESP_MNT/EFI/OC/ACPI/"
   for k in ECEnabler.kext AMDRyzenCPUPowerManagement.kext SMCAMDProcessor.kext; do
     rm -rf "$ESP_MNT/EFI/OC/Kexts/$k"
     cp -a "EFI/OC/Kexts/$k" "$ESP_MNT/EFI/OC/Kexts/"
   done
   ```
3. Apply the power/debug edits directly to `"$ESP_MNT/EFI/OC/config.plist"` (preserving SMBIOS and all other machine-local settings):
   ```bash
   python3 -I - "$ESP_MNT/EFI/OC/config.plist" "$ESP_MNT/EFI/OC/ACPI" "$ESP_MNT/EFI/OC/Kexts" <<'PY'
   import pathlib, plistlib, sys

   cfg_path = pathlib.Path(sys.argv[1])
   acpi_dir = pathlib.Path(sys.argv[2])
   kexts_dir = pathlib.Path(sys.argv[3])
   cfg = plistlib.loads(cfg_path.read_bytes())

   # Safety: record whether SMBIOS was populated before
   gen = cfg.get("PlatformInfo", {}).get("Generic", {})
   serial_before = gen.get("SystemSerialNumber", "")

   # 1. Register and enable SSDT-PCI-PM.aml (OEM-audited Darwin disable for unused PCIe endpoints)
   aadd = cfg["ACPI"]["Add"]
   pm_ssdt = next((a for a in aadd if a.get("Path") == "SSDT-PCI-PM.aml"), None)
   if pm_ssdt is None:
       pm_ssdt = {"Path": "SSDT-PCI-PM.aml"}
       aadd.append(pm_ssdt)
   pm_ssdt["Enabled"] = True
   pm_ssdt["Comment"] = "OEM-audited Darwin disable: DEV0/MP2C (_STA+_DSM) and XHC1/XHC4/HDAU/ACP (_DSM)"

   # 2. Register and enable AMDRyzenCPUPowerManagement.kext + SMCAMDProcessor.kext (3.52.1) after VirtualSMC.kext
   kadd = cfg["Kernel"]["Add"]

   def upsert_kext(bundle, arch, exe, comment, insert_after=None, insert_before=None):
       idx = next((i for i, k in enumerate(kadd) if k.get("BundlePath") == bundle), None)
       entry = kadd.pop(idx) if idx is not None else {
           "Arch": arch,
           "BundlePath": bundle,
           "ExecutablePath": exe,
           "MaxKernel": "",
           "MinKernel": "",
           "PlistPath": "Contents/Info.plist",
       }
       entry["Arch"] = arch
       entry["Enabled"] = True
       entry["Comment"] = comment
       if insert_before:
           pos = next((i for i, k in enumerate(kadd) if k.get("BundlePath") == insert_before), None)
           assert pos is not None, f"{insert_before} missing in Kernel/Add"
           kadd.insert(pos, entry)
       elif insert_after:
           pos = next((i for i, k in enumerate(kadd) if k.get("BundlePath") == insert_after), None)
           assert pos is not None, f"{insert_after} missing in Kernel/Add"
           kadd.insert(pos + 1, entry)
       else:
           kadd.append(entry)

   upsert_kext(
       "AMDRyzenCPUPowerManagement.kext",
       "x86_64",
       "Contents/MacOS/AMDRyzenCPUPowerManagement",
       "DrogaBox 3.52.1 - AMD Zen 4 Phoenix CC6 deep idle, CPPC/EPP, package power telemetry (Tahoe 26.7.3)",
       insert_after="VirtualSMC.kext",
   )
   upsert_kext(
       "SMCAMDProcessor.kext",
       "x86_64",
       "Contents/MacOS/SMCAMDProcessor",
       "DrogaBox 3.52.1 - VirtualSMC sensor plugin for AMDRyzenCPUPowerManagement",
       insert_after="AMDRyzenCPUPowerManagement.kext",
   )

   # 3. Enable ECEnabler.kext and place it immediately before SMCBatteryManager.kext
   upsert_kext(
       "ECEnabler.kext",
       "Any",
       "Contents/MacOS/ECEnabler",
       "ECEnabler 1.0.6 - 16-bit EC field reads for battery (load before SMCBatteryManager)",
       insert_before="SMCBatteryManager.kext",
   )

   # 4. Trim runtime debug flags from boot-args while keeping all functional flags
   # IMPORTANT: NEVER drop phxdebug=1 on nullarc! PhxBringup.kext gates all phxctl/mesboot/bringup5.sh
   # GPU bring-up and SMU power-control RPCs on phxdebug=1 (returns 0xe00002c7 without it, causing M2 fallback).
   nv = cfg["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"]
   drop_exact = {"-v", "keepsyms=1", "debug=0x100"}
   tokens = nv.get("boot-args", "").split()
   kept = [t for t in tokens if t not in drop_exact and not t.startswith("msgbuf=")]
   if "phxdebug=1" not in kept:
       kept.append("phxdebug=1")
   nv["boot-args"] = " ".join(kept)

   # 5. Disable OpenCore debug file logging
   dbg = cfg["Misc"]["Debug"]
   dbg["AppleDebug"] = False
   dbg["Target"] = 0

   # Validate every enabled ACPI table and kext actually exists on the live ESP
   for a in aadd:
       if a.get("Enabled"):
           ap = acpi_dir / a["Path"]
           assert ap.is_file(), f"Missing ACPI table on ESP: {ap}"

   enabled = [k["BundlePath"] for k in kadd if k.get("Enabled")]
   assert enabled.index("Lilu.kext") < enabled.index("VirtualSMC.kext") < enabled.index("AMDRyzenCPUPowerManagement.kext") < enabled.index("SMCAMDProcessor.kext")
   assert enabled.index("Lilu.kext") < enabled.index("ECEnabler.kext") < enabled.index("SMCBatteryManager.kext")
   assert not ({"itlwm.kext", "AirportItlwm.kext"} <= set(enabled)), "Both Wi-Fi drivers enabled!"
   for k in kadd:
       if k.get("Enabled"):
           bp = kexts_dir / k["BundlePath"]
           assert bp.is_dir(), f"Missing kext dir on ESP: {bp}"
           assert (bp / k["PlistPath"]).is_file(), f"Missing Info.plist: {bp}"
           if k.get("ExecutablePath"):
               assert (bp / k["ExecutablePath"]).is_file(), f"Missing executable: {bp / k['ExecutablePath']}"

   # Confirm SMBIOS untouched
   assert cfg["PlatformInfo"]["Generic"].get("SystemSerialNumber", "") == serial_before
   cfg_path.write_bytes(plistlib.dumps(cfg))
   print("Patched OK")
   print("  boot-args:", nv["boot-args"])
   print("  AppleDebug:", dbg["AppleDebug"], "Target:", dbg["Target"])
   print("  SMBIOS present:", bool(serial_before))
   PY
   plutil -lint "$ESP_MNT/EFI/OC/config.plist"
   diskutil unmount "$ESP_DEV"
   ```
4. **Pause for user reboot:** Ask the user to confirm they have a fallback USB EFI and **reboot** into macOS so `SSDT-PCI-PM.aml`, `AMDRyzenCPUPowerManagement.kext`, `SMCAMDProcessor.kext`, `ECEnabler.kext`, and the trimmed `boot-args` take effect.

---

## Phase 3 — Capture Baseline Power Audit (On Battery!)

After reboot, ask the user to **unplug AC power**, close heavy apps/browser tabs, note screen brightness (e.g. 50%), wait 1–2 minutes at an idle desktop, and run:

```bash
sudo bash Tools/power/power-audit.sh
```

Inspect the saved `~/Documents/power-audit-*.log` and record these **Baseline** numbers:
- `Computed battery power`: `___ W`
- `ExternalConnected` while unplugged: `No` (expected) or `Yes` (**BUG: ACPI `\_SB.ACAD._PSR` needs `SSDT-ADP1`**)
- `kmutil showloaded`: confirm `ECEnabler`, `SMCBatteryManager`, `AMDRyzenCPUPowerManagement`, and `SMCAMDProcessor` are loaded
- `PhxBringup`: confirm `phx-debug` is `Yes` (required for `nullarc` `phxctl`/`mesboot` bring-up & SMU power control), and record `0xec48` (MGCG/FGCG), SMU clocks, and `debug.phxfb_vbl_staged`
- `AMDRyzenCPUPowerManagement`: record `pkg_power_w`, `pkg_temp_c`, `cc6_on`, `cppc_active`, `epp`
- `USB Controllers`: confirm `XHC1` and `XHC4` are no longer stuck at `kPowerStateOn` (disabled by `SSDT-PCI-PM.aml`)
- Wallpaper status: `DYNAMIC/AERIAL` vs `static`
- `NVMeFix` APST enabled?
- `top -o idlew` top 5 wakeup processes & total idle wakeups
- `powermetrics`: CPU package power / frequency / C-state residency / interrupt rate
- `launchd` scan: check whether `fairplayd`, `lskdd`, `prngseedd`, `AppSSODaemon`, `audiomxd`, or `PerfPowerServices` are crash-looping or burning CPU

---

## Phase 4 — Apply Userland Power Optimizations

1. Preview first:
   ```bash
   sudo bash Tools/power/tune-macos-power.sh --dry-run
   ```
2. Apply (pass `--quiet-respawn` **only if** Phase 3 logs showed `fairplayd` / `lskdd` / `prngseedd` / `AppSSODaemon` respawning every 10 s):
   ```bash
   # Standard apply:
   sudo bash Tools/power/tune-macos-power.sh --apply

   # Or if 10 s respawn loops were confirmed in Phase 3:
   # sudo bash Tools/power/tune-macos-power.sh --apply --quiet-respawn
   ```
3. Verify the native helpers (`panel-rate`, `amd-cpu-pm`) and battery-saver daemon:
   ```bash
   # Check what refresh rates nullarc/PhxAMDFB exposes to CoreGraphics:
   /usr/local/libexec/redmibook-panel-rate status

   # Check AMDRyzenCPUPowerManagement telemetry (CC6, CPPC/EPP, pkg power):
   /usr/local/libexec/redmibook-amd-cpu-pm status

   # Wait ~45 s on battery (30 s debounce) or force immediate evaluation:
   sudo /usr/local/libexec/redmibook-battery-saver --event
   sudo /usr/local/libexec/redmibook-battery-saver --status 25
   ```
   - Confirm `state=save` when on battery.
   - Confirm `gpu_cg_active=1` (`0xec48` bits `0x0726` cleared), `gpu_smu_profile=save`, `debug.phxfb_vbl_staged=0`, and `amd_cpu_pm` shows `cc6_on=1 cppc_active=1 epp=240`.
   - Check if `panel-rate` switched `120 Hz -> 60 Hz` (if `nullarc` only exposes a single mode, `panel-rate` logs `skipped` cleanly — note this in your report).
4. Optional AWDL check: if Phase 3 showed `awdl0` active and high Wi-Fi/kernel wakeups, test setting `awdl=1` in `/private/var/db/redmibook-power/conf`, then run `sudo /usr/local/libexec/redmibook-battery-saver --event`.

---

## Phase 5 — Capture Post-Optimization Audit & Diagnose Remaining Drain

Keep AC **unplugged** at the **same brightness**, idle 1–2 minutes, and run:

```bash
sudo bash Tools/power/power-audit.sh
```

Present a **Before vs. After table** to the user:
- Live battery draw (W) & estimated battery runtime (72 Wh / W)
- CPU% and top `idlew` wakeup rate
- Display refresh rate & wallpaper mode
- Any remaining top power/wakeup offenders

### Next-Step Diagnosis Decision Tree (if idle draw is STILL > 10–12 W)

Run these quick **read-only A/B probes** so the user knows the exact watt share of each hardware subsystem:

1. **Wi-Fi A/B probe (60 s)**: Turn Wi-Fi OFF in Control Center, wait 30 s, read battery Watts from `ioreg -r -c AppleSmartBattery -d 1`, then turn Wi-Fi back ON. This isolates `AirportItlwm-Tahoe` + AX210 power draw.
2. **Display-sleep ("Dark Idle") probe (60 s)**: Run `pmset displaysleepnow` while logging battery Watts every 5 s for 60 s to `/tmp/dark-watts.log`, then wake screen and read `/tmp/dark-watts.log`:
   ```bash
   (for i in $(seq 1 12); do
      date +%H:%M:%S
      ioreg -r -c AppleSmartBattery -d 1 | grep -E '"(Voltage|InstantAmperage|ExternalConnected)"'
      sleep 5
    done) > /tmp/dark-watts.log &
   pmset displaysleepnow
   ```
   - If dark-idle wattage drops only ~1–3 W and stays > 8–12 W, the main drain is **hardware/driver level** (not screen/userland):
     - **`nullarc` / `PhxBringup`**: GC 11.0.1 MGCG+FGCG clock gating and SMU 13.0.4 tri-clock caps are already active via `battery-saver-agent`; inspect `Yiozolm/nullarc` for enabling true Phoenix **GFXOFF** (zero-volt rail power gating) and stopping idle `hangTick`/VBL timers inside `PhxBringup::setPowerState(0)`.
     - **CPU boost / PPT limits**: `AMDRyzenCPUPowerManagement` 3.52.1 already handles CC6 + CPPC EPP; check whether battery workloads still spike turbo (`setCPBState` / `setCppcPerfLimits` / SMU PPT limits).
     - **`VoodooI2C` polling**: check `powermetrics` interrupts/wakeups for I2C/touchpad activity disrupting CC6 residency.
     - **Remaining PCIe D0 / ASPM & AC adapter**: verify whether disabled external PCIe endpoints (especially `GPP7.DEV0` `10ec:525a`) or unused HDA `00:08.1/00:00.6` (`14f1:1f86`) stay in D0 without ASPM L1/L1.2, and check `\_SB.ACAD._PSR` if `ExternalConnected` stayed `Yes` while unplugged.

---

## Phase 6 — Rollback & Recovery Commands

- **Instant kill switch (pause battery-saver daemon and restore GPU CG/SMU clocks, VBL, AMD CC6/EPP, 120 Hz, and normal background priority):**
  ```bash
  sudo touch /private/var/db/redmibook-power/off
  ```
- **Full rollback of all macOS userland changes:**
  ```bash
  sudo bash Tools/power/tune-macos-power.sh --rollback
  ```
- **Full rollback of ESP `config.plist`:**
  Mount `$ESP_DEV` and copy `~/Documents/EFI-backup-power/config.plist.orig` back to `"$ESP_MNT/EFI/OC/config.plist"`, verify `plutil -lint`, unmount, and reboot (or boot from the fallback USB EFI if macOS cannot boot after enabling `ECEnabler.kext`).
