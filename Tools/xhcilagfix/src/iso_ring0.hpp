#pragma once
#include <stdint.h>
#include <stddef.h>

namespace XhciLagFix { namespace IsoRing0 {

static constexpr size_t MaxControllers = 16;
static constexpr size_t MaxActiveFrames = 16;
static constexpr size_t MaxDirtyRings = 32;

// Wait-free, ISR-safe per-controller hardware interrupt timestamp cache.
// Writers run in filterOccurred() ISR; readers run in primaryInterrupt() workloop.
class IrqTimeTable {
public:
    struct Slot {
        uintptr_t xhci;
        uint64_t ts;
    };

    void reset() {
        for (size_t i = 0; i < MaxControllers; i++) {
            __atomic_store_n(&slots_[i].ts, 0, __ATOMIC_RELAXED);
            __atomic_store_n(&slots_[i].xhci, 0, __ATOMIC_RELEASE);
        }
    }

    void record(void *xhci, uint64_t ts) {
        const uintptr_t key = reinterpret_cast<uintptr_t>(xhci);
        if (!key || !ts) return;
        for (size_t i = 0; i < MaxControllers; i++) {
            if (__atomic_load_n(&slots_[i].xhci, __ATOMIC_ACQUIRE) == key) {
                __atomic_store_n(&slots_[i].ts, ts, __ATOMIC_RELEASE);
                return;
            }
        }
        for (size_t i = 0; i < MaxControllers; i++) {
            uintptr_t expected = 0;
            if (__atomic_compare_exchange_n(&slots_[i].xhci, &expected, key, false,
                                            __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
                __atomic_store_n(&slots_[i].ts, ts, __ATOMIC_RELEASE);
                return;
            }
        }
    }

    uint64_t loadFresh(void *xhci, uint64_t now, uint64_t maxAge) const {
        const uintptr_t key = reinterpret_cast<uintptr_t>(xhci);
        if (!key) return 0;
        for (size_t i = 0; i < MaxControllers; i++) {
            if (__atomic_load_n(&slots_[i].xhci, __ATOMIC_ACQUIRE) == key) {
                const uint64_t ts = __atomic_load_n(&slots_[i].ts, __ATOMIC_ACQUIRE);
                if (ts != 0 && now >= ts && (now - ts) <= maxAge) return ts;
                return 0;
            }
        }
        return 0;
    }

    void erase(void *xhci) {
        const uintptr_t key = reinterpret_cast<uintptr_t>(xhci);
        if (!key) return;
        for (size_t i = 0; i < MaxControllers; i++) {
            if (__atomic_load_n(&slots_[i].xhci, __ATOMIC_ACQUIRE) == key) {
                __atomic_store_n(&slots_[i].ts, 0, __ATOMIC_RELAXED);
                __atomic_store_n(&slots_[i].xhci, 0, __ATOMIC_RELEASE);
                return;
            }
        }
    }

private:
    Slot slots_[MaxControllers]{};
};

// Stack-allocated frame active for the duration of AppleUSBXHCI::primaryInterrupt().
// Popped BEFORE calling scavengeRequests() so re-entrant callbacks start fresh.
struct PrimaryFrame {
    uintptr_t thread {0};
    void *xhci {nullptr};
    PrimaryFrame *prev {nullptr};
    void *dirty[MaxDirtyRings]{};
    uint32_t dirtyCount {0};
    bool overflow {false};

    // Returns true iff `ring` was newly inserted (caller must retain `ring`).
    // Sets `overflow = true` and returns false if full (caller should scavenge inline).
    bool markDirty(void *ring, bool &alreadyPresent) {
        alreadyPresent = false;
        if (!ring) return false;
        for (uint32_t i = 0; i < dirtyCount; i++) {
            if (dirty[i] == ring) {
                alreadyPresent = true;
                return false;
            }
        }
        if (dirtyCount < MaxDirtyRings) {
            dirty[dirtyCount++] = ring;
            return true;
        }
        overflow = true;
        return false;
    }
};

// Lock-free per-thread registry supporting concurrent controllers on multiple CPUs
// and nested primaryInterrupt() invocations on the same thread.
class PrimaryFrameTable {
public:
    void reset() {
        for (size_t i = 0; i < MaxActiveFrames; i++) {
            __atomic_store_n(&slots_[i], nullptr, __ATOMIC_RELEASE);
        }
    }

    // Returns slot index in [0, MaxActiveFrames) or -1 if saturated.
    int push(PrimaryFrame *frame) {
        if (!frame || !frame->thread) return -1;
        // Check if this thread already owns a slot (nested primaryInterrupt).
        for (size_t i = 0; i < MaxActiveFrames; i++) {
            PrimaryFrame *cur = __atomic_load_n(&slots_[i], __ATOMIC_ACQUIRE);
            if (cur && cur->thread == frame->thread) {
                frame->prev = cur;
                __atomic_store_n(&slots_[i], frame, __ATOMIC_RELEASE);
                return static_cast<int>(i);
            }
        }
        // Otherwise claim a free slot via CAS.
        frame->prev = nullptr;
        for (size_t i = 0; i < MaxActiveFrames; i++) {
            PrimaryFrame *expected = nullptr;
            if (__atomic_compare_exchange_n(&slots_[i], &expected, frame, false,
                                            __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
                return static_cast<int>(i);
            }
        }
        return -1;
    }

    void pop(int slotIndex, PrimaryFrame *frame) {
        if (slotIndex < 0 || static_cast<size_t>(slotIndex) >= MaxActiveFrames || !frame) return;
        __atomic_store_n(&slots_[slotIndex], frame->prev, __ATOMIC_RELEASE);
        frame->prev = nullptr;
    }

    PrimaryFrame *find(uintptr_t thread) const {
        if (!thread) return nullptr;
        for (size_t i = 0; i < MaxActiveFrames; i++) {
            PrimaryFrame *cur = __atomic_load_n(&slots_[i], __ATOMIC_ACQUIRE);
            if (cur && cur->thread == thread) return cur;
        }
        return nullptr;
    }

private:
    PrimaryFrame *slots_[MaxActiveFrames]{};
};

} }
