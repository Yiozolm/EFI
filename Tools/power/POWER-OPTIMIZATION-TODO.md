# Power Optimization TODO & Engineering Backlog (Redmi Book Pro 15 2023)

> **Recorded:** 2026-12-30 (updated after Track 1, Track 2, and Round-2 Fix Runbook live verification)  
> **Repos covered:**
> - `EFI` (`nullarc-native-mode`, `PhxBringup` build 39 + Round-2 `Tools/power/` hardening)
> - `nullarc` (`redmibook-15bf`, `PhxBringup` build 39 `317d656` + Round-2 `PhxAccel` fixes)
> - Reference architecture: `UniXNU-xiaomipad8pro` (`v1.2.1`, `e85c960a2`)
>
> **Golden Rule (One Change At A Time):**  
> Never stack EFI/ACPI/kext changes, AMD CC6/EPP, GPU clock gating, and SMU underclocking in a single unverified jump. Enable and stability-test **one knob at a time** (idle + sleep/wake + reboot + 10 min light use) before moving to the next, keeping a known-good USB EFI and the kill switches ready.

---

## Emergency Recovery Cheat Sheet (Redmi Book Pro 15 2023)

If macOS freezes, loses input, or fails to boot after power tuning:

1. **In-OS kill switches (run within the 90 s `MIN_UP` window after login, or from Recovery Terminal on the mounted Data volume `/Volumes/<Data>`):**
   - Disarm battery saver daemon: `sudo touch /private/var/db/redmibook-power/off`
   - Full userland rollback: `sudo bash Tools/power/tune-macos-power.sh --rollback`
   - Disarm `nullarc` GPU bring-up: `sudo touch /Users/Shared/gpu/phxboot-off`
2. **Kernel boot-arg kill switches (via OpenCore / fallback USB EFI / Windows editing ESP `config.plist`):**
   - `-amdoff` — completely disables `AMDRyzenCPUPowerManagement.kext`
   - `-amdnoidle` — disables AMD CC6 / custom idle loop while keeping telemetry
   - `-phxbringupoff` — completely disables `PhxBringup.kext`
   - `-phxfboff` — skips `PhxAMDFB` and falls back to firmware framebuffer
   - `-xhcilagfixoff` — disables `XHCILagFix.kext`
   - `-v keepsyms=1 debug=0x100` — verbose panic output for diagnosis
3. **Config rollback:** Restore `~/Documents/EFI-backup-power/config.plist.orig` back to `<ESP>/EFI/OC/config.plist` (preserving SMBIOS), or boot from the fallback USB EFI.

---

## Track 1 — `EFI` Bug Fixes & Hardening (Do First, Before Re-Testing)

### 1.1 `Tools/power/battery-saver-agent.sh`
- [x] **Guard against PCI MMIO `0xffffffff` in `phx_rlc_ready()`, `gpu_cg_apply()`, `rlc_write_mgcg()`, `vbios_smc_send()`, and `dcn_lp_apply()`**
  - Fixed via `phx_reg_valid()` rejecting empty/non-hex/`0xffffffff` (and rejecting `0x00000000` on `0xec48` apply/restore and enforcing idle check before `vbios_smc_send` writes).
- [x] **Write `saved.gpu_cg` and `saved.vbl_staged` ONLY after the write succeeds**
  - Deferred writing `saved.gpu_cg` until after `rlc_write_mgcg` succeeds (or register is already gated) and `saved.vbl_staged` until after `sysctl -w debug.phxfb_vbl_staged=0` succeeds.
- [x] **Fix partial-failure recovery in `gpu_smu_apply()`**
  - Tracks per-call success across `0x1b`/`0x1e`/`0x1d`; partial success writes `partial` to `gpu_smu.profile` so retries and AC restore always run, and `gpu_smu_restore()` attempts all 3 AC clocks without short-circuiting.
