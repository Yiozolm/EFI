#include "fix.hpp"
#include "route0.hpp"
#include "symbols.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>

using namespace XhciLagFix;
namespace R = XhciLagFix::AllRoute0;

namespace XhciLagFix {
static unsigned counterPublishes = 0;
void publishCounters() { ++counterPublishes; }
void publishStatus() {}
}

struct TRB { uint32_t word[4]; };
struct TD { uintptr_t array; uint32_t capacity, reserved; uint64_t dma; uintptr_t next; };
static_assert(offsetof(TD, next) == R::TDNext, "TD ABI");

struct Fixture {
    alignas(16) uint8_t request[0x100]{};
    alignas(16) TRB trbs[16]{};
    TD td{reinterpret_cast<uintptr_t>(trbs), 16, 0, 0, 0};
    uintptr_t queue = reinterpret_cast<uintptr_t>(&td);
    Fixture() {
        const uintptr_t qp = reinterpret_cast<uintptr_t>(&queue);
        std::memcpy(request + R::RequestQueue, &qp, sizeof(qp));
        const uint32_t types[] = {2, 3, 4, 5, 1, 7, 8, 6};
        for (unsigned i = 0; i < 8; i++) {
            trbs[i].word[2] = (2U << 22) | 71;
            trbs[i].word[3] = (types[i] << 10) | 33;
        }
    }
};

// Mock image layout with 12 distinct 64-byte symbol slots
alignas(32) static uint8_t mockImage[12][64];
static const char *scenario = nullptr;
static bool expectRewrite = true;
static int mockInIrq = 0;
static uint64_t mockCpuIrqTime = 0;

// Captured routed wrappers
static mach_vm_address_t wrapTransferEnqueue = 0;
static mach_vm_address_t wrapIsoEnqueue = 0;
static mach_vm_address_t wrapSetAddress = 0;
static mach_vm_address_t wrapFilterOccurred = 0;
static mach_vm_address_t wrapPrimaryInterrupt = 0;
static mach_vm_address_t wrapIsoTransferEvent = 0;
static mach_vm_address_t wrapRegisterPeriodic = 0;
static mach_vm_address_t wrapUnregisterPeriodic = 0;
static mach_vm_address_t wrapStopGated = 0;
static mach_vm_address_t wrapXhciFree = 0;

static unsigned scavengeCalls = 0;
static void *lastScavengedRing = nullptr;
static uint64_t lastTransferEventTs = 0;
static int32_t nextTransferEventRet = 0;
static bool triggerIsoInsidePrimary = false;
static bool triggerIrqPreemptInsidePrimary = false;
static void *mockIsoRing = reinterpret_cast<void *>(0x55550);
static void *mockXhci = reinterpret_cast<void *>(0x44440);
static void *mockSource = reinterpret_cast<void *>(0x66660);

static int mockMlAtIrq() { return mockInIrq; }
static uint64_t mockMlCpuIntTime() { return mockCpuIrqTime; }

static int32_t origTransferEnqueueFn(void *ring, void *request) {
    assert(ring == reinterpret_cast<void *>(0x1234));
    if (request) {
        const auto q = loadField<uintptr_t>(request, R::RequestQueue);
        const auto td = loadField<uintptr_t>(reinterpret_cast<void *>(q), 0);
        const auto array = loadField<uintptr_t>(reinterpret_cast<void *>(td), 0);
        for (unsigned i = 0; i < 8; i++) {
            assert(loadField<uint32_t>(reinterpret_cast<void *>(array + i * 16), 8) ==
                   (expectRewrite ? 71U : ((2U << 22) | 71U)));
        }
    }
    return -17;
}

static void *sourceContext = nullptr;
static int32_t origSetAddressFn(void *ring, uint32_t slot, void *context, void *endpoint, bool block) {
    assert(ring == reinterpret_cast<void *>(0x1230) && endpoint == reinterpret_cast<void *>(0x1240) && block && slot == 3);
    assert((context != sourceContext) == expectRewrite);
    auto *words = static_cast<uint32_t *>(context);
    assert(words[2] == (expectRewrite ? 19U : ((1U << 22) | 19U)));
    words[3] &= 0x07ffff00;
    return -29;
}

