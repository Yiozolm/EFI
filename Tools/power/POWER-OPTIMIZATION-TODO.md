# Power Optimization TODO & Engineering Backlog (Redmi Book Pro 15 2023)

> **Recorded:** 2026-12-30 (backfilled after `891f0c5`)  
> **Repos covered:**
> - `EFI` (`nullarc-native-mode`, baseline `891f0c5`)
> - `nullarc` (`redmibook-15bf`, baseline `0bfcd0c` + `PhxBringup` build 37 / `PhxAccel` DRR+DCN-PG builds)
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
- [ ] **Guard against PCI MMIO `0xffffffff` in `phx_rlc_ready()`, `gpu_cg_apply()`, and `vbios_smc_send()`** (`L353-L361`, `L390-L423`, `L498-L522`)
  - Problem: `0xffffffff & 1 == 1` passes the RLC-ready check if the GPU BAR is unmapped/reset/D3, causing `saved.gpu_cg` to store `0xffffffff` and `wreg 0xec48 0xfffff8d9` (and `vbios_smc_send` to treat `0xffffffff` as a non-zero response).
  - Fix: Explicitly reject `0xffffffff` (and `0x00000000` for `0xec48`).
- [ ] **Write `saved.gpu_cg` and `saved.vbl_staged` ONLY after the write succeeds** (`L411-L421`, `L646-L651`)
  - Problem: Both state files are written *before* `rlc_write_mgcg` / `sysctl -w`; a transient safe-mode busy failure leaves `saved.gpu_cg` on disk so `evaluate()` never retries and `--status` falsely reports `gpu_cg_active=1`.
- [ ] **Fix partial-failure recovery in `gpu_smu_apply()`** (`L600-L621`)
  - Problem: If `0x1b` (GFX) succeeds and `0x1e` (FCLK) or `0x1d` (SOC) fails, `gpu_smu.profile` is never written, so `gpu_smu_restore()` skips restoring AC clocks and leaves GFX capped on AC.
  - Fix: Track per-call success; if *any* of the 3 SMU caps succeeded, mark `gpu_smu.profile` (e.g. `partial`) so AC restore always runs.
- [ ] **Fix `rate_apply()` deleting `saved.hz` on transient display-wake errors** (`L194-L216`)
  - Problem: On `dark -> save` wake, if `panel-rate set` fails transiently while WindowServer is waking, `rm -f "$STATE_DIR/saved.hz"` erases the saved original refresh rate so AC restore never returns to 120 Hz.
  - Fix: Only remove `saved.hz` on failure if created during the same call.
- [ ] **Handle AC boot race when `bringup5.sh` finishes after `MIN_UP` (90 s)** (`L835-L867`)
  - Problem: Staying on AC with no power/display events means `gpu_cg_apply` / `gpu_gfxoff_apply` / `dcn_lp_apply` / `drr_apply` won't retry after a single early miss.
  - Fix: Bounded one-shot startup retry (e.g. up to 6 × 10 s in a clean subshell with closed extra FDs and reset traps, per UniXNU `cb921a567`) that exits immediately once applied (0 steady-state polling).
- [ ] **Clean FD inheritance in background subshells (`start_lw_guard_if_needed`)** (`L313-L343`)
  - Close any inherited notification FDs (`3<&-`) and reset traps so child subshells never hold FIFO/lock handles.
- [ ] **Fix `gpu_ip_pg` default mismatch (`0` vs `1`)** (`L476` vs `L844`, `L923`)
  - `gpu_ip_pg_apply()` defaults `gpu_ip_pg` to opt-in `0`, while `evaluate()` (`L844`) and `--status` (`L923`) use `conf_get gpu_ip_pg 1`.
