# Power Optimization TODO & Engineering Backlog (Redmi Book Pro 15 2023)

> **Recorded:** 2026-12-30  
> **Repos covered:**
> - `EFI` (`nullarc-native-mode`, baseline `9ccb82a`)
> - `nullarc` (`redmibook-15bf`, baseline `0bfcd0c`)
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
- [ ] **Guard against PCI MMIO `0xffffffff` in `phx_rlc_ready()` and `gpu_cg_apply()`** (`L286-L295`, `L322-L343`)
  - Problem: `0xffffffff & 1 == 1` passes the RLC-ready check if the GPU BAR is unmapped/reset/D3, causing `saved.gpu_cg` to store `0xffffffff` and `wreg 0xec48 0xfffff8d9`.
  - Fix: Explicitly reject `0xffffffff` (and `0x00000000` for `0xec48`).
- [ ] **Write `saved.gpu_cg` and `saved.vbl_staged` ONLY after the write succeeds** (`L334-L342`, `L397-L403`)
  - Problem: Both state files are written *before* `rlc_write_mgcg` / `sysctl -w`; a transient safe-mode busy failure leaves `saved.gpu_cg` on disk so `evaluate()` never retries and `--status` falsely reports `gpu_cg_active=1`.
- [ ] **Fix partial-failure recovery in `gpu_smu_apply()`** (`L369-L374`)
  - Problem: If `0x1b` (GFX) succeeds and `0x1e` (FCLK) or `0x1d` (SOC) fails, `gpu_smu.profile` is never written, so `gpu_smu_restore()` skips restoring AC clocks and leaves GFX capped at 800 MHz on AC.
  - Fix: Track per-call success; if *any* of the 3 SMU caps succeeded, mark `gpu_smu.profile` (e.g. `partial`) so AC restore always runs.
- [ ] **Fix `rate_apply()` deleting `saved.hz` on transient display-wake errors** (`L183-L199`)
  - Problem: On `dark -> save` wake, if `panel-rate set` fails transiently while WindowServer is waking, `rm -f "$STATE_DIR/saved.hz"` erases the saved original refresh rate so AC restore never returns to 120 Hz.
  - Fix: Only remove `saved.hz` on failure if created during the same call.
- [ ] **Handle AC boot race when `bringup5.sh` finishes after `MIN_UP` (90 s)** (`L499-L509`)
  - Problem: Staying on AC with no power/display events means `gpu_cg_apply` won't retry after a single early miss.
  - Fix: Bounded one-shot startup retry (e.g. up to 6 × 10 s in a clean subshell with closed extra FDs and reset traps, per UniXNU `cb921a567`) that exits immediately once applied (0 steady-state polling).
- [ ] **Clean FD inheritance in background subshells (`start_lw_guard_if_needed`)** (`L251-L278`)
  - Close any inherited notification FDs (`3<&-`) and reset traps so child subshells never hold FIFO/lock handles.
- [ ] **Bisect-friendly defaults check after recovery**
  - Verify individually on real hardware whether **CC6 (`cpu_cc6=1`)**, **FCLK=400 / SOC=400 in dark/save**, or **MGCG+FGCG (`gpu_cg=1`)** triggered the freeze before re-enabling all of them simultaneously.

### 1.2 `Tools/power/amd-cpu-pm.c`
- [ ] **Strict integer parsing (`endptr` validation)** (`L87-L119`)
  - Replace `strtoull(argv[2], NULL, 0)` with full `endptr` + empty-string validation so typos never silently parse as `0` (disabling CC6 or setting EPP=0).

### 1.3 `EFI/OC/ACPI/SSDT-PCI-PM.dsl` (+ recompile `.aml`)
- [ ] **Add Apple `_DSM` UUID check in `XPMD`** (`L31-L48`)
  - Verify `Arg0 == ToUUID("a0b5b7c6-1318-441c-b0c9-fe695eaf949b")` before answering `0x03` / property package, so standard PCIe Firmware `_DSM` UUID queries from `IOPCIFamily` return `Buffer(One){0x00}`.
- [ ] **Verify on real hardware that disabling `GP17.XHC1` / `GP19.XHC4` / `GPP7.DEV0` / `GP17.MP2C` / `GP17.HDAU` / `GP17.ACP` did not break wake, USB, EC, or I2C** (bisect if needed by disabling `SSDT-PCI-PM.aml` first during recovery).

---

## Track 2 — `nullarc` (`redmibook-15bf`) Low-Risk Driver & Boot-Script Optimizations

### 2.1 `src/phxaccel/accel/phxfb.cpp` — Demand-Driven VBL (0 Hz Static Idle) & Battery 60 Hz Pacing
- [ ] **Implement real `PhxAMDFB::setInterruptState(void *iref, UInt32 state)`** (`L468`, `L98`, `L240-L264`)
  - Current bug: `setInterruptState` is a no-op stub, so `vblFire()` fires unconditionally at 120 Hz (240–360 TMR IRQs/s with staged VBL) even when the desktop is completely static and WindowServer disabled VBL — continuously waking cores out of CC6.
  - Fix:
    - Track `bool enabled` per `Irq` slot in `fVbl[4]`.
    - Only invoke callbacks for enabled slots; if no slot is enabled and no `nvaccel_iop_vsync` swap is pending (`nvrm-accel.cpp#L1145-L1150`), stop re-arming `fVblTimer` → **0 VBL wakeups/s at static desktop**.
    - Immediately re-arm `fVblTimer` inside `setInterruptState(iref, 1)` and add a lightweight kick hook from `NVDisplayPipe::performTransaction()` if `gIopVsync` is active.