static bool origFilterOccurredFn(void *, void *) { return false; }

static int32_t origIsoTransferEventFn(void *ring, void *, uint64_t ts) {
    assert(ring == mockIsoRing);
    lastTransferEventTs = ts;
    return nextTransferEventRet;
}

static int32_t origIsoScavengeFn(void *ring) {
    scavengeCalls++;
    lastScavengedRing = ring;
    return 0;
}

static void origPrimaryInterruptFn(void *xhci, void *, int) {
    assert(xhci == mockXhci);
    auto te = reinterpret_cast<int32_t (*)(void *, void *, uint64_t)>(wrapIsoTransferEvent);
    if (triggerIrqPreemptInsidePrimary) {
        // Simulate an ISR preempting primaryInterrupt on the same thread: must NOT mark dirty!
        mockInIrq = 1;
        nextTransferEventRet = 0;
        assert(te(mockIsoRing, nullptr, 12345) == 0);
        assert(lastTransferEventTs == 12345);
        mockInIrq = 0;
        return;
    }
    if (triggerIsoInsidePrimary) {
        // Simulate 2 events: first busy (0xe00002d5), second completes (0), third also completes (dedup)
        nextTransferEventRet = static_cast<int32_t>(0xe00002d5);
        assert(te(mockIsoRing, nullptr, 0) == static_cast<int32_t>(0xe00002d5));
        nextTransferEventRet = 0;
        assert(te(mockIsoRing, nullptr, 0) == 0);
        assert(te(mockIsoRing, nullptr, 0) == 0);
    }
}

static void origRegisterPeriodicFn(void *, void *) {}
static void origUnregisterPeriodicFn(void *, void *) {}
static int32_t origStopGatedFn(void *) { return 0; }
static void origXhciFreeFn(void *) {}
static bool origIsoFilterFn(void *, void *) { return false; }
static void origIsoIntFn(void *, void *, int) {}

mach_vm_address_t KernelPatcher::solveSymbol(size_t index, const char *sym) {
    if (index == KernelPatcher::KernelID) {
        if (!std::strcmp(sym, SymMlAtInterruptContext)) {
            if (!std::strcmp(scenario, "missing_ml_irq")) return 0;
            return reinterpret_cast<uintptr_t>(mockMlAtIrq);
        }
        if (!std::strcmp(sym, SymMlCpuIntEventTime)) {
            if (!std::strcmp(scenario, "no_cpu_int_time")) return 0;
            return reinterpret_cast<uintptr_t>(mockMlCpuIntTime);
        }
        assert(false);
        return 0;
    }
    assert(index == 5);
    const char *all[] = {
        SymTransferEnqueue, SymIsoEnqueue, SymSetAddress, SymFilterOccurred,
        SymPrimaryInterrupt, SymIsoTransferEvent, SymIsoScavenge, SymXhciFree,
        SymRegisterPeriodic, SymUnregisterPeriodic, SymStopThreadCallGated,
        SymIsoFilterInterrupt, SymIsoInterrupt
    };
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) {
        if (!std::strcmp(sym, all[i])) {
            if (!std::strcmp(scenario, "missing") && !std::strcmp(sym, SymIsoScavenge)) return 0;
            if (!std::strcmp(scenario, "bounds") && !std::strcmp(sym, SymSetAddress)) {
                return reinterpret_cast<uintptr_t>(mockImage) + sizeof(mockImage) - 8;
            }
            if (!std::strcmp(sym, SymIsoScavenge)) return reinterpret_cast<uintptr_t>(origIsoScavengeFn);
            if (!std::strcmp(sym, SymIsoFilterInterrupt)) return reinterpret_cast<uintptr_t>(origIsoFilterFn);
            if (!std::strcmp(sym, SymIsoInterrupt)) return reinterpret_cast<uintptr_t>(origIsoIntFn);
            return reinterpret_cast<uintptr_t>(mockImage[i % 12]);
        }
    }
    assert(false);
    return 0;
}

