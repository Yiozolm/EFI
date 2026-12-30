# Agent Fix Runbook (Round 2) — Kernel Concurrency, Dark DRR, Slot-1 Idle VBL & ASPM Audit

> **Audience:** AI coding/ops agent running directly on the target **Redmi Book Pro 15 2023 (Ryzen 7 7840HS + Radeon 780M `nullarc`, macOS Tahoe 26.7.3)** laptop.  
> **Code baselines reviewed:**
> - `EFI` (`nullarc-native-mode` @ `96902f4`)
> - `nullarc` (`redmibook-15bf` @ `c697c0b`)
>
> **Goal:** Fix 6 concrete bugs/hazards found in Round 2 code review (including a kernel ABBA deadlock on shutdown/unload, a dark-mode DRR regression pushing OTG0 back to 120 Hz, a signal-before-`pause()` race, and a `PciRoot(0x0)` vs `PciRoot(0x1)` mismatch) plus implement low-risk static-desktop Slot-1 VBL slow-pacing (**48 Hz → 2 Hz**, -96% idle VBL wakeups).

---

## 0. Hard Safety Rules (DO NOT VIOLATE)

1. **NEVER wipe, overwrite with blanks, print, or commit private SMBIOS values** (`SystemSerialNumber`, `MLB`, `SystemUUID`, `ROM`). Always patch live ESP `config.plist` **in-place** and back it up to `~/Documents/EFI-backup-power/` first.
2. **One subsystem per reboot/verification step** where kernel kexts are rebuilt (`PhxBringup.kext` first, then `PhxAccel.kext`, then `EFI` userland/ASPM) — keep the known-good fallback USB EFI and kill switches ready:
   - `sudo touch /private/var/db/redmibook-power/off`
   - `sudo touch /Users/Shared/gpu/phxboot-off`
   - Boot-arg escapes: `-amdoff`, `-phxbringupoff`, `-phxfboff`
3. **NEVER modify Sealed System Volume (SSV) or OCLP-CustoMac Modern Wi-Fi root patches.**
4. **Verify every fix with live telemetry before committing.**

---

## Phase 1 — Live Pre-Flight Checks (Before Editing Anything)

Run these read-only checks on the laptop and record the output:

### 1.1 Resolve `PciRoot(0x0)` vs `PciRoot(0x1)` Conflict in `config.plist`
In `EFI/OC/config.plist`, HDA is under `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x6)` while the 4 new AX210/NVMe ASPM entries are under `PciRoot(0x1)/Pci(0x2,0x2)` and `PciRoot(0x1)/Pci(0x2,0x4)`. Because `GP17`, `GPP6`, and `GPP8` all sit under `\_SB.PCI0`, they share a **single** `_UID`, meaning one side is currently ignored by OpenCore!

```bash
# Check PCI0 _UID and whether pci-aspm-default actually landed on GPP6/WLAN and GPP8/NVMe:
ioreg -r -c AppleACPIPCI -d 2 | grep -E 'PCI0|"_UID"|"acpi-path"'
ioreg -l | grep -B4 -A2 '"pci-aspm-default"'
# Also check actual PCIe LnkCtl ASPM bits if lspci is installed, or check IOPCIDevice properties:
ioreg -r -c IOPCIDevice -d 1 | grep -E '"(name|IOName|pci-aspm-default|vendor-id|device-id|acpi-path)"' | grep -B2 -A4 -E '2725|000c|pci-aspm-default'
```

- **Record:** `PCI0._UID = 0` (`PciRoot(0x0)`) or `PCI0._UID = 1` (`PciRoot(0x1)`), and whether `pci-aspm-default` is currently attached to AX210 (`8086:2725`) and KIOXIA BG5 (`1e0f:000c`).

### 1.2 Capture Round-2 Baseline Telemetry (On Battery, Static Desktop 60 s)
```bash
sudo /usr/local/libexec/redmibook-battery-saver --status 10
# Measure static-desktop VBL tick rate over 5 seconds:
v0=$(sysctl -n debug.phxfb_vbl_n); sleep 5; v1=$(sysctl -n debug.phxfb_vbl_n)
echo "static VBL ticks/s = $(( (v1 - v0) / 5 ))  en_mask=$(sysctl -n debug.phxfb_vbl_en_mask)  drr_cur=$(sysctl -n debug.phxfb_drr_cur_hz)"
sysctl debug.phx_hang_ticks debug.phx_gfxoff_active debug.phx_wait_spin_us
```

---

## Phase 2 — `nullarc` (`PhxBringup.cpp` → Build 39) Fixes

