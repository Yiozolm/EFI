# Redmi Book Pro 15 2023 (Ryzen 7 7840HS) — OpenCore EFI

OpenCore EFI configuration and macOS helper toolkit for the **Xiaomi Redmi Book Pro 15 2023** (AMD Ryzen 7 7840HS / Radeon 780M Phoenix APU) running **macOS Tahoe 26.7.3** with Metal 3 graphics acceleration via [nullarc (`redmibook-15bf`)](https://github.com/Yiozolm/nullarc/tree/redmibook-15bf).

Originally adapted from `firebat-u6c-hackintosh-efi` (Ryzen 7 H 255 / Radeon 780M, same Phoenix silicon), with all ACPI paths, USB maps, GPU bring-up parameters, and power controls tailored to this laptop's own DSDT and hardware.

> [!NOTE]
> - Chronological updates, migration history, and debugging notes: **[CHANGELOG.md](CHANGELOG.md)**
> - Battery tuning, live power auditing, and benchmarks: **[Tools/power/README.md](Tools/power/README.md)**

## Quick Specs

| Item | Value |
|---|---|
| **Laptop** | Xiaomi Redmi Book Pro 15 2023 |
| **CPU** | AMD Ryzen 7 7840HS (8C / 16T, Zen 4 Phoenix `19h/74h`) |
| **iGPU** | AMD Radeon 780M (`1002:15BF` rev C7, 512 MB UMA) |
| **Display** | 15.6" 3200×2000 @ 120 Hz eDP (hardware DRR 48–120 Hz via `PhxAMDFB`) |
| **Target macOS** | macOS Tahoe 26.7.3 (Darwin 25.x) |
| **SMBIOS** | `MacBookPro16,1` (blank serials in repo — generate your own) |
| **OpenCore** | OpenCore 1.0.8 `RELEASE` (`PickerMode = Builtin`) |
| **GPU Bring-up** | `PhxBringup.kext` build 44 (`Yiozolm/nullarc` `redmibook-15bf`) |

---

## Hardware Compatibility

| Component | Hardware | Status & Notes |
|---|---|---|
| **CPU** | Ryzen 7 7840HS (8C/16T) | ✅ Working — AMD Vanilla patches (8 cores) + `AMDRyzenCPUPowerManagement` / `SMCAMDProcessor` 3.52.1 (Zen 4 CC6 deep idle, CPPC/EPP, CPB & SMU STAPM/PPT thermal control, Phoenix PM Table `0x004C0007` telemetry). |
| **iGPU** | Radeon 780M (`1002:15BF`, 512 MB UMA) | ⚠️ Metal 3 GPU-composited desktop via `nullarc` (`redmibook-15bf`, `PhxBringup` build 44: SDMA0 idle 800 MHz / 0.70 V, 74 MiB dynamic TMR, GC 11.0.1 CGPG, IH v6.0 MSI fence IRQs, async BO retire, batched GPUVM `PTE_FRAG`, 18-firmware kernel snapshot S4 cold rebuild). No VCN hardware video decode/encode or external display output yet. |
| **Display** | 15.6" 3200×2000 120 Hz | ✅ Working — native `3200x2000@32` (DSC 1.1 + ODM 2:1), backlight PWM + Fn keys (`BrightnessKeys`), hardware DRR (48–120 Hz), flat GART zero-copy scanout, demand-driven VBL, and S4 kernel 120 Hz panel restore via `PhxAMDFB`. |
| **Wi-Fi** | Intel AX210 (`8086:2725`, swapped from stock MT7922) | ✅ Working — native `Wi-Fi` (`en0`) via `AirportItlwm-Tahoe` 2.0.0 (`-itlwmhe -itlwmbf`, 802.11ax HE/BF enabled) + `IOSkywalkFamily`/`IO80211FamilyLegacy` + OCLP-CustoMac 3.0.3 *Modern Wi-Fi* root patch; PCIe `CLKREQ#` + LTR + ASPM L1.2 enabled. (`itlwm` 2.3.0 + `NullEthernet`/`SSDT-RMNE` archived in `Tools/backup/` as offline fallback.) |
| **Bluetooth** | Intel AX210 (`8087:0032`, `GP17.XHC0` port 5) | ✅ Working — USB transport via `XHCILagFix` 0.2.0 + `IntelBluetoothFirmware` / `IntelBTPatcher` 2.5.3 + `BlueToolFixup` 2.7.6 (Tahoe hotfix). |
| **NVMe SSD** | KIOXIA BG5 `KBG50ZNV512G` (`1E0F:000C`) | ✅ Working — `NVMeFix` 1.1.4 + PCIe ASPM L1. |
| **Touchpad** | ELAN2310 I2C (`I2CA.TPD0`, `AMDI0010` + `AMDI0030` pin 8) | ✅ Working in **native GPIO interrupt mode (0 Hz idle)** — `VoodooGPIO` 1.2.0 (`Tools/voodoogpio-amd/`, Phoenix `AMDI0030` IRQ 7 fix) + `VoodooI2C` 2.9.1 + `VoodooI2CHID` (`SSDT-TPD0` / `_CRS→XCRS` disabled; `-vgpioamdoff -vi2c-force-polling` instant fallback to gated polling). |
| **Keyboard** | PS/2 `FUJ7401` (`KBC0`) | ✅ Working — `VoodooPS2Controller` / `VoodooPS2Keyboard` 2.3.8 + `Fn+K` hardware thermal mode cycling (Quiet 15W / Balanced 45W / Turbo 54W via `SSDT-FN-KEYS`). |
| **USB Ports** | 1× USB-A + 2× USB-C (`GP17.XHC0` / `GP19.XHC3`) + internal `GP17.XHC1` | ✅ Mapped via `USBToolBox` 1.2.0 + `UTBMap` + dual-mode `XHCILagFix` 0.2.0 (Isochronous Ring 0 scavenge by default, `-xhciisoring2` demand-gated Ring 2 fallback). No USB-C video out yet. |
| **Battery** | `EC0` + `BATT` (`\_SB.PCI0.LPC0`) | ✅ Working — `ECEnabler` 1.0.6 + `SMCBatteryManager` 1.3.9 + `SSDT-BATT-BIX` (real `EC0.BTCC` cycle count) + `Tools/power/` battery saver daemon. |
| **Audio (Onboard)** | Senary SN6140 / CX8070 (`14F1:1F86` @ `1022:15E3`) | ✅ Working (built-in speakers + 3.5mm headphone jack) — `SimpleHDA` 1.0.3 (native `AppleHDA` + embedded `AppleALC`, `shdaid=21`, zero SSV/AuxKC patches). Internal DMIC (`GP17.ACP`) is unsupported on macOS. |
| **Webcam** | Xiaomi `2B7E:C687` (`GP17.XHC1` port 1) | ✅ Working — re-enabled via `UTBMap` + `XHCILagFix` 0.2.0 (`123 ms` enumeration, no 60 s boot hang; 720p/1080p MJPEG UVC isochronous verified in QuickTime). Note: Photo Booth preview is separately blocked by CoreImage Metal `MTLTextureUsageShaderWrite` on `nullarc`. |
| **Card Reader** | Realtek RTS525A (`GPP7.DEV0`) | ✅ Recognized — `RealtekCardReader` 0.9.8 + `RealtekCardReaderFriend` 1.0.5 (`GPP7.DEV0` active in `SSDT-PCI-PM`, native Built in SD Card Reader). |
| **Fingerprint** | FPC `10A5:9201` (`GP17.XHC0` port 3) | ❌ Unsupported on macOS (excluded from `UTBMap`). |
| **Sleep / Lid** | Display sleep + ACPI S4 | ✅ Working — display sleep drops to 48 Hz DRR & 2 Hz VBL; true hardware **ACPI S4 hibernation** (`pmset hibernatemode 25 standby 1`, 1-byte `AppleACPIPlatform` `_S4` patch + `HibernationFixup` 1.5.4 `hbfx-ahbm=65`) wakes on battery in `~2.4 s` with kernel GPU cold rebuild (`PhxBringup` b44, `703 ms`) and 120 Hz DSC panel restore (`PhxAMDFB`, `93 ms`). Classic S3 is absent in OEM BIOS `XMCC2209`. |
| **USB4 / TB** | — | ➖ Not present on this model (`NHI0`/`NHI1` exist in DSDT only, no PCI device). |

---

## Prerequisites & Initial Setup

### 1. Replace the Stock Wi-Fi Card (MT7922 → Intel AX210 / AX200)

The factory MediaTek MT7922 has no macOS driver. Swap it for a retail non-vPro **Intel AX210 (`AX210NGW`)** (Wi-Fi 6E) or **AX200 (`AX200NGW`)** (Wi-Fi 6), M.2 2230 A+E key.

- **Avoid CNVi cards** (`AX201`, `AX211`, `AX411`) — they require an Intel chipset and will not work on AMD.
- **Before opening the laptop**: download Intel's Windows AX210 Wi-Fi and Bluetooth drivers (the laptop has no Ethernet port), or have phone USB tethering ready.
- **Hardware swap**: disconnect the battery cable first, swap the card and MAIN/AUX antenna leads.
- After swapping, note the card's MAC address (`getmac /v` in Windows) for SMBIOS `ROM` below.

### 2. BIOS Settings

- **Secure Boot**: Disabled
- **Fast Boot**: Disabled
- **UMA Frame Buffer**: Highest available if exposed (Xiaomi's stock BIOS defaults to 512 MB, which is sufficient for `nullarc`)
- **TPM**: Can remain enabled

### 3. Generate Your Own SMBIOS

`EFI/OC/config.plist` ships with **blank** `SystemSerialNumber`, `MLB`, `SystemUUID`, and `ROM` under `PlatformInfo → Generic` (`MacBookPro16,1`). Fill them in before booting:

1. Generate values with `macserial -m MacBookPro16,1 -n 1` (from OpenCorePkg) and `uuidgen`, or use GenSMBIOS. Verify the serial shows as invalid at `checkcoverage.apple.com`.
2. Set `ROM` to the 6-byte MAC address of your Intel Wi-Fi card.

Never commit or share your filled-in `config.plist`. If you maintain your own clone or fork of this repo with live SMBIOS values, run:

```bash
bash Tools/git/setup.sh
```

This saves your values to `.git/info/smbios.plist` (untracked), configures a git clean/smudge filter so commits always strip SMBIOS while checkouts restore yours, and installs a pre-commit hook that blocks accidental leaks. `Tools/git/sanitize-tree.py` strips the same fields from any working tree.

---

## EFI Overview

### Enabled ACPI Tables & Patches (`EFI/OC/ACPI/`)

| File / Patch | Purpose |
|---|---|
| `SSDT-CPUR.aml` | Fixes AMD Zen 4 CPU definitions (`\_SB.PLTF.C000..C00F` → `PR00..PR15`) |
| `SSDT-EC.aml` | Fake EC targeted at `\_SB.PCI0.LPC0` (matches Redmi DSDT) |
| `SSDT-XOSI.aml` + `_OSI → XOSI` | Answers Windows 2001–2015 strings on Darwin only so DSDT exposes `\_SB.GPIO`, `I2CA`, and `TPD0` (passes `_OSI` through to Windows) |
| *(disabled)* `SSDT-TPD0.aml` + `TPD0 _CRS → XCRS` | Retained on disk as polling-mode rollback; disabled so firmware `GpioInt(pin 8)` drives native GPIO interrupts via `VoodooGPIO` 1.2.0 |
| *(disabled)* `SSDT-USB-Reset.aml` | Retained on disk as fallback; `USBToolBox` / `UTBMap` automatically removes `XHC1` ACPI `RHUB` |
| `SSDT-USBX.aml` | USB power properties (5100 mA supply / 3000 mA per-port, Apple `_DSM` UUID guarded) |
| `SSDT-PCI-PM.aml` | Darwin-only (`_OSI("Darwin")`) disable of unused/orphan PCIe devices (`GP17.MP2C`, `GP19.XHC4`, `GP17.HDAU`, `GP17.ACP`) with Apple `_DSM` UUID check (`GPP7.DEV0` active for `RealtekCardReader`, `GP17.XHC1` active for built-in webcam) |
| `SSDT-BATT-BIX.aml` + `BATT _BIX → XBIX` | Exposes real battery cycle count (`EC0.BTCC`) in `BATT._BIX[8]` under Darwin |
| `SSDT-BATT-FULL.aml` + `BATT _BST → XBST` | Reports a full battery on AC once the EC has ended the charge at 95 % or more (Darwin only), so `powerd` sets no 5-minute wake alarm and a closed laptop stays in S4 |
| `SSDT-FN-KEYS.aml` + `EC0 _Q24 → XQ24`, `SVRP → XVRP` | Restores `Fn+K` performance mode cycling (Quiet 15W / Balanced 45W / Turbo 54W via `WMID.EV20` + `HPTC`) and fixes OEM `EC0.SVRP` `AE_AML_BUFFER_LIMIT` bug under Darwin |

### Enabled Kexts (`EFI/OC/Kexts/`)

- **Core, Sleep & AMD CPU**: `Lilu` 1.7.3, `VirtualSMC` 1.3.9, `HibernationFixup` 1.5.4 (`hbfx-ahbm=65` for S4 NVRAM/RTC persistence & PCIe restore), `AMFIPass` 1.4.1, `AppleMCEReporterDisabler` 1.2, `ForgedInvariant` 1.5.0, `RestrictEvents` 1.1.7, `AMDRyzenCPUPowerManagement` 3.52.1, `SMCAMDProcessor` 3.52.1
- **Audio**: `SimpleHDA` 1.0.3 (`MinKernel 25.0.0`, loads right after `Lilu`; restores native `AppleHDA` + embedded `AppleALC` for `1022:15E3` + `14F1:1F86` via `shdaid=21`)
- **Graphics**: `PhxBringup` build 44 (`MinKernel 25.0.0`), `BrightnessKeys` 1.0.4
- **Wi-Fi & Bluetooth**: `IOSkywalkFamily` (Ventura, paired with `Kernel/Block` exclude on system `IOSkywalkFamily`), `IO80211FamilyLegacy`, `AirportItlwm` 2.0.0 (`MinKernel 25.0.0`, `MaxKernel 25.99.99`), `IntelBluetoothFirmware` 2.5.3, `IntelBTPatcher` 2.5.3, `BlueToolFixup` 2.7.6 (Tahoe hotfix)
- **USB & Input**: `XHCILagFix` 0.2.0 (dual-mode isochronous fix, source in `Tools/xhcilagfix/`), `USBToolBox` 1.2.0, `UTBMap` 1.1, `VoodooI2C` 2.9.1 (`VoodooI2CServices`, `VoodooGPIO` 1.2.0 Phoenix `AMDI0030` IRQ fix in `Tools/voodoogpio-amd/`, `VoodooInput` 1.1.7, `VoodooI2CHID` with gated-polling fallback), `VoodooPS2Controller` / `VoodooPS2Keyboard` 2.3.8
- **Battery, Storage & Card Reader**: `ECEnabler` 1.0.6 (loaded before `SMCBatteryManager` 1.3.9), `NVMeFix` 1.1.4, `RealtekCardReader` 0.9.8, `RealtekCardReaderFriend` 1.0.5

### Key Boot & Device Settings (`EFI/OC/config.plist`)

- **`boot-args`**: `ipc_control_port_options=0 amfi=0x80 amfi_get_out_of_my_way=0x1 -amfipassbeta phxdebug=1 -itlwmhe -itlwmbf shdaid=21 hbfx-ahbm=65` (`revpatch = sbvmm,cpuname` is set cleanly in NVRAM `4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102`)
- **SIP / Security**: `csr-active-config = 7F080000`, `SecureBootModel = Disabled` (required by `nullarc` and OCLP Modern Wi-Fi root patch).
- **S4 Hibernation & Quirks**: 1-byte `AppleACPIPlatform` `_S4` sleep-gate patch (`resolveSystemStateSupport`, no fake `_S3`), `HibernateMode = NVRAM`, `HibernateSkipsPicker = True`, `DiscardHibernateMap = False`, `DisableRtcChecksum = True`, `LapicKernelPanic = False`.
- **Display & Boot**: OpenCore 1.0.8 `RELEASE`, `PickerMode = Builtin` (no `Resources/`), `UEFI → Output → Resolution = 3200x2000@32`, `LauncherOption = Full`, `AppleDebug = False`, `Target = 0`.
- **PCIe ASPM L1.2 / L1**: `GPP6` / Intel AX210 WLAN (`PciRoot(0x1)/Pci(0x2,0x2)`) configured with `CLKREQ#` (`pci-aspm-default = 0x0102`), LTR (`pci-max-latency`), and 8-byte ASPM L1.2 (`pci-l1pm-control`, unified 150 µs `T_PON`); `GPP8` / KIOXIA BG5 NVMe (`PciRoot(0x1)/Pci(0x2,0x4)`) configured with `pci-aspm-default = 2` (L1).

> [!IMPORTANT]
> **Do not remove `phxdebug=1` from `boot-args`.** `PhxBringup.kext` gates `phxctl`/`mesboot`/`bringup5.sh` GPU bring-up and SMU power-control RPCs on `phxdebug=1`; removing it causes GPU initialization to fail (`0xe00002c7`) and fall back to the firmware framebuffer.

### USB Port Map (`UTBMap.kext`)

Mapped on this machine with USBToolBox 0.2 (raw scan in `Tools/usb.json`; full unpruned plist in `Tools/usbmap/UTBMap-full-Info.plist`):

| Controller | Port | Connector | Mapped Device |
|---|---|---|---|
| `GP17.XHC0` | `HS01` (1) + `SS01` (6) | Type-C | USB-C port |
| `GP17.XHC0` | `HS02` (2) + `SS02` (7) | USB 3 Type-A | USB-A port |
| `GP17.XHC0` | `HS04` (5) | Internal | Intel AX210 Bluetooth (`8087:0032`) |
| `GP17.XHC1` | `HS01` (1) | Internal | Xiaomi USB 2.0 Webcam (`2B7E:C687`) |
| `GP19.XHC3` | `HS01` (1) + `SS01` (2) | Type-C | USB-C port |

Excluded ports: `GP17.XHC0` port 3 (FPC fingerprint reader, unsupported), `GP19.XHC4` (unused 0-port controller, disabled).

---

## Post-Install Guides

### 1. Graphics Acceleration with `nullarc` (`redmibook-15bf`)

Metal 3 acceleration on the Radeon 780M (`1002:15BF`) requires upstream [luuumi-dev/nullarc](https://github.com/luuumi-dev/nullarc) paired with the **[Yiozolm/nullarc `redmibook-15bf`](https://github.com/Yiozolm/nullarc/tree/redmibook-15bf)** branch.

> [!WARNING]
> **Do not run upstream `nullarc`'s unmodified Firebat bring-up on this laptop.** Two hardcoded Firebat assumptions break this machine:
> - **VRAM carve-out**: upstream `mesboot` / `bringup5.sh` assume the Firebat's 6 GiB carve-out at `0x6A0000000`, whereas this laptop has a 512 MB carve-out at a different physical base.
> - **Boot framebuffer overlap**: upstream places the PSP ring at `+17 MiB` (`0x1100000`), which fits under 2560×1600 (~16.4 MiB) but collides with this panel's native 3200×2000 framebuffer (~24.4 MiB).
>
> The `redmibook-15bf` branch reads `phx-bootfb-bytes`, `phx-fb-mc-base`, `phx-fb-phys`, and `phx-fb-size` directly from `PhxBringup.kext` and places the PSP ring safely above the console (`+26 MiB` at 3200×2000).

**Setup / update flow (on macOS Tahoe with Xcode CLT & [MacKernelSDK](https://github.com/acidanthera/MacKernelSDK)):**

1. `PhxBringup.kext` (build 44) is already included and enabled in `EFI/OC/Kexts/`. Verify it attaches after booting:
   ```bash
   ioreg -l | grep -E 'phx-build|phx-bootfb-bytes|phx-fb-size'
   ```
   Expected: `phx-build = 44` and `phx-fb-size = 536870912` (512 MiB).
2. Enable Automatic Login in System Settings. From the upstream `nullarc` release folder, run:
   ```bash
   sudo ./install.sh --check
   sudo ./install.sh --windowserver
   ```
   **Do not reboot yet** — `install.sh` installs the Firebat bring-up scripts.
3. Overlay the `redmibook-15bf` user-space bring-up (`phxctl` + `mesboot`) and `PhxAccel.kext` from a checkout of `Yiozolm/nullarc` (`git clone -b redmibook-15bf https://github.com/Yiozolm/nullarc.git`), compiling `phxctl` / `mesboot` and installing them + `{bringup5,full,phxboot}.sh` (plus `phxwatch`) into `/Users/Shared/gpu/`:
   ```bash
   clang -O2 -o phxctl tools/phxctl/phxctl.c -framework IOKit -framework CoreFoundation
   clang -O2 -o mesboot tools/phxctl/mesboot.c -framework IOKit -framework CoreFoundation
   clang -O2 -o phxwatch tools/phxctl/phxwatch.c
   sudo install -m 755 phxctl mesboot phxwatch /Users/Shared/gpu/phxctl/
   sudo install -m 755 tools/phxctl/{bringup5,full,phxboot}.sh /Users/Shared/gpu/
   ```
   Repeat this overlay after every run of `install.sh`.
4. Reboot twice. Confirm `/var/log/phxboot.log` ends with `done`, `/tmp/bringup5.log` prints `PSP ring at +0x1A00000` (at 3200×2000), `sysctl debug.phx_fw_snapshot` reports `18` (armed for S4 wake), and **System Information → Graphics** reports **Metal 3**.

**Notes on `nullarc`:**
- **Mesa / RADV (`mesa-patches-phoenix`)**: No rebuild is required. Mesa's `phoenix` entry already matches `1002:15BF` and reads CU/RB topology from `PhxBringup` (full 12-CU 780M profile). If `vkprobe` or a Metal app logs a `GB_ADDR_CONFIG` mismatch, inspect it before overriding with `RADV_DARWIN_ALLOW_ADDRCFG=1`.
- **512 MB UMA is sufficient**: Bring-up uses ~200 MB of the carve-out (including the 74 MiB PSP TMR); `nullarc` allocates its main VRAM pool and GPUVM page tables from macOS system RAM, which XNU preserves across ACPI S4 hibernation.
- **Current `nullarc` limitations**: No external displays (HDMI / USB-C), no hardware video decode/encode (VCN 4.0.2), FairPlay DRM (Apple TV+, Netflix in Safari) breaks under `amfi=0x80`, and some Metal compute / `ShaderWrite` workloads (e.g. Geekbench 6 MPSGraph, Photo Booth preview) fail.

### 2. Native Wi-Fi & Bluetooth

- **Wi-Fi (`AirportItlwm-Tahoe` 2.0.0)**: The kernel side (`IOSkywalkFamily`, `IO80211FamilyLegacy`, `AirportItlwm`, and the `IOSkywalkFamily` block) is preconfigured in `EFI/OC/config.plist`. To complete the user-space side, run [OCLP-CustoMac](https://github.com/kgp-macPro/OCLP-CustoMac/releases) 3.0.3 → Root Patch → **Modern Wi-Fi only** (leave Modern Audio unchecked). Because this patches the system snapshot, re-run it after every macOS update.
- **Fallback (`itlwm` + HeliPort)**: `itlwm.kext` 2.3.0, `NullEthernet.kext`, and `SSDT-RMNE.{aml,dsl}` are archived in `Tools/backup/` (never enable both `itlwm` and `AirportItlwm`). Run `python3 Tools/apply-airportitlwm-tahoe.py --revert <EFI/OC>` to restore them and switch back to `itlwm` + HeliPort 1.5.0, and revert the root patch in OCLP-CustoMac. Never commit Wi-Fi credentials into `itlwm.kext`'s `WiFiConfig`; if you add a temporary entry on an installer USB, clean your internal ESP afterwards with `sudo bash Tools/wifi-remove-hardcoded.sh`.
- **USB, Bluetooth & Isochronous Webcam/Audio (`XHCILagFix` 0.2.0)**: AMD Phoenix xHCI controllers route transfer events to interrupters whose notifications stall on macOS under single-vector MSI; `XHCILagFix` 0.2.0 (built from `Tools/xhcilagfix/`) redirects transfer events to Interrupter 0 and adds zero-polling Isochronous completion scavenging (`scavengeRequests()` + `ml_cpu_int_event_time()` ISR timestamps) by default, with a demand-gated Ring 2 polling fallback (`-xhciisoring2`, optional `xhciisopoll=<us>`). USB drives, AX210 Bluetooth, and the built-in Xiaomi UVC webcam (`GP17.XHC1`) all enumerate in milliseconds and stream cleanly with 0 Hz idle wakeups. If Bluetooth ever needs a firmware re-load without rebooting, run `sudo bash Tools/bt-reprobe/run.sh`.

### 3. Power & Battery Optimization (`Tools/power/`)

The `Tools/power/` toolkit pairs with the EFI's `ECEnabler`, `SSDT-PCI-PM`, `SSDT-BATT-BIX`, `SSDT-FN-KEYS`, PCIe ASPM L1.2/L1, `HibernationFixup` 1.5.4, `AMDRyzenCPUPowerManagement` 3.52.1, and `PhxBringup` build 44 to bring battery idle draw down to `~7.6–8.1 W` while enabling full ACPI S4 hibernation and remaining completely reversible.

```bash
# 1. Measure baseline on battery (saves report + Phoenix PM Table telemetry to ~/Documents/power-audit-*.log)
sudo bash Tools/power/power-audit.sh

# 2. Preview & apply macOS power tuning (saves rollback receipts)
sudo bash Tools/power/tune-macos-power.sh --dry-run
sudo bash Tools/power/tune-macos-power.sh --apply

# 3. Inspect live daemon / SMU PM Table status or roll back completely
sudo /usr/local/libexec/redmibook-battery-saver --status
/usr/local/libexec/redmibook-amd-cpu-pm pmtable
sudo bash Tools/power/tune-macos-power.sh --rollback
```

What `--apply` sets up: S4-ready battery `pmset -b` profile (`hibernatemode 25 standby 1 autopoweroff 0`), static 3200×2000 wallpaper (stops CPU software decode of 4K Aerial videos), quiet telemetry/Siri, and a zero-polling event-driven `LaunchDaemon` (`com.redmibook.battery-saver`) coordinating GC 11.0.1 CGPG, SMU 13.0.4 tri-clock caps (AC / Save / Dark), `PhxDRR` (48–60 Hz on battery, 48–120 Hz on AC, 48 Hz dark), unstaged VBL, `debug.phx_wait_spin_us`, AMD Zen 4 CC6 + CPPC EPP/perf cap, opt-in `CPB` / `STAPM` thermal caps, S4 post-wake state resync, and `taskpolicy -b` background throttling.

See **[Tools/power/README.md](Tools/power/README.md)** for full usage, **[Tools/power/POWER-OPTIMIZATION-TODO.md](Tools/power/POWER-OPTIMIZATION-TODO.md)** for verified benchmarks and remaining items, and **[Tools/power/AGENT-RUNBOOK.md](Tools/power/AGENT-RUNBOOK.md)** for the automated audit runbook.

### 4. Onboard Audio & Optional Fix-Ups

- **Audio (Senary SN6140 / CX8070, `14F1:1F86`)**: Enabled via [`SimpleHDA`](https://github.com/laobamac/SimpleHDA) 1.0.3 (`Lilu → SimpleHDA`, requires `Kernel → Quirks → DisableLinkeditJettison = true`) with `shdaid=21` in `boot-args`. Because this laptop's OEM DSDT defines no ACPI node (`GP17.AZAL`/`HDEF`) for PCI `4:0:6`, XNU does not merge EFI `DeviceProperties` onto it, so `shdaid=21` is required (also supports `shdaid=15` or `-shdavd` generic backend fallback). The optional `SimpleHDA-HAL-1.0.3.pkg` (`/Library/Audio/Plug-Ins/SimpleHDA/AppleHDAHALPlugIn.bundle`) can be installed for full AppleHDA CoreAudio properties without touching SSV or `AuxKC`. Internal DMIC (`GP17.ACP`) remains unsupported on macOS.
- **USB-C plug-in stall**: If plugging in a USB-C device stalls macOS for 20–30 s (`\_SB.ALIB(0x0C)`), add `nullarc`'s `SSDT-ALIB` after checking this machine's DSDT.
- **AC adapter detection**: If `power-audit.sh` reports stuck `ExternalConnected` state on battery, adapt `nullarc`'s `SSDT-ADP1` to this laptop's `\_SB.ACAD` / `LPC0.EC0` paths.

---

## Emergency Recovery & Kill Switches

Always keep a known-good backup EFI on a USB stick before updating your internal ESP.

**In-OS kill switches** (run from macOS or Recovery Terminal on `/Volumes/<Data>`):
- Disable `nullarc` GPU bring-up (fallback to firmware framebuffer): `sudo touch /Users/Shared/gpu/phxboot-off`
- Disable IH v6.0 MSI fence interrupts (`PhxBringup` build 40+): `sudo touch /Users/Shared/gpu/phxboot-no-irq`
- Disable SDMA0 engine start (`mesboot`): `sudo touch /Users/Shared/gpu/phxboot-no-sdma`
- Pause battery saver daemon & restore all power knobs: `sudo touch /private/var/db/redmibook-power/off`
- Roll back S4 hibernation settings on live ESP: `sudo bash Tools/power/sync-esp-phase3a-s4.sh --rollback`
- Take back the lid-closed wake fix (`SSDT-BATT-FULL`, `CoreSmartPowerNap` off) on live ESP: `sudo sh Tools/power/sync-esp-s4-alarms.sh --rollback`
- Uninstall `nullarc`: `sudo ./uninstall.sh` (from `nullarc` folder), then disable `PhxBringup.kext`

**OpenCore `boot-args` kill switches**:
- `-phxbringupoff` — disable `PhxBringup.kext`
- `-phxfboff` — skip `PhxAMDFB` (stay on firmware framebuffer; note `.Display_boot` blocks system sleep)
- `-hbfxoff` — disable `HibernationFixup.kext`
- `-vgpioamdoff -vi2c-force-polling` — disable `VoodooGPIO` 1.2.0 AMD IRQ driver and revert touchpad to gated polling
- `-amdoff` — disable `AMDRyzenCPUPowerManagement.kext`
- `-amdnoidle` — disable AMD CC6 idle loop while keeping telemetry
- `-xhcilagfixoff` — disable `XHCILagFix.kext` (`-xhciisoring2` switches Isochronous handling to demand-gated Ring 2 polling with `xhciisopoll=<us>`; `-xhciisofixoff` keeps non-iso Ring 0 only)
- `-shdaoff` — disable `SimpleHDA.kext` (`-shdavd` switches to built-in VoodooHDA fallback)
- `-v keepsyms=1 debug=0x100` — re-enable verbose boot and panic diagnostics

---

## Tools Directory (`Tools/`)

| Path | Description |
|---|---|
| [`Tools/power/`](Tools/power/README.md) | Battery audit, Phoenix PM Table CLI (`amd-cpu-pm`), macOS power tuning (`--apply`/`--rollback`), zero-polling battery saver daemon, S4 & PCIe L1.2 ESP sync helpers, `panel-rate`, knob bisect harness, and eDP DSC 120 Hz test script |
| [`Tools/voodoogpio-amd/`](Tools/voodoogpio-amd/README.md) | Clean `VoodooGPIO` 1.2.0 source fixing AMD Phoenix `AMDI0030` GPIO IRQ 7 touchpad interrupts (0 Hz idle), unit tests, and Tahoe KC offline validator |
| [`Tools/git/`](Tools/git/setup.sh) | SMBIOS git clean/smudge filter, pre-commit leak blocker, and tree sanitizer |
| [`Tools/apply-airportitlwm-tahoe.py`](Tools/apply-airportitlwm-tahoe.py) | Switches EFI between `AirportItlwm-Tahoe` and `itlwm` (`--revert`, restores from `Tools/backup/`) |
| `Tools/backup/` | Offline fallback bundles (`itlwm.kext` 2.3.0, `NullEthernet.kext`, `SSDT-RMNE.{aml,dsl}`, original `XHCILagFix-0.1.0.kext`) kept out of `EFI/` |
| [`Tools/xhcilagfix/`](Tools/xhcilagfix/README.md) | Dual-mode `XHCILagFix` 0.2.0 source, build script, userspace unit tests, and Tahoe kernel-collection offline validator |
| [`Tools/bt-reprobe/`](Tools/bt-reprobe/run.sh) | Re-enumerates AX210 Bluetooth (`8087:0032`) and captures firmware logs without rebooting |
| [`Tools/wifi-remove-hardcoded.sh`](Tools/wifi-remove-hardcoded.sh) | Strips hardcoded `WiFiConfig` credentials from `itlwm.kext` on the internal ESP |
| [`Tools/restore-release-ibt.sh`](Tools/restore-release-ibt.sh) | Restores RELEASE `IntelBluetoothFirmware` / `IntelBTPatcher` builds onto the ESP |
| [`Tools/make-usb.ps1`](Tools/make-usb.ps1) / [`Tools/make-macos-partition.ps1`](Tools/make-macos-partition.ps1) | Windows PowerShell helpers to build the recovery USB and create the `MACOS` partition on the internal KIOXIA SSD |
| `Tools/usbmap/` & `Tools/usb.json` | Full unpruned USBToolBox plist and raw Windows port discovery data |

---

## Credits

- [Acidanthera](https://github.com/acidanthera) for OpenCore, Lilu, VirtualSMC, NVMeFix, BrightnessKeys, RestrictEvents, and BlueToolFixup
- [luuumi-dev/nullarc](https://github.com/luuumi-dev/nullarc) & [Yiozolm/nullarc](https://github.com/Yiozolm/nullarc/tree/redmibook-15bf) for Radeon 780M Metal 3 bring-up on macOS Tahoe
- `firebat-u6c-hackintosh-efi` for the initial Phoenix APU OpenCore reference
- [kgp-macPro](https://github.com/kgp-macPro) (`AirportItlwm-Tahoe`, `OCLP-CustoMac`, Tahoe `BlueToolFixup` hotfix), [laobamac](https://github.com/laobamac/SimpleHDA) (`SimpleHDA`), [lshbluesky](https://github.com/lshbluesky/IntelBluetoothFirmware), [hbyonly1](https://github.com/hbyonly1/XHCILagFix), [DrogaBox](https://github.com/DrogaBox) (`AMDRyzenCPUPowerManagement`), [USBToolBox](https://github.com/USBToolBox), [VoodooI2C](https://github.com/VoodooI2C/VoodooI2C), and `UniXNU-xiaomipad8pro` (power management architecture reference)