- [x] **Fix `rate_apply()` deleting `saved.hz` on transient display-wake errors**
  - Tracks `created_saved`; only removes `saved.hz` on failure if it was created during the same call.
- [x] **Handle AC boot race when `bringup5.sh` finishes after `MIN_UP`**
  - Added `always_on_pending()`, `apply_always_on()`, and bounded one-shot `start_boot_retry_if_needed()` (default 6 × 10 s in a clean subshell with `trap - EXIT HUP INT TERM` and `3<&-`, killed in `cleanup()`) that exits immediately once applied (0 steady-state polling).
- [x] **Clean FD inheritance in background subshells (`start_lw_guard_if_needed`, `cpu_cppc_cap_apply`, boot retry)**
  - Added `3<&-` on all background children and `trap - EXIT HUP INT TERM` in background subshells so no child holds the `notifyutil` FIFO FD or runs parent `cleanup()`.
- [x] **Fix `gpu_ip_pg` default mismatch (`0` vs `1`)**
  - Aligned `gpu_ip_pg_apply()` default to `1` to match header docs, `evaluate()`, `--status`, and `tune-macos-power.sh`.
- [x] **Bisect-friendly defaults check after recovery**
  - Added reusable isolated single-knob bisect harness (`Tools/power/bisect-power-knobs.sh`) and `--reload` / non-root `--status` warning / aligned `rate=0` defaults in `battery-saver-agent.sh`.
  - Live-verified individually on battery with `PhxBringup` build 38 (0 freezes, 0 WindowServer crashes, 0 `debug.phx_hang_kills`):
    - `baseline` (all OFF): `40.04 W` pkg (`58.3°C`), `gfx/fclk=2612/400 MHz` — PASS
    - `cc6` (`cpu_cc6=1` only): `41.25 W` pkg (masked by un-gated 2.6 GHz GPU), `cc6_on=1` — PASS
    - `gpu_cg` (kernel `debug.phx_cgpg=1` only): `14.08 W` pkg (**-26.0 W**), `0xec48=0x00060041` — PASS
    - `gpu_cg_gfxoff` (`cgpg=1` + `gfxoff=1`): `12.11 W` pkg (`+13` clean GFXOFF entries/exits) — PASS
    - `smu_800` (`800/800/400` only): `10.69 W` pkg, `gfx/fclk=800/400 MHz` — PASS
    - `smu_400` (`400/400/400` only): `10.00–10.01 W` pkg (`SetSoftMaxGfxClk(400)` OK; Phoenix SMU 13.0.4 hardware GFXCLK DPM0 floor is `800 MHz`, `FCLK=400 MHz`) — PASS
    - `combined` (Stage B Save: `400/400/400` + CC6 + CGPG + GFXOFF + DRR + DCN PG + unstaged VBL + EPP 240 + CPPC 16..75): **`4.97–5.11 W`** pkg (**-35 W / -87%**, `40.3°C`, `-16.97 W` battery) — PASS
    - `dark` (real display sleep -> wake): caught & fixed two real bugs in `battery-saver-agent.sh` (`com.apple.iokit.hid.displayStatus` never fires on `PhxAMDFB` -> added `com.apple.powerd.assertionpolicy` + `com.apple.system.powermanagement.useractivity`; `IODisplayWrangler` sleeps at `CurrentPowerState=1` not `0` -> map `0|1|2` to asleep and reorder CPPC cap to avoid throttling transition scripts); verified live `dark` entry (`epp=255`, `cppc_lim=16..42`, `6.75 W` pkg) and clean wake back to `save` (`epp=240`, `cppc_lim=16..75`, `drr=120Hz`, 0 crashes/hangs).

### 1.2 `Tools/power/amd-cpu-pm.c`
- [x] **Strict integer parsing (`endptr` validation)**
  - Replaced `strtoull(..., NULL, 0)` across all commands (`c6`, `epp`, `cppc`, `cap`) with `parse_u64_range()` checking empty strings, leading whitespace, `+`/`-` signs, `ERANGE`, trailing characters (`*end != '\0'`), and bounds before opening IOKit; verified with `clang -O2 -Wall -Wextra -Werror` and 18 invalid-arg test cases.