bool KernelPatcher::routeMultiple(size_t index, RouteRequest *reqs, size_t count,
                                  mach_vm_address_t start, size_t size, bool kernel, bool force) {
    assert(index == 5 && !start && !size && kernel && !force);
    for (size_t i = 0; i < count; i++) {
        const char *s = reqs[i].symbol;
        if (!std::strcmp(s, SymTransferEnqueue)) { wrapTransferEnqueue = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origTransferEnqueueFn); }
        else if (!std::strcmp(s, SymIsoEnqueue)) { wrapIsoEnqueue = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origTransferEnqueueFn); }
        else if (!std::strcmp(s, SymSetAddress)) { wrapSetAddress = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origSetAddressFn); }
        else if (!std::strcmp(s, SymFilterOccurred)) { wrapFilterOccurred = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origFilterOccurredFn); }
        else if (!std::strcmp(s, SymPrimaryInterrupt)) { wrapPrimaryInterrupt = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origPrimaryInterruptFn); }
        else if (!std::strcmp(s, SymIsoTransferEvent)) { wrapIsoTransferEvent = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origIsoTransferEventFn); }
        else if (!std::strcmp(s, SymRegisterPeriodic)) { wrapRegisterPeriodic = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origRegisterPeriodicFn); }
        else if (!std::strcmp(s, SymUnregisterPeriodic)) { wrapUnregisterPeriodic = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origUnregisterPeriodicFn); }
        else if (!std::strcmp(s, SymStopThreadCallGated)) { wrapStopGated = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origStopGatedFn); }
        else if (!std::strcmp(s, SymXhciFree)) { wrapXhciFree = reqs[i].to; *reqs[i].org = reinterpret_cast<uintptr_t>(origXhciFreeFn); }
        else assert(false);
        if (!std::strcmp(scenario, "partial") && i == 0) return false;
    }
    return true;
}