- [ ] **Fix `displayPower()` early return when `!fBacklight`** (`L350`)
  - Ensure `fBlDark` still transitions and stops `fVblTimer` during display sleep even if `-phxbloff` or PWM failed to attach.
- [ ] **Add battery refresh-rate pacing (`sysctl debug.phxfb_vbl_div` = 1 or 2, or second 60 Hz mode)** (`L240-L264`, `L403-L411`)
  - Because `NVDisplayPipe::performTransaction()` copies each 3200×2000 frame (25.6 MB) by CPU (`movntdq`, [nvrm-accel.cpp#L1265-L1293](file:///D:/Python/hackintosh/nullarc/src/phxaccel/accel/nvrm-accel.cpp#L1265-L1293)), halving active VBL cadence on battery cuts both GPU renders and CPU scanout copy bandwidth from **3.07 GB/s → 1.54 GB/s**.
  - Wire `battery-saver-agent.sh` to toggle `debug.phxfb_vbl_div=2` in Save mode and `1` in Normal mode.

### 2.2 `src/phxbringup/PhxBringup.cpp` — Stop Unnecessary CPU Spin & Idle Watchdog Wakeups
- [ ] **Make `hangTick()` on-demand (zero idle wakeups)** (`L397-L403`, `L1059-L1068`, `L506-L515`)
  - Currently fires every 500 ms forever even with empty queues or while `isSleeping == true`.
  - Fix: Arm `hangCall` only from `gpuSubmit()` and `deferClient()`; when `hangCheck()` sees both queues idle and no deferred clients, stop re-arming; cancel on `setPowerState(0)`.
- [ ] **Eliminate 1 ms 100%-CPU busy-spin in `doWaitSeq()`** (`L2428-L2441`)
  - Currently busy-spins `IODelay(50)` for a full 1,000 µs on every GPU fence wait before calling `IOSleep(1)`.
  - Fix (inspired by UniXNU `PianoPollBackoff.h`): Add `sysctl debug.phx_wait_spin_us` (e.g. default `100` µs on AC, set to `0`–`20` µs on battery by `battery-saver-agent.sh`), then yield/sleep with tiered backoff instead of burning C0 boost clocks.

### 2.3 `tools/phxctl/phxboot.sh` & `bringup5.sh`
- [ ] **Eliminate `watch_hangs()` 15 s eternal `ls | grep` polling loop** (`phxboot.sh#L101-L124`)
  - Replace with a `launchd` `WatchPaths: ["/Library/Logs/DiagnosticReports"]` trigger or a minimal `kqueue(EVFILT_VNODE)` watcher → **0 wakeups unless a WindowServer crash report actually appears**.
- [ ] **Optional: apply GC 11.0.1 MGCG+FGCG (`0xec48`) right after `bringup5.sh`/`full.sh`** (once verified 100% stable)
  - Avoids the 90 s post-boot gap and AC boot race.

---

## Track 3 — Deeper Hardware Power Experiments (After Track 1 & 2 Are Rock-Solid)

- [ ] **Real AMD Phoenix GFXOFF (`0x19` AllowGfxOff / `0x1A` DisallowGfxOff) with kernel refcount gate**
  - `PhxBringup.cpp#L2151-L2152` already whitelists `0x19`/`0x1A`, and `gpuSubmit()` only touches BAR0 VRAM + NBIO HDP flush + BAR2 doorbell (no GC MMIO).
  - Borrow UniXNU `A830PowerState` (`OOB_GPU` refcount + `A830ComputeHold` burst grace period, commit `16372d4a1`):
    1. Wrap all GC MMIO paths in `PhxBringup` (`readRegs`, `writeReg`, `killWaves`) with a kernel `gfxOffDisallow()` / `gfxOffAllow()` refcount.
    2. Start conservatively with **dark-idle-only GFXOFF** (in `setPowerState(0)` after queues drain → `AllowGfxOff`; on wake → `DisallowGfxOff`), guarded by the 3-min watchdog.
    3. Only after dark-idle GFXOFF is proven rock-solid, evaluate delayed frame-to-frame GFXOFF.
- [ ] **CPU Core Performance Boost (`CPB`) & SMU PPT/STAPM limits via `AMDRyzenCPUPowerManagement` 3.52.1**
  - Kext already exports `setCPBState(bool)`, `setCppcPerfLimits`, and `setPowerLimits` — evaluate adding optional battery-only boost/PPT capping to `amd-cpu-pm.c` if active browsing still spikes package power.
- [ ] **Touchpad `VoodooI2CHID` idle polling backoff (or Phoenix `AMDI0030` GPIO IRQ fix)**
  - Measure `VoodooI2C` interrupt/wakeup share in `powermetrics` once VBL is gated to 0 Hz; port UniXNU `PianoPollBackoff.h` (active 8 ms → idle 40–50 ms → dark paused) if `VoodooI2C` becomes the top CC6 breaker.
- [ ] **PCIe D3hot / ASPM L1.2 & `00:08.1/00:00.6` (Senary SN6140 HDA) audit**
  - Check whether disabled external `GPP7.DEV0` (RTS525A) or unbound HDA sits in D0 without ASPM, blocking deeper Package C-states.
- [ ] **DCN 3.1.4 eDP dark-idle scanout blanking (high risk, last priority)**
  - Currently `PhxAMDFB::displayPower(false)` only cuts backlight `PANEL_BLON` while OTG0 keeps scanning 3200×2000@120 Hz from LPDDR5. Only explore after GFXOFF, and only with verified eDP link re-training.
