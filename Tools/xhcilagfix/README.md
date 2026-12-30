# Dual-Mode `XHCILagFix` 0.2.0 (Isochronous Fix)

Based on [hbyonly1/XHCILagFix](https://github.com/hbyonly1/XHCILagFix) (`v0.1.0`), extended with dual-mode USB Isochronous (USB Audio DAC / UVC Webcam) completion support for AMD Phoenix / Hawk Point / Strix Point xHCI controllers on macOS (Big Sur through Tahoe 26.x).

## Modes & Boot Arguments

| Boot-arg | `IsoMode` | Behavior | Idle Wakeups |
|---|---|---|---|
| *(default)* | `ring0` (`Ring 0 + Iso Scavenge`) | Routes all 4 USB transfer types (including Isochronous) to Interrupter 0 for real hardware MSI delivery, captures hardware ISR timestamps in `filterOccurred`, injects them into `IsochronousTransferRing::transferEvent`, and calls `scavengeRequests()` at the end of `primaryInterrupt`. | **0 Hz** |
| `-xhciisoring2` | `ring2` (`Ring 2 Iso Poll`) | Routes non-iso transfers to Interrupter 0; leaves Isochronous TRBs on native Interrupter 2. Hooks `registerPeriodicTransferRing` / `unregisterPeriodicTransferRing` and runs an `IOTimerEventSource` (`isochronousFilterInterrupt` + `isochronousInterrupt`) **only while at least one Isochronous ring is active**. | **0 Hz idle** / 1 kHz active |
| `xhciisopoll=<us>` | *(Ring 2 tuning)* | Sets Ring 2 poll interval in microseconds (default `1000`, clamped `250..4000`). | — |
| `-xhciisofixoff` | `off` (`Ring 0 (No Iso)`) | Routes non-iso transfers only; leaves Isochronous transfers completely untouched (diagnostic A/B mode). | **0 Hz** |
| `-xhcilagfixoff` / `-xhciallrouteoff` | *(disabled)* | Disables the entire `XHCILagFix.kext` plugin via Lilu. | — |

## Build & Offline Validation

Requires Xcode CLT, `acidanthera/MacKernelSDK`, and `acidanthera/Lilu`:

```sh
export XHCI_KERNEL_SDK=/path/to/MacKernelSDK
export XHCI_LILU_SOURCE=/path/to/Lilu
sh Tools/xhcilagfix/build.sh
python3 Tools/xhcilagfix/validate.py
```

Output kext: `Tools/xhcilagfix/build/XHCILagFix.kext` (build script never touches `EFI/` or the live ESP automatically).

## Live Inspection (after reboot)

```sh
ioreg -r -l -w0 -c XHCILagFix
```

Key properties: `Version`, `Mode`, `IsoMode`, `Active`, `Failure`, `IrqTsSource`, `PollPeriodUs`, `IsoEnqueued`, `IsoEvents`, `IsoScavenged`, `IsoIrqTsHits`, `IsoFallbackTsHits`, `IsoPollTicks`, `ActiveIsoRings`.