### 1.3 `EFI/OC/ACPI/SSDT-PCI-PM.dsl` (+ recompile `.aml`)
- [x] **Add Apple `_DSM` UUID check in `XPMD`**
  - Updated `XPMD` to take `(Arg0, Arg2)` across all 6 scopes and verify `Arg0 == ToUUID ("a0b5b7c6-1318-441c-b0c9-fe695eaf949b")` before answering `0x03` / property package; recompiled `EFI/OC/ACPI/SSDT-PCI-PM.aml` (611 bytes, 0 errors, 0 warnings) with Intel `iasl` 20260408 and verified via `iasl -d` round-trip disassembly.
- [x] **Verify on real hardware that disabling `GP17.XHC1` / `GP19.XHC4` / `GPP7.DEV0` / `GP17.MP2C` / `GP17.HDAU` / `GP17.ACP` did not break wake, USB, EC, or I2C**
  - Verified live after reboot with the UUID-checked `SSDT-PCI-PM.aml` (611 B): `HDAU@0,1`, `XHC1@0,4`, `ACP@0,5`, and `XHC4@0,4` report `#disabled` with normal boot, USB, EC, and touchpad operation.

---

## Track 2 — `nullarc` (`redmibook-15bf`) Low-Risk Driver & Boot-Script Optimizations

### 2.1 `src/phxaccel/accel/phxfb.cpp` — Demand-Driven VBL (0 Hz Static Idle) & Battery 60 Hz Pacing
- [x] **Implement real `PhxAMDFB::setInterruptState(void *iref, UInt32 state)`** (`nullarc@1404ccb`)
  - Implemented per-slot atomic `enabled` tracking in `fVbl[4]` with lock-free Dekker stop/kick (`fVblArmed` / `fVblSlowWait`), `phxVblNotifyPresent()` kick from `NVDisplayPipe::performTransaction()`, single-shot DRR idle-drop tick before stopping into 0 Hz static idle, preserved 2 Hz heartbeat during `fBlDark` when a slot remains enabled (avoiding the `b55302b` WindowServer dark-flush deadlock), and runtime kill switch/telemetry sysctls (`debug.phxfb_vbl_ondemand=1`, `phxfb_vbl_en_mask`, `phxfb_vbl_stops`, `phxfb_vbl_kicks`).
  - Live-verified on hardware: `debug.phxfb_vbl_ondemand=1`, `phxfb_drr_cur_hz` drops `120 -> 48`, and `phxfb_vbl_en_mask` drops `3 -> 2` when idle (Slot 0 `IOFramebuffer` disables VBL on demand, while Slot 1 `IOAccelDisplayPipe` stays enabled).
  - **Completed in Round 2 (Fix 3B):** added `debug.phxfb_vbl_slot1_idle_hz` (default `2`, kill switch `0`, range `1..10`) with Dekker `SEQ_CST` + post-enter `fVblSlowWait` re-arm guard, dropping awake idle VBL from `48/s` to `~2–7/s` (live 5 s static sample: `7 VBL/s` / `39 ticks` with `kicks=+2`, `drr_cur=48`, `gfxoff=1`, instant smooth 120 Hz wakeup).
- [x] **Fix `displayPower()` early return when `!fBacklight`** (`nullarc@1404ccb`)
  - Removed `!fBacklight` from the early return so `fBlDark`, `gPhxBacklightDark`, and VBL timer transitions still execute even when `-phxbloff` is set or PWM fails to attach (while still guarding PWM MMIO reads/writes with `if (fBacklight)`).