Target file: `nullarc/src/phxbringup/PhxBringup.cpp`

### Fix 2A (CRITICAL) — Eliminate ABBA Deadlock Between `PhxBringup::stop()` and `gfxOffIdleWork()`
- **Root cause:** `PhxBringup::stop()` acquires `IORWLockWrite(lifecycleLock)` (`~L498`) and then calls `thread_call_cancel_wait(gfxOffCall)` (`~L516`) while holding the write lock. Meanwhile, `gfxOffIdleWork()` (`~L703`) immediately calls `beginAccess()` → `IORWLockRead(lifecycleLock)`. If `gfxOffIdleTick` is running during shutdown/unload, both threads deadlock forever.
- **Fix (matches `hangTick()` pattern):**
  - Remove `beginAccess()` / `endAccess()` from `PhxBringup::gfxOffIdleWork()`.
  - Because `stop()` sets `__atomic_store_n(&stopped, true, __ATOMIC_RELEASE)` and waits for `thread_call_cancel_wait(gfxOffCall)` to complete **before** freeing `mmio`, `gpuLock`, `gfxOffLock`, or `smuLock`, `gfxOffIdleWork()` simply checks:
    ```cpp
    void PhxBringup::gfxOffIdleWork() {
        if (isStopped() || !gpuLock || !gfxOffLock || !gGfxOffEnable || isSleeping || !gpuReady())
            return;
        // Lock hierarchy: gpuLock -> gfxOffLock -> smuLock (strict leaf)
        IOLockLock(gpuLock);
        if (isStopped()) {
            IOLockUnlock(gpuLock);
            return;
        }
        ...
    ```
  - Also double-check `isStopped()` before re-arming `gfxOffCall` when `!queuesIdle`.

### Fix 2B (MEDIUM) — Fix `waitSleepUs()` `THREAD_INTERRUPTIBLE` Tight-Spin Hazard in `doWaitSeq()`
- **Root cause:** `PhxBringup::waitSleepUs()` (`~L842-L852`) calls `IOLockSleepDeadline(waitLock, waitLock, deadline, THREAD_INTERRUPTIBLE)` and ignores the return value. If the waiting user thread has a pending signal, `IOLockSleepDeadline` returns `THREAD_INTERRUPTED` immediately without sleeping, turning `doWaitSeq()`'s `while (retired < target)` loop (`~L2882-L2898`) into a 100% CPU tight spin until the 2 s timeout expires.
- **Fix:** Change `waitSleepUs()` to return `bool` (or use `THREAD_UNINT` for short microsecond waits ≤ 500 µs):
  - Recommended clean option: use `THREAD_UNINT` inside `waitSleepUs(uint32_t us)` (bounded ≤ 1000 µs, matching `IOSleep(1)` behavior where a 150–500 µs wait completes cleanly without spinning on pending signals), **OR** return `wait_result_t` and break out of `doWaitSeq()` on `THREAD_INTERRUPTED` (note: check whether RADV/Metal callers expect `doWaitSeq` to tolerate signals before breaking early — `THREAD_UNINT` for ≤ 500 µs is 100% safe and cannot break RADV wait contracts!).

### Fix 2C (MEDIUM) — Harden `gfxOffDisallow()` Against SMU Timeout/Busy
- **Root cause:** In `PhxBringup::gfxOffDisallow()` (`~L664-L672`), if `smuMessage(PHX_PPSMC_DisallowGfxOff, ...)` fails, the `else` branch still sets `gfxOffAllowed = false; gGfxOffActive = 0;` and proceeds to touch GC MMIO while GFX may still be powered down.
- **Fix:** Retry `smuMessage(PHX_PPSMC_DisallowGfxOff, ...)` once after `IODelay(200)` on failure; if the retry succeeds, clear `gfxOffAllowed = false; gGfxOffActive = 0;` and increment `gGfxOffExits`. Only log an error if both attempts fail (and keep `gfxOffAllowed` honest or avoid silently pretending the GPU woke cleanly).

### Build & Deploy `PhxBringup.kext` (Build 39)
1. Bump `#define PHX_KEXT_BUILD 39u` in `PhxBringup.cpp`.
2. Build `PhxBringup.kext` with `sh src/phxbringup/build.sh <MacKernelSDK>`.
3. Copy `PhxBringup.kext` to both `EFI/EFI/OC/Kexts/PhxBringup.kext` and the live ESP (`<ESP>/EFI/OC/Kexts/PhxBringup.kext`).
4. Verify after reboot:
   ```bash
   ioreg -r -c PhxBringup -d 1 | grep phx-build   # expect 39
   sysctl debug.phx_gfxoff debug.phx_gfxoff_active debug.phx_cgpg debug.phx_hang_ticks debug.phx_wait_spin_us
   ```

