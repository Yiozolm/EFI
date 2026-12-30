#pragma once

namespace XhciLagFix {
// Core non-isochronous Ring 0 routing symbols (all modes)
static constexpr const char *SymTransferEnqueue =
    "__ZN24AppleUSBXHCITransferRing14enqueueRequestEP19AppleUSBXHCIRequest";
static constexpr const char *SymSetAddress =
    "__ZN23AppleUSBXHCICommandRing10setAddressEjPN15StandardUSBXHCI26StandardUSBXHCISlotContextEPNS0_30StandardUSBXHCIEndpointContextEb";

// Mode A (Ring 0 zero-polling iso scavenge)
static constexpr const char *SymIsoEnqueue =
    "__ZN35AppleUSBXHCIIsochronousTransferRing14enqueueRequestEP19AppleUSBXHCIRequest";
static constexpr const char *SymFilterOccurred =
    "__ZN12AppleUSBXHCI14filterOccurredEP28IOFilterInterruptEventSource";
static constexpr const char *SymPrimaryInterrupt =
    "__ZN12AppleUSBXHCI16primaryInterruptEP22IOInterruptEventSourcei";
static constexpr const char *SymIsoTransferEvent =
    "__ZN35AppleUSBXHCIIsochronousTransferRing13transferEventEPN15StandardUSBXHCI18StandardUSBXHCITRBEy";
static constexpr const char *SymIsoScavenge =
    "__ZN35AppleUSBXHCIIsochronousTransferRing16scavengeRequestsEv";

// Mode B (Ring 2 demand-gated iso poll fallback, -xhciisoring2)
static constexpr const char *SymRegisterPeriodic =
    "__ZN12AppleUSBXHCI28registerPeriodicTransferRingEP24AppleUSBXHCITransferRing";
static constexpr const char *SymUnregisterPeriodic =
    "__ZN12AppleUSBXHCI30unregisterPeriodicTransferRingEP24AppleUSBXHCITransferRing";
static constexpr const char *SymStopThreadCallGated =
    "__ZN12AppleUSBXHCI19stopThreadCallGatedEv";
static constexpr const char *SymIsoFilterInterrupt =
    "__ZN12AppleUSBXHCI26isochronousFilterInterruptEP28IOFilterInterruptEventSource";
static constexpr const char *SymIsoInterrupt =
    "__ZN12AppleUSBXHCI20isochronousInterruptEP22IOInterruptEventSourcei";

// Shared controller cleanup
static constexpr const char *SymXhciFree =
    "__ZN12AppleUSBXHCI4freeEv";

// Kernel symbols solved via Lilu (avoids Private KPI linkage)
static constexpr const char *SymMlAtInterruptContext = "_ml_at_interrupt_context";
static constexpr const char *SymMlCpuIntEventTime = "_ml_cpu_int_event_time";
}