- [ ] **Bisect-friendly defaults check after recovery**
  - Verify individually on real hardware whether **CC6 (`cpu_cc6=1`)**, **FCLK=400 / SOC=400 in dark/save**, or **MGCG+FGCG (`gpu_cg=1`)** triggered earlier freezes before treating all defaults as finalized (note: `PhxBringup` build 37 kernel `debug.phx_cgpg=1` and `debug.phx_gfxoff=1` are now live).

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
  - Current bug: `setInterruptState` is still a no-op stub, so `vblFire()` fires unconditionally even when the desktop is completely static and WindowServer disabled VBL — continuously waking cores out of CC6.
  - *Partial progress (`891f0c5` + `PhxAccel`)*: `debug.phxfb_vbl_idle_coalesce=1` has been added and wired into `battery-saver-agent.sh` to skip staged VBL early wakeups when no frame was presented recently; true 0 Hz VBL gating via `setInterruptState` remains TODO.
  - Fix:
    - Track `bool enabled` per `Irq` slot in `fVbl[4]`.
    - Only invoke callbacks for enabled slots; if no slot is enabled and no `nvaccel_iop_vsync` swap is pending (`nvrm-accel.cpp#L1145-L1150`), stop re-arming `fVblTimer` → **0 VBL wakeups/s at static desktop**.
    - Immediately re-arm `fVblTimer` inside `setInterruptState(iref, 1)` and add a lightweight kick hook from `NVDisplayPipe::performTransaction()` if `gIopVsync` is active.
- [ ] **Fix `displayPower()` early return when `!fBacklight`** (`L350`)
  - Ensure `fBlDark` still transitions and stops `fVblTimer` during display sleep even if `-phxbloff` or PWM failed to attach.
- [x] **Add battery refresh-rate pacing / dynamic refresh rate (`PhxDRR`)** (`L240-L264`, `L403-L411`)
  - Implemented hardware **PhxDRR** in `PhxAccel` (`debug.phxfb_drr`, `drr_min_hz`/`drr_max_hz`/`drr_cur_hz`/`drr_idle_ms`/`drr_transitions`, `phxDrrNotifyPresent()` via `OTG_V_TOTAL`, plus `debug.phxfb_dcn_pg` unused-block power gating) and wired `drr_apply` into `battery-saver-agent.sh` (`891f0c5`).
  - Added standalone auto-reverting VESA DSC 1.1 48–120 Hz single-pipe / ODM 2:1 test harness (`Tools/power/edp-dsc120-test.py`, `891f0c5`).
  - *Note:* Software `debug.phxfb_vbl_div` divider remains optional only if a fixed base rate without DRR headroom still needs sub-base pacing.

### 2.2 `src/phxbringup/PhxBringup.cpp` — Stop Unnecessary CPU Spin & Idle Watchdog Wakeups
- [ ] **Make `hangTick()` on-demand (zero idle wakeups)** (`L397-L403`, `L1059-L1068`, `L506-L515`)
  - Currently still fires every 500 ms forever in `PhxBringup` build 37 even with empty queues or while `isSleeping == true`.
  - Fix: Arm `hangCall` only from `gpuSubmit()` and `deferClient()`; when `hangCheck()` sees both queues idle and no deferred clients, stop re-arming; cancel on `setPowerState(0)`.
- [x] **Eliminate 1 ms 100%-CPU busy-spin in `doWaitSeq()`** (`L2428-L2441`)
  - Implemented in `PhxBringup` build 37 (`891f0c5`): added `sysctl debug.phx_wait_spin_us` (range `0..1000`, default `50` µs) backed by `PhxBringup::waitSleepUs()` instead of unconditionally spinning 1,000 µs.
  - *Optional follow-up:* wire `battery-saver-agent.sh` to lower `debug.phx_wait_spin_us` (e.g. `0`–`20` µs) in Save mode.

### 2.3 `tools/phxctl/phxboot.sh` & `bringup5.sh`
- [ ] **Eliminate `watch_hangs()` 15 s eternal `ls | grep` polling loop** (`phxboot.sh#L101-L124`)
  - Replace with a `launchd` `WatchPaths: ["/Library/Logs/DiagnosticReports"]` trigger or a minimal `kqueue(EVFILT_VNODE)` watcher → **0 wakeups unless a WindowServer crash report actually appears**.
