# Changelog

All notable changes to the **Redmi Book Pro 15 2023 (Ryzen 7 7840HS)** OpenCore EFI and its companion tooling are documented in this file.

---

## 2026-12-30 — `PhxBringup` Builds 37–41, Power Optimization (Rounds 1 & 2), ACPI PCI PM & AMD CPU PM

### Graphics (`PhxBringup.kext`)
- **Build 41** (`93af6c1`): Added MSI `waitIdle`, deferred BO/VA retirement (`debug.phx_async_retire`), batched `vmMap`/`vmUnmap` with 64 B `clflush` deduplication, and GFX11 `PTE_FRAG` L1 TLB coalescing (`debug.phx_vm_huge`).
- **Build 40** (`9ad23b8`): Added OSSSYS 6.0.1 IH v6.0 hardware MSI fence interrupts (`debug.phx_fence_irq`, default `0` at boot; enabled by `phxboot.sh` with `/Users/Shared/gpu/phxboot-no-irq` kill switch).
- **Build 39** (`cea24b2`): Round-2 concurrency fixes — removed `beginAccess()`/`endAccess()` from `gfxOffIdleWork()` to fix an ABBA deadlock with `PhxBringup::stop()`, switched `waitSleepUs()` to bounded `THREAD_UNINT` (prevents signal-induced tight spin), and added a retry on `PHX_PPSMC_DisallowGfxOff`.
- **Build 38** (`d61e9a7`): Made `hangTick()` on-demand (armed only while GPU queues or retiring clients have pending work, cancelled on sleep; zero idle wakeups) and added `debug.phx_hang_ticks`.
- **Build 37** (`891f0c5`): Added kernel-managed GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG (`debug.phx_cgpg`), refcounted GFXOFF with idle debounce (`debug.phx_gfxoff*`), and configurable `doWaitSeq` spin threshold (`debug.phx_wait_spin_us`).

