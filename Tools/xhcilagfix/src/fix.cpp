#include "fix.hpp"
#include "iso_ring0.hpp"
#include "route0.hpp"
#include "symbols.hpp"

#if defined(KERNEL)
#include <IOKit/IOFilterInterruptEventSource.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/c++/OSObject.h>
#include <mach/mach_time.h>
#endif

namespace XhciLagFix {

const char *modeLabel(IsoMode mode) {
    switch (mode) {
        case IsoMode::Ring0: return "Ring 0 + Iso Scavenge";
        case IsoMode::Ring2: return "Ring 2 Iso Poll";
        case IsoMode::Off:   return "Ring 0 (No Iso)";
    }
    return "Unknown";
}

const char *isoModeName(IsoMode mode) {
    switch (mode) {
        case IsoMode::Ring0: return "ring0";
        case IsoMode::Ring2: return "ring2";
        case IsoMode::Off:   return "off";
    }
    return "unknown";
}

namespace {

// Original trampolines (max 6 routed hooks in any mode)
mach_vm_address_t origTransferEnqueue {0};
mach_vm_address_t origSetAddress {0};
mach_vm_address_t origIsoEnqueue {0};
mach_vm_address_t origFilterOccurred {0};
mach_vm_address_t origPrimaryInterrupt {0};
mach_vm_address_t origIsoTransferEvent {0};
mach_vm_address_t origRegisterPeriodic {0};
mach_vm_address_t origUnregisterPeriodic {0};
mach_vm_address_t origStopThreadCallGated {0};
mach_vm_address_t origXhciFree {0};

// Direct resolved functions (not hooked)
using ScavengeFn = int32_t (*)(void *);
using IsoFilterFn = bool (*)(void *, void *);
using IsoInterruptFn = void (*)(void *, void *, int);
using MlAtIrqFn = int (*)(void);
using MlCpuIntTimeFn = uint64_t (*)(void);

ScavengeFn fnIsoScavenge {nullptr};
IsoFilterFn fnIsoFilterInterrupt {nullptr};
IsoInterruptFn fnIsoInterrupt {nullptr};
MlAtIrqFn fnMlAtInterruptContext {nullptr};
MlCpuIntTimeFn fnMlCpuIntEventTime {nullptr};

Options activeOptions{};
Status state{};
uint64_t maxIrqAgeTicks {2000000ULL};

// Relaxed atomic telemetry counters (zero locks, updated on active iso paths only)
uint64_t statIsoEnqueued {0};
uint64_t statIsoEvents {0};
uint64_t statIsoScavenged {0};
uint64_t statIsoIrqTsHits {0};
uint64_t statIsoFallbackTsHits {0};
uint64_t statIsoPollTicks {0};
uint32_t statActiveIsoRings {0};

// Mode A state
IsoRing0::IrqTimeTable irqTimes;
IsoRing0::PrimaryFrameTable primaryFrames;

inline uint64_t nowTicks() {
#if defined(KERNEL)
    return mach_absolute_time();
#else
    return 0;
#endif
}

inline uintptr_t currentThreadKey() {
#if defined(KERNEL)
    return reinterpret_cast<uintptr_t>(current_thread());
#else
    return 1;
#endif
}

inline void retainObj(void *obj) {
#if defined(KERNEL)
    if (obj) static_cast<OSObject *>(obj)->retain();
#else
    (void)obj;
#endif
}

inline void releaseObj(void *obj) {
#if defined(KERNEL)
    if (obj) static_cast<OSObject *>(obj)->release();
#else
    (void)obj;
#endif
}

inline bool inInterruptContext() {
    return fnMlAtInterruptContext ? (fnMlAtInterruptContext() != 0) : false;
}

inline uint64_t sampleIrqTimestamp() {
    if (fnMlCpuIntEventTime) {
        const uint64_t ts = fnMlCpuIntEventTime();
        if (ts) return ts;
    }
    return nowTicks();
}

inline void maybePublishCounters(uint64_t count) {
    if (count == 1 || (count & 0x7ffULL) == 0) {
        publishCounters();
    }
}

// ---------- Core Ring 0 routing hooks ----------

void route(void *request) {
    if (__atomic_load_n(&state.active, __ATOMIC_ACQUIRE)) {
        AllRoute0::rewritePreparedQueue(request);
    }
}

int32_t wrappedEnqueue(void *ring, void *request) {
    route(request);
    return reinterpret_cast<int32_t (*)(void *, void *)>(origTransferEnqueue)(ring, request);
}

int32_t wrappedIsoEnqueue(void *ring, void *request) {
    if (__atomic_load_n(&state.active, __ATOMIC_ACQUIRE)) {
        if (AllRoute0::rewritePreparedQueue(request)) {
            __atomic_add_fetch(&statIsoEnqueued, 1, __ATOMIC_RELAXED);
        }
    }
    return reinterpret_cast<int32_t (*)(void *, void *)>(origIsoEnqueue)(ring, request);
}

int32_t wrappedSetAddress(void *ring, uint32_t slot, void *context, void *endpoint, bool block) {
    alignas(16) uint32_t copy[8];
    const bool rewrite = __atomic_load_n(&state.active, __ATOMIC_ACQUIRE) && slot && slot <= 255 && endpoint &&
        AllRoute0::pointerShape(reinterpret_cast<uintptr_t>(ring), 8) &&
        AllRoute0::pointerShape(reinterpret_cast<uintptr_t>(context), 4);
    if (rewrite) {
        for (unsigned i = 0; i < 8; i++) copy[i] = loadField<uint32_t>(context, i * 4);
        copy[2] &= ~AllRoute0::TargetMask;
    }
    const int32_t result = reinterpret_cast<int32_t (*)(void *, uint32_t, void *, void *, bool)>(origSetAddress)
        (ring, slot, rewrite ? copy : context, endpoint, block);
    if (rewrite && loadField<uint32_t>(context, 12) != copy[3]) {
        *reinterpret_cast<volatile uint32_t *>(reinterpret_cast<uintptr_t>(context) + 12) = copy[3];
    }
    return result;
}

// ---------- Mode A: Ring 0 zero-polling iso scavenge ----------

bool wrappedFilterOccurred(void *xhci, void *source) {
    if (__atomic_load_n(&state.active, __ATOMIC_ACQUIRE) && xhci && inInterruptContext()) {
        irqTimes.record(xhci, sampleIrqTimestamp());
    }
    return reinterpret_cast<bool (*)(void *, void *)>(origFilterOccurred)(xhci, source);
}

int32_t wrappedIsoTransferEvent(void *ring, void *trb, uint64_t timestamp) {
    auto orig = reinterpret_cast<int32_t (*)(void *, void *, uint64_t)>(origIsoTransferEvent);
    if (!__atomic_load_n(&state.active, __ATOMIC_ACQUIRE) || inInterruptContext()) {
        return orig(ring, trb, timestamp);
    }

    IsoRing0::PrimaryFrame *frame = primaryFrames.find(currentThreadKey());
    if (!frame) {
        return orig(ring, trb, timestamp);
    }

    __atomic_add_fetch(&statIsoEvents, 1, __ATOMIC_RELAXED);
    if (timestamp == 0) {
        const uint64_t now = nowTicks();
        const uint64_t irqTs = irqTimes.loadFresh(frame->xhci, now, maxIrqAgeTicks);
        if (irqTs != 0) {
            timestamp = irqTs;
            __atomic_add_fetch(&statIsoIrqTsHits, 1, __ATOMIC_RELAXED);
        } else {
            timestamp = now;
            __atomic_add_fetch(&statIsoFallbackTsHits, 1, __ATOMIC_RELAXED);
        }
    }

    const int32_t ret = orig(ring, trb, timestamp);
    if (ret == 0 && ring) {
        bool alreadyPresent = false;
        if (frame->markDirty(ring, alreadyPresent)) {
            retainObj(ring);
        } else if (!alreadyPresent && fnIsoScavenge) {
            // Dirty list saturated (>32 distinct iso rings in one primaryInterrupt):
            // transferEvent already released its spinlock, so scavenge inline.
            fnIsoScavenge(ring);
            __atomic_add_fetch(&statIsoScavenged, 1, __ATOMIC_RELAXED);
        }
    }
    return ret;
}

void wrappedPrimaryInterrupt(void *xhci, void *source, int count) {
    auto orig = reinterpret_cast<void (*)(void *, void *, int)>(origPrimaryInterrupt);
    if (!__atomic_load_n(&state.active, __ATOMIC_ACQUIRE) || !xhci) {
        orig(xhci, source, count);
        return;
    }

    IsoRing0::PrimaryFrame frame;
    frame.thread = currentThreadKey();
    frame.xhci = xhci;
    const int slot = primaryFrames.push(&frame);

    orig(xhci, source, count);

    // Unregister frame BEFORE invoking scavengeRequests() so any callback re-entry is isolated.
    primaryFrames.pop(slot, &frame);

    if (frame.dirtyCount > 0 && fnIsoScavenge) {
        uint64_t total = 0;
        for (uint32_t i = 0; i < frame.dirtyCount; i++) {
            void *ring = frame.dirty[i];
            fnIsoScavenge(ring);
            releaseObj(ring);
            total = __atomic_add_fetch(&statIsoScavenged, 1, __ATOMIC_RELAXED);
        }
        maybePublishCounters(total);
    }
}

void wrappedXhciFreeModeA(void *xhci) {
    if (xhci) irqTimes.erase(xhci);
    reinterpret_cast<void (*)(void *)>(origXhciFree)(xhci);
}

// ---------- Mode B: Ring 2 demand-gated iso poll (-xhciisoring2) ----------

#if defined(KERNEL)
class WLPeek : public IOWorkLoop {
public:
    static IOEventSource *chain(IOWorkLoop *wl) { return static_cast<WLPeek *>(wl)->eventChain; }
};

class ESPeek : public IOEventSource {
public:
    static IOEventSource *next(IOEventSource *es) { return static_cast<ESPeek *>(es)->getNext(); }
};

struct PollSlot {
    IOService *xhci {nullptr};
    IOWorkLoop *workLoop {nullptr};
    IOTimerEventSource *timer {nullptr};
    uint32_t activeIsoCount {0};
    bool stopping {false};
};

IOLock *pollTableLock {nullptr};
PollSlot pollSlots[IsoRing0::MaxControllers]{};

PollSlot *findPollSlot(IOService *xhci, bool create) {
    if (!xhci || !pollTableLock) return nullptr;
    PollSlot *result = nullptr;
    IOLockLock(pollTableLock);
    for (size_t i = 0; i < IsoRing0::MaxControllers; i++) {
        if (pollSlots[i].xhci == xhci) {
            result = &pollSlots[i];
            break;
        }
    }
    if (!result && create) {
        for (size_t i = 0; i < IsoRing0::MaxControllers; i++) {
            if (pollSlots[i].xhci == nullptr) {
                pollSlots[i].xhci = xhci;
                pollSlots[i].workLoop = nullptr;
                pollSlots[i].timer = nullptr;
                pollSlots[i].activeIsoCount = 0;
                pollSlots[i].stopping = false;
                result = &pollSlots[i];
                break;
            }
        }
    }
    IOLockUnlock(pollTableLock);
    return result;
}

IOFilterInterruptEventSource *findControllerFilterSource(IOService *xhci, IOWorkLoop *wl) {
    if (!xhci || !wl) return nullptr;
    IOService *prov = xhci->getProvider();
    if (!prov) return nullptr;
    for (IOEventSource *es = WLPeek::chain(wl); es; es = ESPeek::next(es)) {
        auto *f = OSDynamicCast(IOFilterInterruptEventSource, es);
        if (f && f->getProvider() == prov) return f;
    }
    return nullptr;
}

void teardownPollSlotTimer(PollSlot *slot) {
    if (!slot) return;
    slot->stopping = true;
    const uint32_t prev = __atomic_exchange_n(&slot->activeIsoCount, 0, __ATOMIC_ACQ_REL);
    if (prev > 0) {
        uint32_t cur = __atomic_load_n(&statActiveIsoRings, __ATOMIC_RELAXED);
        while (cur > 0) {
            const uint32_t next = (cur >= prev) ? (cur - prev) : 0;
            if (__atomic_compare_exchange_n(&statActiveIsoRings, &cur, next, false,
                                            __ATOMIC_RELAXED, __ATOMIC_RELAXED)) break;
        }
    }
    IOTimerEventSource *timer = slot->timer;
    IOWorkLoop *wl = slot->workLoop;
    slot->timer = nullptr;
    slot->workLoop = nullptr;
    if (timer) {
        timer->cancelTimeout();
        timer->disable();
        if (wl) wl->removeEventSource(timer);
        timer->release();
    }
}

void pollTimerAction(OSObject *owner, IOTimerEventSource *sender) {
    auto *xhci = OSDynamicCast(IOService, owner);
    if (!xhci || !sender || !__atomic_load_n(&state.active, __ATOMIC_ACQUIRE)) return;
    if (xhci->isInactive()) return;

    PollSlot *slot = findPollSlot(xhci, false);
    if (!slot || slot->stopping || __atomic_load_n(&slot->activeIsoCount, __ATOMIC_ACQUIRE) == 0) return;

    IOWorkLoop *wl = slot->workLoop ? slot->workLoop : xhci->getWorkLoop();
    IOFilterInterruptEventSource *src = findControllerFilterSource(xhci, wl);
    if (src && fnIsoFilterInterrupt && fnIsoInterrupt) {
        fnIsoFilterInterrupt(xhci, src);
        fnIsoInterrupt(xhci, src, 0);
        const uint64_t ticks = __atomic_add_fetch(&statIsoPollTicks, 1, __ATOMIC_RELAXED);
        maybePublishCounters(ticks);
    }

    if (!slot->stopping && !xhci->isInactive() &&
        __atomic_load_n(&slot->activeIsoCount, __ATOMIC_ACQUIRE) > 0) {
        sender->setTimeoutUS(activeOptions.pollPeriodUs);
    }
}

inline bool isIsoTransferRing(void *ring) {
    return ring && static_cast<OSObject *>(ring)->metaCast("AppleUSBXHCIIsochronousTransferRing") != nullptr;
}
#endif

void wrappedRegisterPeriodic(void *xhci, void *ring) {
    reinterpret_cast<void (*)(void *, void *)>(origRegisterPeriodic)(xhci, ring);
#if defined(KERNEL)
    if (!__atomic_load_n(&state.active, __ATOMIC_ACQUIRE) || !xhci || !isIsoTransferRing(ring)) return;
    auto *svc = static_cast<IOService *>(xhci);
    if (svc->isInactive()) return;
    PollSlot *slot = findPollSlot(svc, true);
    if (!slot || slot->stopping) return;

    if (!slot->timer) {
        IOWorkLoop *wl = svc->getWorkLoop();
        if (wl) {
            IOTimerEventSource *timer = IOTimerEventSource::timerEventSource(svc, pollTimerAction);
            if (timer) {
                if (wl->addEventSource(timer) == kIOReturnSuccess) {
                    slot->timer = timer;
                    slot->workLoop = wl;
                } else {
                    timer->release();
                }
            }
        }
    }

    const uint32_t count = __atomic_add_fetch(&slot->activeIsoCount, 1, __ATOMIC_ACQ_REL);
    __atomic_add_fetch(&statActiveIsoRings, 1, __ATOMIC_RELAXED);
    if (count == 1 && slot->timer) {
        slot->timer->enable();
        slot->timer->setTimeoutUS(activeOptions.pollPeriodUs);
    }
    publishCounters();
#endif
}

void wrappedUnregisterPeriodic(void *xhci, void *ring) {
    reinterpret_cast<void (*)(void *, void *)>(origUnregisterPeriodic)(xhci, ring);
#if defined(KERNEL)
    if (!xhci || !isIsoTransferRing(ring)) return;
    PollSlot *slot = findPollSlot(static_cast<IOService *>(xhci), false);
    if (!slot) return;

    uint32_t cur = __atomic_load_n(&slot->activeIsoCount, __ATOMIC_ACQUIRE);
    while (cur > 0) {
        if (__atomic_compare_exchange_n(&slot->activeIsoCount, &cur, cur - 1, false,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
            uint32_t g = __atomic_load_n(&statActiveIsoRings, __ATOMIC_RELAXED);
            while (g > 0 && !__atomic_compare_exchange_n(&statActiveIsoRings, &g, g - 1, false,
                                                         __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
            if (cur == 1 && slot->timer) {
                slot->timer->cancelTimeout();
                slot->timer->disable();
            }
            publishCounters();
            break;
        }
    }
#endif
}

int32_t wrappedStopThreadCallGated(void *xhci) {
#if defined(KERNEL)
    if (xhci) {
        PollSlot *slot = findPollSlot(static_cast<IOService *>(xhci), false);
        if (slot) teardownPollSlotTimer(slot);
    }
#endif
    return reinterpret_cast<int32_t (*)(void *)>(origStopThreadCallGated)(xhci);
}

void wrappedXhciFreeModeB(void *xhci) {
#if defined(KERNEL)
    if (xhci && pollTableLock) {
        PollSlot *slot = findPollSlot(static_cast<IOService *>(xhci), false);
        if (slot) {
            // Safety net if stopThreadCallGated didn't run
            teardownPollSlotTimer(slot);
            IOLockLock(pollTableLock);
            slot->xhci = nullptr;
            slot->stopping = false;
            IOLockUnlock(pollTableLock);
        }
    }
#endif
    reinterpret_cast<void (*)(void *)>(origXhciFree)(xhci);
}

bool solveChecked(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size,
                  const char *symbol, mach_vm_address_t *outAddr = nullptr) {
    const auto found = patcher.solveSymbol(index, symbol);
    if (!found || found < address || size < 14 || found - address > size - 14) {
        state.failure = symbol;
        patcher.clearError();
        return false;
    }
    if (outAddr) *outAddr = found;
    return true;
}

} // namespace

void configure(const Options &opts) {
    activeOptions = opts;
    if (activeOptions.pollPeriodUs < 250) activeOptions.pollPeriodUs = 250;
    if (activeOptions.pollPeriodUs > 4000) activeOptions.pollPeriodUs = 4000;
    state.isoMode = activeOptions.isoMode;
    state.pollPeriodUs = activeOptions.pollPeriodUs;
}

Status status() {
    Status s;
    s.active = __atomic_load_n(&state.active, __ATOMIC_ACQUIRE);
    s.failure = state.failure;
    s.isoMode = state.isoMode;
    s.pollPeriodUs = state.pollPeriodUs;
    s.hasIrqEventTime = state.hasIrqEventTime;
    return s;
}

Counters counters() {
    Counters c;
    c.isoEnqueued = __atomic_load_n(&statIsoEnqueued, __ATOMIC_RELAXED);
    c.isoEvents = __atomic_load_n(&statIsoEvents, __ATOMIC_RELAXED);
    c.isoScavenged = __atomic_load_n(&statIsoScavenged, __ATOMIC_RELAXED);
    c.isoIrqTsHits = __atomic_load_n(&statIsoIrqTsHits, __ATOMIC_RELAXED);
    c.isoFallbackTsHits = __atomic_load_n(&statIsoFallbackTsHits, __ATOMIC_RELAXED);
    c.isoPollTicks = __atomic_load_n(&statIsoPollTicks, __ATOMIC_RELAXED);
    c.activeIsoRings = __atomic_load_n(&statActiveIsoRings, __ATOMIC_RELAXED);
    return c;
}

void install(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size) {
    origTransferEnqueue = origSetAddress = origIsoEnqueue = 0;
    origFilterOccurred = origPrimaryInterrupt = origIsoTransferEvent = 0;
    origRegisterPeriodic = origUnregisterPeriodic = origStopThreadCallGated = origXhciFree = 0;
    fnIsoScavenge = nullptr;
    fnIsoFilterInterrupt = nullptr;
    fnIsoInterrupt = nullptr;
    fnMlAtInterruptContext = nullptr;
    fnMlCpuIntEventTime = nullptr;
    irqTimes.reset();
    primaryFrames.reset();
    state.isoMode = activeOptions.isoMode;
    state.pollPeriodUs = activeOptions.pollPeriodUs;
    state.hasIrqEventTime = false;

#if defined(KERNEL)
    nanoseconds_to_absolutetime(2000000ULL, &maxIrqAgeTicks);
#else
    maxIrqAgeTicks = 2000000ULL;
#endif

    // Core non-iso symbols required in all modes
    if (!solveChecked(patcher, index, address, size, SymTransferEnqueue) ||
        !solveChecked(patcher, index, address, size, SymSetAddress)) {
        return;
    }

    if (activeOptions.isoMode == IsoMode::Ring0) {
        mach_vm_address_t scavengeAddr = 0;
        if (!solveChecked(patcher, index, address, size, SymIsoEnqueue) ||
            !solveChecked(patcher, index, address, size, SymFilterOccurred) ||
            !solveChecked(patcher, index, address, size, SymPrimaryInterrupt) ||
            !solveChecked(patcher, index, address, size, SymIsoTransferEvent) ||
            !solveChecked(patcher, index, address, size, SymIsoScavenge, &scavengeAddr) ||
            !solveChecked(patcher, index, address, size, SymXhciFree)) {
            return;
        }
        const auto mlAtIrq = patcher.solveSymbol(KernelPatcher::KernelID, SymMlAtInterruptContext);
        if (!mlAtIrq) {
            state.failure = SymMlAtInterruptContext;
            patcher.clearError();
            return;
        }
        const auto mlCpuIntTime = patcher.solveSymbol(KernelPatcher::KernelID, SymMlCpuIntEventTime);
        patcher.clearError();

        fnIsoScavenge = reinterpret_cast<ScavengeFn>(scavengeAddr);
        fnMlAtInterruptContext = reinterpret_cast<MlAtIrqFn>(mlAtIrq);
        fnMlCpuIntEventTime = reinterpret_cast<MlCpuIntTimeFn>(mlCpuIntTime);
        state.hasIrqEventTime = (fnMlCpuIntEventTime != nullptr);

        KernelPatcher::RouteRequest routes[] = {
            {SymTransferEnqueue, reinterpret_cast<mach_vm_address_t>(wrappedEnqueue), origTransferEnqueue},
            {SymIsoEnqueue, reinterpret_cast<mach_vm_address_t>(wrappedIsoEnqueue), origIsoEnqueue},
            {SymSetAddress, reinterpret_cast<mach_vm_address_t>(wrappedSetAddress), origSetAddress},
            {SymFilterOccurred, reinterpret_cast<mach_vm_address_t>(wrappedFilterOccurred), origFilterOccurred},
            {SymPrimaryInterrupt, reinterpret_cast<mach_vm_address_t>(wrappedPrimaryInterrupt), origPrimaryInterrupt},
            {SymIsoTransferEvent, reinterpret_cast<mach_vm_address_t>(wrappedIsoTransferEvent), origIsoTransferEvent},
            {SymXhciFree, reinterpret_cast<mach_vm_address_t>(wrappedXhciFreeModeA), origXhciFree},
        };
        const bool routed = patcher.routeMultiple(index, routes, 7, 0, 0, true, false);
        const bool success = routed && origTransferEnqueue && origIsoEnqueue && origSetAddress &&
                             origFilterOccurred && origPrimaryInterrupt && origIsoTransferEvent && origXhciFree;
        state.failure = success ? "" : "detour installation (ring0)";
        patcher.clearError();
        __atomic_store_n(&state.active, success, __ATOMIC_RELEASE);
        return;
    }

    if (activeOptions.isoMode == IsoMode::Ring2) {
        mach_vm_address_t isoFilterAddr = 0, isoIntAddr = 0;
        if (!solveChecked(patcher, index, address, size, SymRegisterPeriodic) ||
            !solveChecked(patcher, index, address, size, SymUnregisterPeriodic) ||
            !solveChecked(patcher, index, address, size, SymStopThreadCallGated) ||
            !solveChecked(patcher, index, address, size, SymXhciFree) ||
            !solveChecked(patcher, index, address, size, SymIsoFilterInterrupt, &isoFilterAddr) ||
            !solveChecked(patcher, index, address, size, SymIsoInterrupt, &isoIntAddr)) {
            return;
        }
#if defined(KERNEL)
        if (!pollTableLock) {
            pollTableLock = IOLockAlloc();
            if (!pollTableLock) {
                state.failure = "poll lock alloc";
                return;
            }
        }
#endif
        fnIsoFilterInterrupt = reinterpret_cast<IsoFilterFn>(isoFilterAddr);
        fnIsoInterrupt = reinterpret_cast<IsoInterruptFn>(isoIntAddr);

        KernelPatcher::RouteRequest routes[] = {
            {SymTransferEnqueue, reinterpret_cast<mach_vm_address_t>(wrappedEnqueue), origTransferEnqueue},
            {SymSetAddress, reinterpret_cast<mach_vm_address_t>(wrappedSetAddress), origSetAddress},
            {SymRegisterPeriodic, reinterpret_cast<mach_vm_address_t>(wrappedRegisterPeriodic), origRegisterPeriodic},
            {SymUnregisterPeriodic, reinterpret_cast<mach_vm_address_t>(wrappedUnregisterPeriodic), origUnregisterPeriodic},
            {SymStopThreadCallGated, reinterpret_cast<mach_vm_address_t>(wrappedStopThreadCallGated), origStopThreadCallGated},
            {SymXhciFree, reinterpret_cast<mach_vm_address_t>(wrappedXhciFreeModeB), origXhciFree},
        };
        const bool routed = patcher.routeMultiple(index, routes, 6, 0, 0, true, false);
        const bool success = routed && origTransferEnqueue && origSetAddress &&
                             origRegisterPeriodic && origUnregisterPeriodic &&
                             origStopThreadCallGated && origXhciFree;
        state.failure = success ? "" : "detour installation (ring2)";
        patcher.clearError();
        __atomic_store_n(&state.active, success, __ATOMIC_RELEASE);
        return;
    }

    // IsoMode::Off (non-iso Ring 0 only, leave iso untouched on Ring 2)
    KernelPatcher::RouteRequest routes[] = {
        {SymTransferEnqueue, reinterpret_cast<mach_vm_address_t>(wrappedEnqueue), origTransferEnqueue},
        {SymSetAddress, reinterpret_cast<mach_vm_address_t>(wrappedSetAddress), origSetAddress},
    };
    const bool routed = patcher.routeMultiple(index, routes, 2, 0, 0, true, false);
    const bool success = routed && origTransferEnqueue && origSetAddress;
    state.failure = success ? "" : "detour installation (off)";
    patcher.clearError();
    __atomic_store_n(&state.active, success, __ATOMIC_RELEASE);
}

} // namespace XhciLagFix