- [x] **Apply GC 11.0.1 clock/power gating in kernel (`PhxBringup` build 37)**
  - Superseded the `bringup5.sh` `0xec48` workaround with kernel-managed full GC 11.0.1 CGCG+CGLS+3D+MGCG+FGCG+CGPG (`PhxBringup::setCgPgEnabled()`, `debug.phx_cgpg=1`) in `PhxBringup` build 37 (`891f0c5`), automatically preferred by `battery-saver-agent.sh` (with `0xec48` userland fallback kept for older builds).

---

## Track 3 — Deeper Hardware Power Experiments (After Track 1 & 2 Are Rock-Solid)

- [x] **Real AMD Phoenix GFXOFF (`0x19` AllowGfxOff / `0x1A` DisallowGfxOff) with kernel refcount gate**
  - Implemented in `PhxBringup` build 37 (`891f0c5`): `gfxOffDisallow()` / `gfxOffAllow()` refcount gate, `isGcRegRange()` GC MMIO guard, idle debounce (`gfxOffIdleTick()` / `gfxOffIdleWork()`), `setPowerState(0/1)` sleep/wake hooks, and `debug.phx_gfxoff*` sysctls (`en`, `active`, `delay_ms`, `entries`, `exits`).
  - Wired into `battery-saver-agent.sh` (`gpu_gfxoff_apply` with AC 200 ms / Save 100 ms / Dark 50 ms idle debounce).
- [ ] **CPU Core Performance Boost (`CPB`) & SMU PPT/STAPM limits via `AMDRyzenCPUPowerManagement` 3.52.1**
  - Kext already exports `setCPBState(bool)`, `setCppcPerfLimits`, and `setPowerLimits` — evaluate adding optional battery-only boost/PPT capping to `amd-cpu-pm.c` if active browsing still spikes package power.
- [ ] **Touchpad `VoodooI2CHID` idle polling backoff (or Phoenix `AMDI0030` GPIO IRQ fix)**
  - Measure `VoodooI2C` interrupt/wakeup share in `powermetrics` once VBL is gated to 0 Hz; port UniXNU `PianoPollBackoff.h` (active 8 ms → idle 40–50 ms → dark paused) if `VoodooI2C` becomes the top CC6 breaker.
  - *Note (`891f0c5`)*: `battery-saver-agent.sh --status` already checks optional `debug.vi2c_amd_gate` / `debug.vi2c_amd_verified` telemetry, while shipped `VoodooI2CHID.kext` remains stock.
- [ ] **PCIe D3hot / ASPM L1.2 & `00:08.1/00:00.6` (Senary SN6140 HDA) audit**
  - *Partial progress (`891f0c5`)*: `EFI/OC/config.plist` now sets `pci-aspm-default=2` (L1) on `GPP6`/Intel AX210 WLAN (`8086:2725`) and `GPP8`/KIOXIA BG5 NVMe (`1e0f:000c`) root ports and endpoints.
  - Remaining: check whether disabled external `GPP7.DEV0` (RTS525A) or unbound HDA (`14f1:1f86`) sits in D0 without ASPM, and verify ASPM L1.2 / deeper Package C-state residency.
- [ ] **DCN 3.1.4 eDP dark-idle scanout blanking (high risk, last priority)**
  - *Partial progress (`891f0c5`)*: non-blanking DCN 3.1.4 power savings are live — VBIOSSMC `DCFCLK=400`/`DeepSleep=100`/`Z8|Z9|Z10`, unused HUBP1/DPP1/DSC power-gating (`debug.phxfb_dcn_pg=1`), and hardware DRR via `OTG_V_TOTAL`.
  - Remaining: `PhxAMDFB::displayPower(false)` still only cuts backlight `PANEL_BLON` while OTG0 keeps scanning; full eDP scanout blanking + link re-training remains high-risk / deferred.