### ACPI, Kexts & PCIe Power Management
- **Restored native AMD Phoenix GPIO hardware interrupts for ELAN2310 touchpad (`VoodooGPIO` 1.2.0, 0 Hz idle)**: Root-caused the stock `VoodooGPIOAMD` 1.1 boot hang on `AMDI0030` via disassembly to 5 concrete defects (linear `0x000..0x2D8` init loop corrupting `0xFC` `WAKE_INT_MASTER_REG` and firmware GPIOs; macOS 0-based `source=0` misclassified as spurious IRQ; Level-triggered ISR prematurely re-unmasking `BIT(12)` causing IRQ 7 storms; `0xFFFFE000` mask wiping trigger/debounce bits and disabling shared IRQ 7; unbounded readback spin before `set_type`). Built clean ABI-compatible `VoodooGPIO` 1.2.0 in `Tools/voodoogpio-amd/` (5/5 hardware state-machine unit tests, 0 SIMD/MMX, 305/305 link symbols, 266/266 Tahoe `IOService` vtable slots + exact `+0x850` `setInterruptTypeForPin` verified, built-in storm circuit breaker, `-vgpioamdoff` kill switch, zero-timer `sysctl debug.vgpio_amd_*` telemetry), restored `org.coolstar.VoodooGPIO = 1.1` in `VoodooI2C/Info.plist`, enabled `VoodooGPIO.kext`, disabled `SSDT-TPD0.aml` + `TPD0 _CRS → XCRS`, and archived stock files in `Tools/backup/`. Verified live on Tahoe 26.7.3 (`25G342`): `Interrupt Mode = "GPIO"` (`gpioPin = 8`, `gpioIRQ = 8` Level-Low), `6079/6079` dispatched IRQs (100% hit rate, `0` spurious, `0` empty, `0` storms), `0.00 Hz` idle wakeups (eliminating the 25 Hz polling timer), and battery `power-audit.sh` `Pkg idle` wakeups dropping `109.73 → 95.18/s` (first run `<100/s`, `0.00/s` idle GPIO/I2C IRQs).
- **Restored USB Isochronous transfers (`XHCILagFix` 0.2.0) & built-in Xiaomi UVC webcam (`GP17.XHC1`)**: Built dual-mode `XHCILagFix` 0.2.0 from scratch in `Tools/xhcilagfix/` (zero private `AppleUSBXHCI` struct offsets; 314 link symbols, 15 dynamic symbols, 0 SIMD/MMX, and 266/266 `IOService` vtable entries offline-validated against macOS Tahoe 26.7.3 `25G342`) with Mode A default (`Ring 0 + Iso Scavenge`, hardware MSI-driven `scavengeRequests()` + wait-free `ml_cpu_int_event_time()` ISR timestamps, 0 Hz idle wakeups), Mode B fallback (`-xhciisoring2`, demand-gated `IOTimerEventSource` Ring 2 polling with `xhciisopoll=<us>`), and `-xhciisofixoff` A/B mode. Re-enabled `GP17.XHC1` in `SSDT-PCI-PM.{dsl,aml}`, restored `XHC1/HS01` (`UsbConnector=255`) in `UTBMap.kext`, and archived original `XHCILagFix-0.1.0.kext` in `Tools/backup/`. Verified live on macOS Tahoe 26.7.3 (`25G342`): `XHC1` enumerates in `123 ms` (no 60 s boot hang), `XiaoMi USB 2.0 Webcam` (`2B7E:C687`) streams 720p 30 FPS and 1080p MJPEG smoothly in QuickTime (`652/652`, `173/173`, `144/144` decoded frames, 0 data drop errors, 100% hardware ISR timestamp hits, 0 Hz idle wakeups when closed, idle battery draw unchanged).
- **Restored onboard analog audio (`SimpleHDA` 1.0.3)**: Added `laobamac/SimpleHDA` 1.0.3 RELEASE (`MinKernel 25.0.0`, loaded immediately after `Lilu.kext`) with `shdaid=21` in `boot-args` and removed the dead HDA `DeviceProperties` entry (`4:0:6` has no DSDT `AZAL`/`HDEF` node so EFI `DeviceProperties` does not merge onto it). Verified live on Tahoe 26.7.3 (`25G342`) with zero SSV or `AuxKC` changes: `SimpleHDA` renames `pci1022,15e3@0,6` to `HDEF@0,6`, loads native `AppleHDAController` + embedded `AppleALC` for `1022:15E3` / Senary SN6140 (`0x14F11F86` rev `0x00100100`, `layout 21`, `AFGLowPowerState=3`), and drives both built-in speakers and the 3.5mm headphone jack cleanly (`audiomxd` 0% idle CPU).
- **Fixed `boot-args` regression** (`07bd954`): Restored `phxdebug=1` after confirming `PhxBringup.kext` gates `phxctl`/`mesboot`/`bringup5.sh` GPU bring-up and SMU RPCs on it (omitting it returns `0xe00002c7` and drops back to firmware framebuffer).
- **Added `SSDT-PCI-PM.aml`** (`6eae420`, `c0066ce`): OEM-audited Darwin-only (`_OSI("Darwin")`) disable of 6 unused/orphan PCIe endpoints (`GPP7.DEV0`, `GP17.MP2C`, `GP17.XHC1`, `GP19.XHC4`, `GP17.HDAU`, `GP17.ACP`) with Apple `_DSM` UUID (`a0b5b7c6-1318-441c-b0c9-fe695eaf949b`) validation.
- **Added AMD Zen 4 CPU PM** (`16c6483`): Added `AMDRyzenCPUPowerManagement.kext` + `SMCAMDProcessor.kext` 3.52.1 (`DrogaBox/ryzenstatus-utils`) for Phoenix CC6 deep idle, CPPC/EPP control, and package power/temperature telemetry on macOS Tahoe 26.7.3.
- **Enabled PCIe ASPM L1** (`891f0c5`): Set `pci-aspm-default = 2` in `DeviceProperties` on `GPP6`/Intel AX210 WLAN (`8086:2725`) and `GPP8`/KIOXIA BG5 NVMe (`1e0f:000c`) root ports and endpoints.