---

## Phase 3 — `nullarc` (`phxfb.cpp` / `PhxAccel.kext`) Fixes & Static-Desktop 2 Hz VBL

Target file: `nullarc/src/phxaccel/accel/phxfb.cpp`

### Fix 3A (HIGH) — Keep Hardware Panel Scanout at 48 Hz (Not 120 Hz!) During Display Sleep (`dark`)
- **Root cause:** Currently `battery-saver-agent.sh`'s `drr_apply dark` executes `sysctl -w debug.phxfb_drr=0`, which calls `PhxAMDFB::setDrrEnabled(false)` → `drrApplyTargetLocked(fBaseMaxMilliHz, false)`. That clears `OTG_V_TOTAL_MIN/MAX` and snaps the DCN 3.1.4 panel scanout **back up from 48 Hz to 120 Hz** (3.07 GB/s LPDDR5 bandwidth instead of 1.23 GB/s) while the display is asleep!
- **Fix in `PhxAMDFB::displayPower(bool on)` (`~L780-L798`):**
  - On `displayPower(false)` (entering dark): if `gDrrEnable && fDrrLock`, lock `fDrrLock` and call `drrApplyTargetLocked(drrIdleTargetMilliHz(), true)` so hardware `OTG_V_TOTAL` stays locked at `drr_min_hz` (48 Hz) during dark sleep!
  - On `displayPower(true)` (waking): if `gDrrEnable && fDrrLock`, lock `fDrrLock` and call `drrApplyTargetLocked(drrActiveTargetMilliHz(), false)` so the panel snaps back to 120 Hz on frame 1 of wake.
  - Pair with **Fix 4A** (removing `sysctl -w debug.phxfb_drr=0` from `battery-saver-agent.sh`'s `drr_apply dark`).

### Fix 3B (HIGH ROI) — Static-Desktop Slot-1 (`IOAccelDisplayPipe`) 48 Hz → 2 Hz Idle Slow-Pacing
- **Root cause:** Live Round-1 testing confirmed that at a static awake desktop, `debug.phxfb_vbl_en_mask` drops `3 → 2` (Slot 0 `IOFramebuffer` disables VBL on demand, while Slot 1 `IOAccelDisplayPipe` stays permanently enabled), keeping `vblFire()` waking the CPU **48 times/second** forever.
- **Fix in `phxfb.cpp`:**
  - Add a runtime-tunable kill switch sysctl:
    ```cpp
    static int gVblSlot1IdleHz = 2; // 0 = off (keep 48 Hz), 1..10 = slow-pace Slot 1 when Slot 0 is disabled & idle
    SYSCTL_INT(_debug, OID_AUTO, phxfb_vbl_slot1_idle_hz, CTLFLAG_RW | CTLFLAG_LOCKED, &gVblSlot1IdleHz, 0,
               "idle VBL heartbeat Hz when Slot 0 is disabled and DRR is idle (0 = off, default 2)");
    ```
    Register `&sysctl__debug_phxfb_vbl_slot1_idle_hz` in `kFbOids[]`.
  - In `vblFire()` (`~L412-L423`), right where `nowDark` chooses `500000000ull` (2 Hz):
    - Compute:
      ```cpp
      const int s1Hz = __atomic_load_n(&gVblSlot1IdleHz, __ATOMIC_ACQUIRE);
      const bool slot1IdleSlow = !nowDark && onDemand && s1Hz >= 1 && s1Hz <= 10
          && (enMask != 0) && ((enMask & 1) == 0)
          && __atomic_load_n(&gPhxVsyncPending, __ATOMIC_ACQUIRE) == 0
          && (!gDrrEnable || __atomic_load_n(&gDrrInIdle, __ATOMIC_ACQUIRE) != 0)
          && !active;
      ```
    - If `nowDark`: `periodNs = 500000000ull`, `slow = true`.
    - Else if `slot1IdleSlow`: `periodNs = 1000000000ull / (uint64_t)s1Hz`, `slow = true`.
    - Else: `periodNs = __atomic_load_n(&me->fFrameNs, __ATOMIC_ACQUIRE)`, `slow = false`.
    - Set `__atomic_store_n(&me->fVblSlowWait, slow ? 1 : 0, __ATOMIC_SEQ_CST);`
    - **Race guard (Dekker):** If `slot1IdleSlow`, after storing `fVblSlowWait = 1` with `SEQ_CST`, re-check `(me->computeVblEnMask() & 1) != 0 || __atomic_load_n(&gPhxVsyncPending, __ATOMIC_ACQUIRE) != 0`; if either became true concurrently, clear `fVblSlowWait = 0` and fall back to normal `fFrameNs`!
    - When ANY new frame is submitted (`phxVblNotifyPresent()`) or WindowServer re-enables Slot 0 (`setInterruptState(slot0, 1)`), `kickVblTimer(false)` sees `wasSlow == 1` and wakes `fVblTimer` in **1 ms**!
  - **Safety gate:** Easy instant rollback at runtime without reboot: `sudo sysctl -w debug.phxfb_vbl_slot1_idle_hz=0`.

### Fix 3C (MINOR) — Replace 25 ms Busy-Spin in `recalibrateBase()` & Atomic Access on `fFrameNs`
- In `PhxAMDFB::recalibrateBase()` (`~L646`): replace `IODelay(25000);` with `IOSleep(25);` (the very next line calls `measureRefresh()` which already uses `IOSleep(2000)`).
- Use `__atomic_store_n` / `__atomic_load_n` on `fFrameNs` and `gPhxFrameAbs` in `drrApplyTargetLocked()`, `kickVblTimer()`, and `vblFire()` to avoid compiler tearing/hoisting.

### Build, Deploy & Test `PhxAccel.kext`
1. Build and install `PhxAccel.kext` via your existing `nullarc` build/deploy flow (`src/phxaccel/build.sh` + `inst_accel.sh` / Auxiliary KC rebuild).
2. Reboot and verify:
   - Static desktop (don't move mouse for 5 s):
     ```bash
     v0=$(sysctl -n debug.phxfb_vbl_n); sleep 5; v1=$(sysctl -n debug.phxfb_vbl_n)
     echo "static VBL ticks/s = $(( (v1 - v0) / 5 )) (target: ~2/s)"
     ```
   - Move mouse / scroll / drag windows → confirm instant 120 Hz responsiveness, zero stutter, `debug.phxfb_vbl_kicks` increments cleanly.
   - Display sleep/wake test (`pmset displaysleepnow`, wait 10 s, wake) × 3:
     - Check during sleep (log `debug.phxfb_drr_cur_hz` in a background subshell for 10 s): confirm `cur_hz = 48` (NOT 120!) while dark, and zero WindowServer hang on wake!

---

## Phase 4 — `EFI` (`Tools/power/` & `config.plist`) Fixes

### Fix 4A (HIGH) — Stop Disabling DRR in Dark Mode (`Tools/power/battery-saver-agent.sh`)
- In `drr_apply()` (`~L596-L600`):
  - **Before:**
    ```sh
    if [ "$prof" = dark ]; then
      [ "$cur" = 1 ] && sysctl -w debug.phxfb_drr=0 >/dev/null 2>&1 || true
      printf 'dark\n' > "$STATE_DIR/drr.profile"
      return 0
    fi
    ```
  - **After:** Do **NOT** turn `debug.phxfb_drr=0` in `dark` mode! Keep `debug.phxfb_drr=1` (with `debug.phxfb_drr_min_hz=$min_hz`) so Fix 3A holds hardware OTG0 scanout at 48 Hz while dark, and simply record `dark` in `drr.profile` (or ensure DRR is enabled if it wasn't yet).

### Fix 4B (MEDIUM) — Fix `amd-cpu-pm.c` `CMD_CAP` Signal-Before-`pause()` Race (`Tools/power/amd-cpu-pm.c`)
- In `CMD_CAP` (`~L195-L216`):
  - Block `SIGTERM`, `SIGINT`, `SIGHUP` with `sigprocmask(SIG_BLOCK, &mask, &oldmask)` **before** installing handlers (or before entering the loop), then wait atomically with:
    ```c
    sigset_t mask, oldmask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGTERM);
    sigaddset(&mask, SIGINT);
    sigaddset(&mask, SIGHUP);
    sigprocmask(SIG_BLOCK, &mask, &oldmask);
    /* install sa for SIGTERM/SIGINT/SIGHUP, call selector 69 */
    while (!g_stop)
        sigsuspend(&oldmask);
    sigprocmask(SIG_SETMASK, &oldmask, NULL);
    ```
  - Compile with `clang -O2 -Wall -Wextra -Werror` and test rapid start + immediate `SIGTERM` (confirm exit 0 every time, never hangs).

### Fix 4C (MEDIUM) — Guard `cpu_cppc_cap_restore()` Against Killing Reused PIDs (`Tools/power/battery-saver-agent.sh`)
- In `cpu_cppc_cap_restore()` (`~L749-L756`):
  - Change:
    ```sh
    if [ -n "$cpid" ] && kill -0 "$cpid" 2>/dev/null; then
    ```
  - To verify the process name matches `redmibook-amd-cpu-pm` (just like `defer_restore` and `audiomxd_resume` do):
    ```sh
    if [ -n "$cpid" ] && pgrep -x redmibook-amd-cpu-pm 2>/dev/null | grep -qx "$cpid"; then
    ```

### Fix 4D (MEDIUM) — Fix `PciRoot(0x0)` vs `PciRoot(0x1)` in `EFI/OC/config.plist` & Live ESP
- Based on **Phase 1.1** live `ioreg` `_UID` output:
  - If `PCI0._UID == 0`: change the 4 ASPM `DeviceProperties -> Add` keys in both repo `EFI/OC/config.plist` (blank SMBIOS) and live ESP `config.plist` (in-place, preserving SMBIOS!) from `PciRoot(0x1)/...` to `PciRoot(0x0)/...`.
  - If `PCI0._UID == 1`: keep the 4 ASPM keys as `PciRoot(0x1)/...` and update the HDA key `PciRoot(0x0)/Pci(0x8,0x1)/Pci(0x0,0x6)` to `PciRoot(0x1)/Pci(0x8,0x1)/Pci(0x0,0x6)` (and note it in `README.md`).
- Reboot and confirm `ioreg -l | grep -B4 -A2 '"pci-aspm-default"'` shows `pci-aspm-default = <02000000>` on **all 4** devices (`GPP6`, `WLAN 8086:2725`, `GPP8`, `NVMe 1e0f:000c`).

### Fix 4E (MINOR) — Polish & Sync `battery-saver-agent.sh` + `tune-macos-power.sh`
- Align `battery-saver-agent.sh` header comments (`ac_gfxoff_delay_ms=80`, `bat_gfxoff_delay_ms=50`) with actual code & `tune-macos-power.sh` defaults.
- Optional: add `bat_wait_spin_us` (`10`) / `ac_wait_spin_us` (`50`) toggle for `debug.phx_wait_spin_us` in `battery-saver-agent.sh` (restored on normal/restore).
- Re-run `sudo bash Tools/power/tune-macos-power.sh --apply` so `/usr/local/libexec/redmibook-amd-cpu-pm` and `/usr/local/libexec/redmibook-battery-saver` are updated and reloaded.

---

## Phase 5 — Final Verification & Commit Checklist

Run all verification gates on battery after applying Phases 2–4:

1. **Power & wakeup audit:**
   ```bash
   sudo bash Tools/power/power-audit.sh
   ```
2. **Dark-mode DRR check (confirm 48 Hz while screen is off):**
   ```bash
   (sleep 4; echo "dark_drr=$(sysctl -n debug.phxfb_drr_cur_hz) dark_vbl_n0=$(sysctl -n debug.phxfb_vbl_n)"; sleep 5; echo "dark_vbl_n1=$(sysctl -n debug.phxfb_vbl_n)") > /tmp/dark-drr-check.log &
   pmset displaysleepnow
   # Wait 12 s, wake screen, inspect /tmp/dark-drr-check.log (expect dark_drr=48 and ~2 VBL ticks/s)
   ```
3. **Static-desktop VBL check:**
   ```bash
   v0=$(sysctl -n debug.phxfb_vbl_n); sleep 5; v1=$(sysctl -n debug.phxfb_vbl_n)
   echo "static VBL/s = $(( (v1 - v0) / 5 )) (expect ~2/s)"
   ```
4. **CPPC cap clean release check:**
   - Unplug → wait for `state=save` → confirm `redmibook-amd-cpu-pm status` shows `cppc_lim=16..75`.
   - Plug AC back in → confirm `redmibook-amd-cpu-pm` background cap process exited cleanly (`pgrep -x redmibook-amd-cpu-pm` returns empty) and `cppc_lim` returned to full HW range.
5. **Clean reboot/shutdown test:**
   - Reboot once with `debug.phx_gfxoff=1` active to confirm Fix 2A causes zero shutdown hang in `PhxBringup::stop()`.
6. **Commit & report:**
   - Commit `nullarc` changes on `redmibook-15bf` and `EFI` changes on `nullarc-native-mode` (verify `EFI/OC/config.plist` SMBIOS stays blank!).
   - Update `Tools/power/POWER-OPTIMIZATION-TODO.md` with Round-2 Before/After Watts, static VBL ticks/s, and ASPM verification results.