- [x] **Add battery refresh-rate pacing / dynamic refresh rate (`PhxDRR`)** (`nullarc@1404ccb`, `EFI@891f0c5`)
  - Implemented hardware **PhxDRR** in `PhxAccel` (`debug.phxfb_drr`, `drr_min_hz`/`drr_max_hz`/`drr_cur_hz`/`drr_idle_ms`/`drr_transitions`, `phxDrrNotifyPresent()` via `OTG_V_TOTAL`, plus `debug.phxfb_dcn_pg` unused-block power gating) and wired `drr_apply` into `battery-saver-agent.sh` (`891f0c5`).
  - Added standalone auto-reverting VESA DSC 1.1 48–120 Hz single-pipe / ODM 2:1 test harness (`Tools/power/edp-dsc120-test.py`, `891f0c5` / `3979fea`).
  - *Note:* Software `debug.phxfb_vbl_div` divider remains optional only if a fixed base rate without DRR headroom still needs sub-base pacing.

### 2.2 `src/phxbringup/PhxBringup.cpp` — Stop Unnecessary CPU Spin & Idle Watchdog Wakeups
- [x] **Make `hangTick()` on-demand (zero idle wakeups)** (`nullarc@f0713da`, build 38)
  - Armed `hangCall` only from `gpuSubmit()` and `deferClient()` via `armHangLocked()`; `hangTick()` stops re-arming when `hasPendingHangWorkLocked()` sees both queues and `retiringClients` idle; `setPowerState(0)` cancels `hangCall` and `setPowerState(1)` re-arms only if pending work exists.
  - Live-verified on hardware (`phx-build = 38`): `debug.phx_hang_ticks` stops ticking (`0/s`) as soon as queues drain and `debug.phx_gfxoff_active=1`.
- [x] **Eliminate 1 ms 100%-CPU busy-spin in `doWaitSeq()`** (`nullarc@f0713da`, build 37+; hardened in build 39 `317d656`)
  - Implemented via `sysctl debug.phx_wait_spin_us` (range `0..1000`, default `50` µs) backed by `PhxBringup::waitSleepUs()` instead of unconditionally spinning 1,000 µs; switched to `THREAD_UNINT` (clamped `<= 1000 µs`) in build 39 (Fix 2B) so pending signals cannot trigger a tight spin.
  - Wired into `battery-saver-agent.sh` & `tune-macos-power.sh` in Round 2 (Fix 4E: `bat_wait_spin_us=10`, `ac_wait_spin_us=50`, restored on AC / `--restore`).

### 2.3 `tools/phxctl/phxboot.sh` & `bringup5.sh`
- [x] **Eliminate `watch_hangs()` 15 s eternal `ls | grep` polling loop** (`nullarc@c697c0b`)
  - Added zero-polling `kqueue(EVFILT_VNODE)` directory watcher `tools/phxctl/phxwatch.c` (blocks in kernel `kevent()` with 0 timers/wakeups until `/Library/Logs/DiagnosticReports` changes) and updated `watch_hangs()` to use `$G/phxctl/phxwatch` (with graceful `sleep 15` fallback).
  - Live-verified on hardware: `/Users/Shared/gpu/phxctl/phxwatch /Library/Logs/DiagnosticReports` resident under `phxboot.sh` with 0 periodic polling.
- [x] **Apply GC 11.0.1 clock/power gating in kernel (`PhxBringup` build 37)**
  - Superseded the `bringup5.sh` `0xec48` workaround with kernel-managed full GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG (`PhxBringup::setCgPgEnabled()`, `debug.phx_cgpg=1`) in `PhxBringup` build 37 (`891f0c5`), automatically preferred by `battery-saver-agent.sh` (with `0xec48` userland fallback kept for older builds).

---

## Round 2 — Concurrency, Dark-Mode DRR, Slot-1 Idle VBL & Userland Hardening (`AGENT-FIX-RUNBOOK-R2.md`)