### Power Toolkit (`Tools/power/`) & Verification
- Added `Tools/power/amd-cpu-pm.c` (`c10ee96`, `02c7d8c`, `ba7a747`): IOKit CLI for CC6, CPPC autonomous mode, EPP, and `cap <min> <max>` perf limit capping, hardened with strict integer parsing (`parse_u64_range()`) and race-free `sigprocmask`/`sigsuspend` signal handling.
- Expanded and hardened `Tools/power/battery-saver-agent.sh` and `Tools/power/tune-macos-power.sh` (`c10ee96`, `891f0c5`, `d169994`, `69ce36d`, `ba7a747`):
  - Integrated kernel `debug.phx_cgpg`, `debug.phx_gfxoff`, SMU 13.0.4 tri-clock caps (AC/Save/Dark), DCN LP/PG, `PhxDRR`, unstaged VBL, AMD CC6/EPP/CPPC cap, and `debug.phx_wait_spin_us` (`10` µs battery / `50` µs AC).
  - Hardened MMIO `0xffffffff` guards, partial SMU restore handling, bounded one-shot AC boot-race retry, clean child FD inheritance, and `pgrep`-verified PID guards for CPPC cap teardown.
  - Fixed `PhxAMDFB` dark-mode detection (watching `com.apple.powerd.assertionpolicy` + `com.apple.system.powermanagement.useractivity` and mapping `IODisplayWrangler` states `0/1/2` to asleep) and kept `debug.phxfb_drr=1` (48 Hz) during display sleep.
  - Lowered default battery `PhxDRR` active ceiling (`bat_drr_max_hz`) from `120` to `60` Hz (`48..60 Hz` on battery, `48..120 Hz` on AC) and fixed `drr_apply()` to re-trigger `debug.phxfb_drr=1` (`PhxAMDFB::setDrrEnabled(true)`, zero DPCD AUX overhead when `msa_ignore` is armed) whenever profile or ceiling changes so `120 ↔ 60 Hz` applies immediately without waiting for idle. Live battery verification at 50% brightness (no USB flash drive): active IDE draw dropped `-14.39 W → -10.97 W` (`WindowServer` CPU `-54%`, `Non-SoC` `6.13 → 3.32–3.87 W`), and settled light/idle battery draw dropped to **`-7.61 W` instant / `-8.07 W` avg** (`48 Hz`, `GFXOFF=1`, `~7.2–7.6 h` projected on `57.8 Wh`).
- Added `Tools/power/edp-dsc120-test.py` (`891f0c5`, `3979fea`) for auto-reverting VESA DSC 1.1 48–120 Hz testing, and `Tools/power/bisect-power-knobs.sh` (`69ce36d`) for isolated single-knob stability/power bisecting.
- Added power engineering backlog (`Tools/power/POWER-OPTIMIZATION-TODO.md`) and Round-2 agent fix runbook (`Tools/power/AGENT-FIX-RUNBOOK-R2.md`). Live battery verification after Round 2 showed battery draw dropping from `-29.85 W` to `-15.65 W` (`-47.6%`), SoC package power from `18.08 W` to `8.25 W` (static bisect floor `4.97 W`), and `TMR` interrupts from `276.4/s` to `141.9/s` (`ba7a747`).

---

## 2026-12-29 — Power Optimization Toolkit & Debug Overhead Cleanup

- **Battery EC reads restored** (`ae06421`): Re-enabled `ECEnabler.kext` 1.0.6 and moved it ahead of `SMCBatteryManager.kext` so macOS reads 16-bit EC battery fields and detects Battery Power accurately (the earlier boot stall was traced to AMD xHCI interrupts and resolved by `XHCILagFix.kext`).
- **Trimmed runtime debug overhead** (`ae06421`): Removed `-v`, `debug=0x100`, `keepsyms=1`, and `msgbuf=1048576` from `boot-args`, and disabled OpenCore debug file logging (`AppleDebug = false`, `Target = 0`).
- **Added `Tools/power/`** (`ae06421`, `1b3469c`): Created the initial power optimization toolkit (`power-audit.sh`, `still-wallpaper.sh`, `panel-rate.c`, `battery-saver-agent.sh`, `tune-macos-power.sh`, `README.md`, and `AGENT-RUNBOOK.md`) adapted from `UniXNU-xiaomipad8pro`'s zero-polling power architecture.

---

## 2026-11-21 — Native Wi-Fi, Bluetooth, USB Fix (`XHCILagFix`), Native 3200×2000 & SMBIOS Sanitization

