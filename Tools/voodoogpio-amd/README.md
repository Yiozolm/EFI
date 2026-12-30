# `VoodooGPIO` 1.2.0 — AMD Phoenix (`AMDI0030`) Hardware IRQ Fix

Clean, ABI-compatible replacement for stock `VoodooGPIO.kext` 1.1 targeting AMD FCH GPIO controllers (`AMD0030` / `AMDI0030` / `AMDI0031`), restoring native **0 Hz idle** hardware GPIO interrupts for I2C-HID touchpads (e.g., `ELAN2310` on pin 8, `io-apic-0` IRQ 7) on Redmi Book Pro 15 2023 (Ryzen 7 7840HS / Phoenix).

## 5 Bugs Fixed vs Stock `VoodooGPIOAMD` 1.1

1. **Removed destructive linear `0..182` init loop**: Stock `VoodooGPIOAMD::start()` cleared bits `[15:11]` across linear offsets `0x000..0x2D8`, corrupting `WAKE_INT_MASTER_REG` (`0xFC` = index `63`, skipped in `kerncz_pins`) and wiping BIOS/EC/SCI/wake GPIO configs. v1.2.0 touches **zero** hardware registers during `start()`.
2. **Fixed macOS `source == 0` spurious-IRQ bug**: Stock `do_amd_gpio_irq_handler()` received IOKit's 0-based `source` (`0`) and checked `if (irq == 0)`, killing the pin on the very first interrupt.
3. **Fixed Level-triggered IRQ 7 storm**: Stock ISR re-unmasked `BIT(12)` on Level pins immediately inside primary ISR (before WorkLoop could read I2C and de-assert `INT#`). v1.2.0 masks `BIT(12)` on Level pins under `irqLock`, dispatches `IOInterruptEventSource` outside `irqLock`, and unmasks only when WorkLoop finishes and calls `enableInterrupt()`.
4. **Fixed `0xFFFFE000` mask corruption**: Stock `disableInterrupt`/`mask` cleared bits `[12:0]` (destroying `LEVEL_TRIG`, `ACTIVE_LEVEL`, and debounce) and disabled shared IRQ 7. v1.2.0 masks **only `BIT(12)`** while preserving all config and `WAKE_CNTRL` bits.
5. **Fixed `enableInterrupt()` ordering & unbounded spin**: v1.2.0 configures trigger type before enabling, W1C-clears stale level status while masked, uses a bounded 64-read sync loop, and includes a hardware **IRQ storm circuit breaker** (auto-disables IRQ 7 if empty/stray storms occur).

## Boot Arguments & Telemetry

- `-vgpioamdoff`: disables `VoodooGPIOAMD::probe()` completely (combine with `-vi2c-force-polling` to revert instantly to gated polling without modifying EFI).
- Live read-only sysctl telemetry (zero timers):
  ```sh
  sysctl debug.vgpio_amd_irqs debug.vgpio_amd_dispatched debug.vgpio_amd_spurious \
         debug.vgpio_amd_empty debug.vgpio_amd_last_spurious_pin \
         debug.vgpio_amd_registered debug.vgpio_amd_storm_tripped \
         debug.vgpio_amd_pin8_reg debug.vgpio_amd_master_reg debug.vgpio_amd_status0
  ```

## Build & Offline Validation

```sh
export VGPIO_KERNEL_SDK=/path/to/MacKernelSDK
sh Tools/voodoogpio-amd/build.sh
python3 Tools/voodoogpio-amd/validate.py
```