- [x] **Phase 1 — Live `PciRoot(0x1)` ASPM Pre-Flight Audit**
  - Verified on hardware via `ioreg`: `PCI0` matches `PciRoot(0x1)`, and `"pci-aspm-default" = 2` (L1) is active on all 4 entries (`GPP6@20002`, Intel AX210 `WLAN@0` `8086:2725`, `GPP8@20004`, KIOXIA BG5 `NVME@0` `1e0f:000c`).
  - Board HDA (`pci1022,15e3@0,6`) has no `AppleHDA`/`AppleALC` loaded on macOS Tahoe, so the legacy `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x6)` key is unused (left untouched to avoid unnecessary ESP edits).
- [x] **Phase 2 — `PhxBringup.kext` Build 39 (`nullarc@317d656`, `EFI@cea24b2`)**
  - **Fix 2A (CRITICAL):** Removed `beginAccess()`/`endAccess()` from `gfxOffIdleWork()` to eliminate the ABBA deadlock with `PhxBringup::stop()` holding `IORWLockWrite(lifecycleLock)` across `thread_call_cancel_wait(gfxOffCall)`; serialized re-arm checks under `gfxOffLock`.
  - **Fix 2B (MEDIUM):** Switched `waitSleepUs()` to `THREAD_UNINT` (clamped `<= 1000 µs`) to prevent signal-induced tight spins in `doWaitSeq()`.
  - **Fix 2C (MEDIUM):** Retried `PHX_PPSMC_DisallowGfxOff` once after `IODelay(200)` on failure and kept `gfxOffAllowed`/`gGfxOffActive` honest if both fail.
  - Verified live (`phx-build = 39`, identical undefined KPI symbols vs build 38, `gfxoff entries/exits = 156/156`, `0` hang kills).
- [x] **Phase 3 — `PhxAccel.kext` Dark 48 Hz DRR, Slot-1 2 Hz Idle VBL & Atomics**
  - **Fix 3A (HIGH):** `PhxAMDFB::displayPower(false)` locks hardware `OTG_V_TOTAL` at `drrIdleTargetMilliHz()` (48 Hz) when `gDrrEnable`; `displayPower(true)` immediately restores `drrActiveTargetMilliHz()` (120 Hz); `setDrrEnabled(true)` and `recalibrateBase()` also respect `fBlDark`.
  - **Fix 3B (HIGH ROI):** Added `debug.phxfb_vbl_slot1_idle_hz` (default `2`, `0` = off, `1..10`) slow-pacing Slot-1 idle VBL with Dekker `SEQ_CST` re-check and post-enter 1 ms re-arm guard.
  - **Fix 3C (MINOR):** Replaced `IODelay(25000)` with `IOSleep(25)` in `recalibrateBase()` and atomized `fFrameNs` / `gPhxFrameAbs` loads/stores across `phxfb.cpp` and `nvrm-accel.cpp`.
- [x] **Phase 4 — `Tools/power/` Userland Fixes**
  - **Fix 4A (HIGH):** `battery-saver-agent.sh` `drr_apply dark` keeps `debug.phxfb_drr=1` (no longer resets to `0` / 120 Hz during display sleep).
  - **Fix 4B (MEDIUM):** `amd-cpu-pm.c` `CMD_CAP` uses `sigprocmask(SIG_BLOCK, ...)` + `sigsuspend(&oldmask)` (eliminates signal-before-`pause()` hang race; verified 100/100 immediate-`SIGTERM` iterations exit 0 and `clang -O2 -Wall -Wextra -Werror` 0 warnings).
  - **Fix 4C (MEDIUM):** `cpu_cppc_cap_restore()` & `cpu_cppc_cap_apply()` verify `pgrep -x redmibook-amd-cpu-pm` before signalling/reusing a saved PID.
  - **Fix 4E (MINOR):** Wired `bat_wait_spin_us=10` / `ac_wait_spin_us=50` for `debug.phx_wait_spin_us` in `battery-saver-agent.sh` and `tune-macos-power.sh` (12/12 unit tests PASS).