int main(int argc, char **argv) {
    assert(argc == 2);
    scenario = argv[1];
    std::memset(mockImage, 0x90, sizeof(mockImage));
    KernelPatcher patcher;

    if (!std::strcmp(scenario, "ring0")) {
        Options opts; opts.isoMode = IsoMode::Ring0;
        configure(opts);
        // Span mockImage + origIsoScavengeFn range cleanly by solving inside mockImage for routed symbols:
        // Note: solveChecked checks range against [address, address+size), so verify non-routed scavenge too.
        // We test bounds with separate scenario; here pass full address span covering mock functions.
        install(patcher, 5, 0x1000, UINT64_MAX - 0x2000);
        auto s = status();
        assert(s.active && s.isoMode == IsoMode::Ring0 && s.hasIrqEventTime && !std::strcmp(s.failure, ""));

        // Test non-iso + iso enqueue rewrite + setAddress rewrite
        expectRewrite = true;
        Fixture f1, f2;
        assert(reinterpret_cast<int32_t (*)(void *, void *)>(wrapTransferEnqueue)(reinterpret_cast<void *>(0x1234), f1.request) == -17);
        assert(reinterpret_cast<int32_t (*)(void *, void *)>(wrapIsoEnqueue)(reinterpret_cast<void *>(0x1234), f2.request) == -17);
        alignas(16) uint32_t slotCtx[8] = {1, 2, (1U << 22) | 19, 0x80000100U, 5, 6, 7, 8};
        sourceContext = slotCtx;
        assert(reinterpret_cast<int32_t (*)(void *, uint32_t, void *, void *, bool)>(wrapSetAddress)(
            reinterpret_cast<void *>(0x1230), 3, slotCtx, reinterpret_cast<void *>(0x1240), true) == -29);
        assert(slotCtx[2] == ((1U << 22) | 19U));
        assert(slotCtx[3] == 0x00000100U);

        // Test Mode A ISR preemption safety: ISR transferEvent does NOT trigger scavenge
        triggerIrqPreemptInsidePrimary = true;
        triggerIsoInsidePrimary = false;
        scavengeCalls = 0;
        reinterpret_cast<void (*)(void *, void *, int)>(wrapPrimaryInterrupt)(mockXhci, mockSource, 1);
        assert(scavengeCalls == 0);

        // Test Mode A normal Ring 0 completion: filterOccurred records ISR ts, primaryInterrupt scavenges ONCE (dedup!)
        triggerIrqPreemptInsidePrimary = false;
        triggerIsoInsidePrimary = true;
        mockInIrq = 1;
        mockCpuIrqTime = 0; // nowTicks() in userspace is 0, so test fallback ts=0 first
        reinterpret_cast<bool (*)(void *, void *)>(wrapFilterOccurred)(mockXhci, mockSource);
        mockInIrq = 0;
        scavengeCalls = 0;
        reinterpret_cast<void (*)(void *, void *, int)>(wrapPrimaryInterrupt)(mockXhci, mockSource, 1);
        assert(scavengeCalls == 1 && lastScavengedRing == mockIsoRing);
        auto c = counters();
        assert(c.isoEnqueued == 1 && c.isoEvents == 3 && c.isoScavenged == 1 && c.isoFallbackTsHits == 3);
        assert(counterPublishes == 1);

        // Cleanup on free
        reinterpret_cast<void (*)(void *)>(wrapXhciFree)(mockXhci);
        std::printf("PASS fix: ring0\n");
        return 0;
    }

    if (!std::strcmp(scenario, "ring2")) {
        Options opts; opts.isoMode = IsoMode::Ring2; opts.pollPeriodUs = 500;
        configure(opts);
        install(patcher, 5, 0x1000, UINT64_MAX - 0x2000);
        auto s = status();
        assert(s.active && s.isoMode == IsoMode::Ring2 && s.pollPeriodUs == 500);
        assert(wrapIsoEnqueue == 0); // MUST NOT hook iso enqueue in Ring 2 mode!
        assert(wrapRegisterPeriodic != 0 && wrapUnregisterPeriodic != 0 && wrapStopGated != 0 && wrapXhciFree != 0);
        std::printf("PASS fix: ring2\n");
        return 0;
    }

    if (!std::strcmp(scenario, "off")) {
        Options opts; opts.isoMode = IsoMode::Off;
        configure(opts);
        install(patcher, 5, 0x1000, UINT64_MAX - 0x2000);
        auto s = status();
        assert(s.active && s.isoMode == IsoMode::Off);
        assert(wrapIsoEnqueue == 0 && wrapPrimaryInterrupt == 0 && wrapRegisterPeriodic == 0);
        std::printf("PASS fix: off\n");
        return 0;
    }

    if (!std::strcmp(scenario, "no_cpu_int_time")) {
        Options opts; opts.isoMode = IsoMode::Ring0;
        configure(opts);
        install(patcher, 5, 0x1000, UINT64_MAX - 0x2000);
        auto s = status();
        assert(s.active && !s.hasIrqEventTime);
        std::printf("PASS fix: no_cpu_int_time fallback\n");
        return 0;
    }

    // Failure scenarios
    Options opts; opts.isoMode = IsoMode::Ring0;
    configure(opts);
    if (!std::strcmp(scenario, "bounds")) {
        install(patcher, 5, reinterpret_cast<uintptr_t>(mockImage), sizeof(mockImage));
        auto s = status();
        assert(!s.active && !std::strcmp(s.failure, SymSetAddress));
        std::printf("PASS fix failure scenario: %s (%s)\n", scenario, s.failure);
        return 0;
    }
    install(patcher, 5, 0x1000, UINT64_MAX - 0x2000);
    auto s = status();
    assert(!s.active);
    if (!std::strcmp(scenario, "missing")) {
        assert(!std::strcmp(s.failure, SymIsoScavenge));
    } else if (!std::strcmp(scenario, "missing_ml_irq")) {
        assert(!std::strcmp(s.failure, SymMlAtInterruptContext));
    } else if (!std::strcmp(scenario, "partial")) {
        assert(!std::strcmp(s.failure, "detour installation (ring0)"));
    } else {
        assert(false);
    }
    std::printf("PASS fix failure scenario: %s (%s)\n", scenario, s.failure);
    return 0;
}