- **SMBIOS hygiene & git tooling** (`24eefb6`): Shipped `EFI/OC/config.plist` with blank `SystemSerialNumber`, `MLB`, `SystemUUID`, and `ROM`; added `Tools/git/` (`setup.sh`, `smbios-filter.py`, `pre-commit`, `sanitize-tree.py`) to keep real local SMBIOS out of commits.
- **Fixed slow USB & Bluetooth timeouts (`XHCILagFix`)** (`516d20a`): Root-caused universal 18–24 s USB enumeration delays (`0xe00002cd` `GET_DESCRIPTOR` timeouts), the earlier 240 s `IOUSBHostDevice` boot stall, and `IntelBluetoothFirmware` HCI timeouts to AMD xHCI interrupter routing. Added `XHCILagFix.kext` 0.1.0 (redirects transfer events to Interrupter 0): BT enumeration dropped from 8–10 s to 0.2 s, and USB storage dropped from ~18 s to 0.5 s.
- **Switched to native Wi-Fi on macOS Tahoe 26.7.3** (`516d20a`): Replaced `itlwm` (kept disabled as fallback with empty `WiFiConfig`) with `kgp-macPro/AirportItlwm-Tahoe` 2.0.0, Ventura `IOSkywalkFamily.kext` (OCLP payload v1.2.0), `IO80211FamilyLegacy.kext` (payload v1.0.0, Brcm plugin removed), and `Kernel/Block` (`Exclude`) on system `IOSkywalkFamily` (paired with OCLP-CustoMac 3.0.3 *Modern Wi-Fi* root patch).
- **Enabled AX210 Bluetooth** (`516d20a`): Added `GP17.XHC0` port 5 (`HS04`) back to `UTBMap.kext`, updated `IntelBluetoothFirmware` / `IntelBTPatcher` to 2.5.3 and `BlueToolFixup` to 2.7.6 (kgp Tahoe hotfix); verified working over USB (firmware v12490).
- **Synced ESP native mode & helper scripts** (`516d20a`): Enabled `PhxBringup.kext`, set `UEFI → Output → Resolution` to native `3200x2000@32`, set `LauncherOption = Full`, and added `Tools/apply-airportitlwm-tahoe.py`, `Tools/bt-reprobe/`, `Tools/restore-release-ibt.sh`, and `Tools/wifi-remove-hardcoded.sh`.

---

## 2026-11-19 — First Tahoe 26.6 Recovery Boot, Touchpad Polling & USB Map

- **First GUI boot** (`2e88745`): Booted macOS Tahoe 26.6 recovery (`Darwin 25.6.0`) with GUI, ELAN2310 touchpad, and Wi-Fi (`itlwm`).
- **Wi-Fi card swap & kexts** (`2e88745`): Swapped stock MediaTek MT7922 for Intel AX210 (`8086:2725` / `8087:0032`); added `itlwm.kext` 2.3.0 and `ECEnabler.kext` 1.0.6 (temporarily left off during install troubleshooting).
- **Touchpad polling fix** (`2e88745`): Added `SSDT-TPD0.aml` + `TPD0 _CRS → XCRS` patch and refined `SSDT-XOSI.aml` so `VoodooI2C` + `VoodooI2CHID` run in polling mode (`VoodooGPIO.kext` disabled because `VoodooGPIOAMD` 1.1 hung at boot on Phoenix).
- **USB mapping & install-time workarounds** (`2e88745`): Generated this machine's `UTBMap.kext` with USBToolBox 0.2 (`Tools/usb.json`, `Tools/usbmap/UTBMap-full-Info.plist`), initially mapping external ports only to avoid the `IOUSBHostDevice` 240 s stall; removed the Hawk Point `1002:1900` iGPU `device-id` spoof; added Windows helpers `Tools/make-usb.ps1` and `Tools/make-macos-partition.ps1`.

---

## 2026-11-10 — `nullarc` v0.4.0 & `redmibook-15bf` Branch Integration

- Updated `nullarc` bring-up plan for upstream v0.4.0-alpha (native `1002:15BF` kext matching) and the rebased `redmibook-15bf` branch in [Yiozolm/nullarc](https://github.com/Yiozolm/nullarc/tree/redmibook-15bf) (`PhxBringup` build 35 dynamic VRAM carve-out and boot framebuffer sizing for 512 MB UMA and 3200×2000) (`19708fe`, `3a19159`).

---

## 2026-10-27 — Initial OpenCore EFI (Adapted from Firebat U6C)

- Created the initial OpenCore EFI adapted from `firebat-u6c-hackintosh-efi` using this laptop's Windows DSDT (`658b106`, `30518e4`, `2075805`):
  - Retargeted `SSDT-EC.aml` from `\_SB.PCI0.SBRG` to `\_SB.PCI0.LPC0`; kept matching `SSDT-CPUR`, `SSDT-USB-Reset`, `SSDT-ALS0`, `SSDT-USBX`, and `SSDT-RMNE`; rewrote `SSDT-XOSI.aml` for `_OSI("Windows 2015")` (`TSOS >= 0x70`, `TPOS >= 0x60`) on macOS only.
  - Enabled `SMCBatteryManager`, `BrightnessKeys`, `NVMeFix`, `BlueToolFixup`, and Tahoe-maintained `IntelBluetoothFirmware` / `IntelBTPatcher` (2.5.2 in `2075805`); removed Firebat-specific kexts (`RtWlanU`, `RtWlanU1827`, `RealtekBluetoothFirmware`, `RDNA3Driver`, `DebugEnhancer`).
  - Configured `revcpuname` for Ryzen 7 7840HS and initial `nullarc` prep (`device-id` `1900`, `2560x1600@32`, `phxdebug=1`).