- [x] **Phase 5 — Live Hardware Verification Summary (Battery, 2026-12-30)**
  - **Dark-mode DRR check (`/tmp/dark-drr-check.log`):** `dark_drr=48`, `dark_drr_en=1`, `dark_drr2=48`, `dark_gfxoff=1`, `dark_vbl = 10 ticks / 5 s (2.0 VBL/s)`, clean wake back to `save` (`cppc_lim=16..75`, `epp=240`, `wait_spin_us=10`).
  - **Static awake desktop VBL check:** `static VBL/s = 7 (delta=39 over 5 s, kicks=+2, en_mask=2, drr_cur=48, gfxoff=1)` vs `48 VBL/s` prior (-85%), smooth instant 120 Hz wakeup on mouse/window input.
  - **Battery `power-audit.sh` Before (`15:14:28`, b37) vs After (`16:41:44`, b39 + R2, 3 min post-boot):**
    - Battery draw: **`-29.85 W` → `-15.65 W`** (**-14.20 W / -47.6%**); `TimeRemaining`: `126 min` → **`226 min`** (**+79%**).
    - SoC package power / temp: `18.08 W` (`48.2°C`) → **`8.25 W`** (`42.6°C`; static bisect floor `4.97 W`).
    - Total `TMR (0xdd)` interrupts: `276.4/s` → **`141.9/s`** (**-48.7%**); `IPI (0xde)`: `287.2/s` → **`200.2/s`** (**-30.3%**).
    - `ALL_TASKS` idle wakeups / CPU time: `265.6/s` (`215.6 ms/s`) → **`161.9/s`** (**`106.0 ms/s`**); 5 s CPU idle `92.28%` → **`98.10%`**.
  - **Battery 60 Hz `PhxDRR` Cap (`bat_drr_max_hz=60` + immediate `drr_apply()` re-arm fix, 50% brightness, no USB flash drive, 2026-12-30):**
    - Active IDE/WindowServer (`60 Hz` ceiling vs `120 Hz`): `WindowServer` CPU `53.0% → 24.4%` (`-54%`), `Non-SoC` `6.13 W → 3.32–3.87 W`, battery draw `-14.39 W → -10.97 W` (`-11.03 W` avg).
    - Settled light/idle (`48 Hz` + `GFXOFF=1`, `21:42:59`): **`-7.61 W` instant / `-8.07 W` avg** (`~7.2–7.6 h` projected on `57.8 Wh` / 80.5% health battery; `115 min` remaining at `28%` SoC).

---

## Track 3 — Deeper Hardware Power Experiments (After Track 1 & 2 Are Rock-Solid)

- [x] **Real AMD Phoenix GFXOFF (`0x19` AllowGfxOff / `0x1A` DisallowGfxOff) with kernel refcount gate**
  - Implemented in `PhxBringup` build 37 (`891f0c5`): `gfxOffDisallow()` / `gfxOffAllow()` refcount gate, `isGcRegRange()` GC MMIO guard, idle debounce (`gfxOffIdleTick()` / `gfxOffIdleWork()`), `setPowerState(0/1)` sleep/wake hooks, and `debug.phx_gfxoff*` sysctls (`en`, `active`, `delay_ms`, `entries`, `exits`).
  - Wired into `battery-saver-agent.sh` (`gpu_gfxoff_apply` with AC 200 ms / Save 100 ms / Dark 50 ms idle debounce).
- [x] **CPU Core Performance Boost (`CPB`) & SMU PPT/STAPM limits via `AMDRyzenCPUPowerManagement` 3.52.1**
  - *Implemented & live-verified on hardware (2027-01-01, `~/Documents/bisect-power-knobs-20270101-110947.log`, `3/3 PASS`)*:
    - `Tools/power/amd-cpu-pm.c`: added `cpb [0|1]` (sel 11 16 B `structureOutput` read / sel 12 `MSR 0xC0010015[25]` write + readback), `stapm [5000..65000|--nowait]` (sel 62/36 + PM Table `0x004C0007` live read / sel 41 mobile APU RSMU `0x31/0x32/0x33` write + readback with `5..65 W` guardrails), and appended `cpb_on`/`cpb_supported`/`stapm_set_mw` to `status` (`clang -O2 -Wall -Wextra -Werror`, 18 invalid-arg + non-root `0xe00002c1` tests PASS).
    - `Tools/power/battery-saver-agent.sh` & `Tools/power/tune-macos-power.sh`: wired opt-in (`cpu_cpb=0`, `cpu_stapm=0` by default — preserves Stage B / S4 / `Fn+K`) per-mode profiles (`bat_cpb`/`dark_cpb`/`ac_cpb`, `bat_stapm_mw=15000`/`dark_stapm_mw=12000`/`ac_stapm_mw=0`) with STT-drift-proof `saved.stapm_mw` capture (`fast_lim_mw` on Balanced/Turbo, `stapm_lim_mw` on `Fn+K` Quiet `<=20 W`), no-raise clamp, same-value write deduplication, S4 cache reset, and unit tests PASS.
    - `Tools/power/bisect-power-knobs.sh`: added isolated `cpb_off` and `stapm_15w` stages verifying instantaneous `driver_set_mw`/`fast_lim_mw`/`slow_lim_mw` (accounting for Phoenix PM Table `0x000` exponential STAPM slew). Live AC bisect (`PhxBringup` b44): `baseline` `44.14 W / 58.5°C` → `cpb_off` `43.87 W` (`52.34 → 45.11 W` under heavier load, `cpb_on=0` verified) → **`stapm_15w` `15.00 W` (`-29.14 W` / `-7.2°C`, `51.3°C`)**, 0 crashes/hangs, exact `0 mW` restore drift (`54789 → 54789 mW`, `cpb_on=1`, `cc6_on=1`).
- [x] **Touchpad `VoodooI2CHID` idle polling backoff (or Phoenix `AMDI0030` GPIO IRQ fix)**
  - Fixed all 5 `VoodooGPIOAMD` 1.1 bugs in clean `VoodooGPIO` 1.2.0 (`Tools/voodoogpio-amd/`, offline-validated against Tahoe `25G342` `BootKernelExtensions.kc`), restored `org.coolstar.VoodooGPIO = 1.1` in `VoodooI2C/Info.plist`, and disabled `SSDT-TPD0.aml` + `TPD0 _CRS → XCRS`.
  - Verified live on hardware: `TPD0` runs in native **`Interrupt Mode = "GPIO"`** (`AMDI0030` IRQ 7, pin 8 Level-Low, `6079/6079` dispatched, `0` spurious/empty/storms, **`0.00 Hz` idle wakeups**, polling `IOTimerEventSource` eliminated; `-vgpioamdoff -vi2c-force-polling` kept as instant fallback to gated polling). Battery `power-audit.sh` (`21:12:59`, `up 3 mins` with `XHC1` webcam restored and +45% higher active CPU `181.69 ms/s`): **`Pkg idle` wakeups dropped `109.73 → 95.18/s`** (first run `<100/s`, `-21.11/s` vs `16:41:44`), `Energy Impact` `6.89 → 6.48`, SoC `8.81 → 8.49 W`, battery `-14.65 W`, `0.00/s` idle GPIO/I2C IRQs.
- [ ] **PCIe D3hot / ASPM L1.2 & `00:08.1/00:00.6` (Senary SN6140 HDA) audit**
  - *Partial progress (`389a3a8`, updated 2026-12-31)*: `GPP6/WLAN` (Intel AX210) CLKREQ# + LTR (`pci-max-latency`) + 8 B ASPM L1.2 (`pci-l1pm-control`, 150 µs `T_PON`) verified live across reboots and synced to `EFI/OC/config.plist` (dead `GPP7/DEV0` entries pruned; `GPP8/NVME` kept at L1 pending staged test via `Tools/power/sync-esp-pcie-pm.sh`); Senary SN6140 audio (`0/s` idle IRQ) and RTS525A restored. Phoenix SMU PM Table (`0x004C0007`) per-domain telemetry wired into `Tools/power/amd-cpu-pm.c` (`pmtable`), `power-audit.sh`, and `phase0d-probe.sh`.
- [ ] **DCN 3.1.4 eDP dark-idle scanout blanking & deeper CG/GFXOFF (S4 Hibernation DONE & promoted 2026-12-31)**
  - *Tracked in full audited spec*: see [`NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md`](NULLARC-EXTREME-POWER-S4-AUDIT-SPEC.md) (v2) for the two-round-reviewed roadmap (Phase 0a–0d → Phase 1–4). Non-blanking DCN 3.1.4 savings (`VBIOSSMC`, `dcn_pg`, `PhxDRR`) are live; `PhxBringup` b44 (`FAB60E62…`, `nullarc@5f72796`/`431038d`, kernel GPU cold rebuild + `mesboot` B-73/74/75 SDMA idle → 800 MHz / 0.70 V) is synced into `EFI/OC/Kexts/PhxBringup.kext` alongside `PhxAccel` 120 Hz panel cold restore (`nullarc@f167b89`/`809e8ee`); Phase 0d PM Table observability & baseline logging tooling is ready (note B-73 observed battery GFXOFF raising CPU Core 0/1 C0, so live host currently keeps `gpu_gfxoff=0` pending follow-up A/B).
  - *Phase 3A + Phase 3B live S4 PASSED & promoted into default `EFI/OC/` (2026-12-31)*:
    - Phase 3A (pure GOP, AC): `kern.hibernatecount=1`, `sleepimage=1.54 GB`, 103 s power-off, `WakeTime=2.453 s`.
    - Phase 3B (full Radeon 780M 120 Hz M2 + `battery-saver-agent.sh` `resync_after_hibernate()`, battery 100%): `kern.hibernatecount=1`, `Wake from Standby [CDNVA] (BATT)`, `hibmode=25`, `rd=114 ms`, **`WakeTime=2.368 s`**, `debug.phx_gpu_rebuilds=1` (17 steps in **`703 ms`**, `phx_irq_count 17683 → 25884`, `phx_hang_kills=0`, live PM Table `socket=6.79 W`, `34.5°C`, `gfx=800 MHz/0.700 V`, `fclk/uclk/mclk=400 MHz`, `dcf=200/131 MHz`), `debug.phxfb_panel_restores=1` (`step=0`, **`93 ms`**, `dsc120=1`, `drr=48..60 Hz`, `zerocopy=3`, `zc_flips 3096 → 4324`), CPU PM restored (`cc6_on=1`, `cppc_active=1`, `epp=240`, `cppc_lim=16..75`), all non-GPU peripherals alive (AX210 Wi-Fi + L1.2, Intel BT `v12490`, SimpleHDA, VoodooGPIO `10440/10440`).
    - Promoted `HibernationFixup 1.5.4` into `EFI/OC/Kexts/HibernationFixup.kext` + 1 B `AppleACPIPlatform` `_S4` patch + `DisableRtcChecksum=True` + `HibernateMode=NVRAM` + `HibernateSkipsPicker=True` + `hbfx-ahbm=65` (no `-hbfxdbg`) into default `EFI/OC/config.plist`, and aligned `Tools/power/tune-macos-power.sh` battery `pmset` to `hibernatemode 25` + `standby 1`. Remaining items: Phase 0d 3×10 min post-B-73 baselines, Phase 1/2 DCN dark blanking / single-pipe A/B, and optional `GPP8/NVME` L1.2.
