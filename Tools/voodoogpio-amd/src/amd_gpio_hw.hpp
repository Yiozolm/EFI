#pragma once

#include <stdint.h>
#include <stddef.h>

namespace AmdGpioHw {

// AMD FCH (Kerncz / Rembrandt / Phoenix AMDI0030) GPIO register layout.
static constexpr int kMaxPins = 184;               // Pin indices 0..183 (offset 0x000..0x2DC)
static constexpr int kMasterRegPinIndex = 63;      // Offset 0xFC is WAKE_INT_MASTER_REG, NOT a GPIO pin!
static constexpr uint32_t kWakeIntMasterReg = 0xFC;
static constexpr uint32_t kWakeIntStatusReg0 = 0x2F8;
static constexpr uint32_t kWakeIntStatusReg1 = 0x2FC;
static constexpr uint32_t kWakeIntStatusReg1Mask = 0x3FFFU; // 32 + 14 = 46 groups * 4 = 184 pins
static constexpr uint32_t kMinMmioLength = 0x300;

// Per-pin 32-bit register bit definitions (AMD FCH PPR / Linux pinctrl-amd.h).
static constexpr uint32_t kBitLevelTrig = 1U << 8;          // 0x00000100: 0=Edge, 1=Level
static constexpr uint32_t kActiveLevelShift = 9;
static constexpr uint32_t kActiveLevelMask = 3U << 9;       // 0x00000600
static constexpr uint32_t kActiveLevelHigh = 0U << 9;       // 0x00000000
static constexpr uint32_t kActiveLevelLow = 1U << 9;        // 0x00000200
static constexpr uint32_t kActiveLevelBoth = 2U << 9;       // 0x00000400
static constexpr uint32_t kTrigAndPolarityMask = kBitLevelTrig | kActiveLevelMask; // 0x00000700

static constexpr uint32_t kBitInterruptEnable = 1U << 11;   // 0x00000800: IntStsEn
static constexpr uint32_t kBitInterruptMask = 1U << 12;     // 0x00001000: IntDeliverEn (1=unmasked, 0=masked)
static constexpr uint32_t kBitPinSts = 1U << 16;            // 0x00010000: current pad input level (RO)
static constexpr uint32_t kBitInterruptSts = 1U << 28;      // 0x10000000: InterruptSts (RW1C)
static constexpr uint32_t kBitWakeSts = 1U << 29;           // 0x20000000: WakeSts (RW1C)
static constexpr uint32_t kStatusMask = kBitInterruptSts | kBitWakeSts; // 0x30000000

// WAKE_INT_MASTER_REG (0xFC) EOI bit.
static constexpr uint32_t kBitMasterEoi = 1U << 29;         // 0x20000000: EOI_MASK

// Linux / VoodooI2C ACPI GPIO interrupt type values (passed to setInterruptTypeForPin).
static constexpr int kIrqTypeNone = 0;
static constexpr int kIrqTypeEdgeRising = 1;
static constexpr int kIrqTypeEdgeFalling = 2;
static constexpr int kIrqTypeEdgeBoth = 3;
static constexpr int kIrqTypeLevelHigh = 4;
static constexpr int kIrqTypeLevelLow = 8;
static constexpr int kIrqTypeLevelMask = kIrqTypeLevelHigh | kIrqTypeLevelLow;

// Safety bounds.
static constexpr int kEnableReadbackMaxSpins = 64;
static constexpr uint32_t kStormEmptyThreshold = 500;
static constexpr uint64_t kStormSpuriousThreshold = 64;
static constexpr int kMaxDispatchPerIrq = 16;

struct MmioOps {
    uint32_t (*read32)(void *ctx, uint32_t offset);
    void (*write32)(void *ctx, uint32_t offset, uint32_t value);
    void *ctx;
};

struct PinSlot {
    void *owner;
    void *action;
    void *refCon;
    int irqType;
    uint32_t origReg;
    uint32_t savedReg;
    bool registered;
    bool typeApplied;
    bool enabled;
    bool hasSavedReg;
};

struct DispatchItem {
    void *owner;
    void *action;
    void *refCon;
    int pin;
};

struct IrqOutcome {
    DispatchItem items[kMaxDispatchPerIrq];
    int dispatchCount;
    bool handledAny;
    bool strayFound;
    bool tripStorm;
};

struct Telemetry {
    uint64_t irqCount;
    uint64_t dispatchedCount;
    uint64_t spuriousCount;
    uint64_t emptyIrqCount;
    uint64_t enableReadbackTimeouts;
    uint32_t consecutiveEmptyIrqs;
    int32_t lastSpuriousPin;
    int32_t registeredCount;
    bool stormTripped;
};

static inline bool isValidPin(int pin) {
    return pin >= 0 && pin < kMaxPins && pin != kMasterRegPinIndex;
}

static inline uint32_t pinOffset(int pin) {
    return static_cast<uint32_t>(pin) * 4U;
}

static inline bool isSupportedIrqType(int type) {
    switch (type) {
        case kIrqTypeEdgeRising:
        case kIrqTypeEdgeFalling:
        case kIrqTypeEdgeBoth:
        case kIrqTypeLevelHigh:
        case kIrqTypeLevelLow:
            return true;
        default:
            return false;
    }
}

static inline bool isLevelType(int type) {
    return (type & kIrqTypeLevelMask) != 0;
}

static inline bool encodeTriggerBits(int type, uint32_t *outBits) {
    if (!outBits) return false;
    switch (type) {
        case kIrqTypeEdgeRising:
            *outBits = kActiveLevelHigh;
            return true;
        case kIrqTypeEdgeFalling:
            *outBits = kActiveLevelLow;
            return true;
        case kIrqTypeEdgeBoth:
            *outBits = kActiveLevelBoth;
            return true;
        case kIrqTypeLevelHigh:
            *outBits = kBitLevelTrig | kActiveLevelHigh;
            return true;
        case kIrqTypeLevelLow:
            *outBits = kBitLevelTrig | kActiveLevelLow;
            return true;
        default:
            return false;
    }
}

// Pure hardware state machine. Callers serialize all methods under irqLock (spinlock w/ IRQs disabled).
class ControllerCore {
public:
    void init(MmioOps ops) {
        mmio_ = ops;
        for (int i = 0; i < kMaxPins; ++i) {
            pins_[i] = {};
        }
        stats_ = {};
        stats_.lastSpuriousPin = -1;
        // CRITICAL FIX #1: Never touch 0x000..0x2DC or 0xFC (WAKE_INT_MASTER_REG) during init!
        // Untouched firmware/EC/SCI/wake GPIO pins must remain completely undisturbed.
    }

    bool setInterruptTypeForPin(int pin, int type) {
        if (!isValidPin(pin) || !isSupportedIrqType(type)) return false;
        pins_[pin].irqType = type;
        pins_[pin].typeApplied = false;
        return true;
    }

    int getPinIrqType(int pin) const {
        if (!isValidPin(pin)) return kIrqTypeNone;
        return pins_[pin].irqType;
    }

    bool isPinRegistered(int pin) const {
        return isValidPin(pin) && pins_[pin].registered;
    }

    // Registers pin callback and ensures the pin starts masked with its trigger type configured.
    // Sets *isFirstClient = true when transitioning from 0 -> 1 registered pins.
    bool registerPin(int pin, void *owner, void *action, void *refCon, bool *isFirstClient) {
        if (isFirstClient) *isFirstClient = false;
        if (!isValidPin(pin) || !owner || !action) return false;
        PinSlot &slot = pins_[pin];
        if (slot.registered) return false;

        slot.origReg = read32(pinOffset(pin));
        slot.owner = owner;
        slot.action = action;
        slot.refCon = refCon;
        slot.registered = true;
        slot.enabled = false;
        slot.typeApplied = false;
        slot.hasSavedReg = false;

        // Ensure pin is masked (BIT 12 = 0) before provider IRQ 7 is attached.
        if (isSupportedIrqType(slot.irqType)) {
            applyTypeMasked(pin, slot.irqType);
            slot.typeApplied = true;
        } else {
            uint32_t reg = slot.origReg & ~(kBitInterruptMask | kStatusMask);
            write32(pinOffset(pin), reg | kStatusMask);
        }

        stats_.registeredCount++;
        if (isFirstClient) *isFirstClient = (stats_.registeredCount == 1);
        return true;
    }

    // Reverts registration (e.g. if provider->registerInterrupt fails, or on unregisterInterrupt).
    // Sets *isLastClient = true when transitioning from 1 -> 0 registered pins.
    bool unregisterPin(int pin, bool *isLastClient) {
        if (isLastClient) *isLastClient = false;
        if (!isValidPin(pin)) return false;
        PinSlot &slot = pins_[pin];
        if (!slot.registered) return false;

        // Restore original BIOS pin config while keeping BIT(12) masked (0) and clearing RW1C bits.
        uint32_t restore = (slot.origReg & ~(kBitInterruptMask | kStatusMask));
        write32(pinOffset(pin), restore | kStatusMask);

        slot = {};
        if (stats_.registeredCount > 0) stats_.registeredCount--;
        if (isLastClient) *isLastClient = (stats_.registeredCount == 0);
        return true;
    }

    // Masks ONLY BIT(12) (InterruptMask / IntDeliverEn) on `pin`.
    // CRITICAL FIX #4: Preserves bits [11:0] (InterruptEnable, LevelTrig, ActiveLevel, Debounce),
    // bits [27:13] (WakeCntrl, PullUp, etc.), and does NOT accidentally W1C-clear status bits.
    bool disablePin(int pin) {
        if (!isValidPin(pin)) return false;
        PinSlot &slot = pins_[pin];
        if (!slot.registered) return false;

        uint32_t off = pinOffset(pin);
        uint32_t reg = read32(off);
        reg &= ~(kBitInterruptMask | kStatusMask);
        write32(off, reg);
        slot.enabled = false;
        return true;
    }

    // Configures trigger type FIRST (if needed), clears stale level status while masked,
    // then sets BIT(11)|BIT(12) with a bounded readback check.
    // CRITICAL FIX #5: Never enables before set_type; never spins infinitely.
    bool enablePin(int pin, bool sendInitialEoi) {
        if (!isValidPin(pin) || stats_.stormTripped) return false;
        PinSlot &slot = pins_[pin];
        if (!slot.registered) return false;

        if (!slot.typeApplied && isSupportedIrqType(slot.irqType)) {
            applyTypeMasked(pin, slot.irqType);
            slot.typeApplied = true;
        }

        uint32_t off = pinOffset(pin);
        uint32_t reg = read32(off) & ~kStatusMask;

        // For level-triggered pins (e.g. ELAN2310 pin 8 ActiveLow), clear any stale
        // pre-I2C-read INTERRUPT_STS while BIT(12)=0. If the pad is still asserted LOW,
        // hardware immediately re-asserts BIT(28) because LEVEL_TRIG=1 and BIT(11)=1.
        if (isLevelType(slot.irqType)) {
            write32(off, (reg & ~kBitInterruptMask) | kBitInterruptEnable | kBitInterruptSts);
        }

        if (sendInitialEoi) {
            writeEoi();
        }

        const uint32_t want = kBitInterruptEnable | kBitInterruptMask;
        write32(off, reg | want);

        for (int spin = 0; spin < kEnableReadbackMaxSpins; ++spin) {
            if ((read32(off) & want) == want) break;
            if (spin + 1 == kEnableReadbackMaxSpins) {
                stats_.enableReadbackTimeouts++;
            }
        }

        slot.enabled = true;
        return true;
    }

    // Primary hardware ISR core. Must run under irqLock; caller dispatches returned items
    // AFTER releasing irqLock so IOInterruptEventSource can call disableInterrupt() safely.
    // CRITICAL FIX #2: Never misclassifies macOS source=0 as spurious.
    // CRITICAL FIX #3: Never re-unmasks Level-triggered pins inside ISR.
    IrqOutcome handleIrq() {
        IrqOutcome out = {};
        stats_.irqCount++;

        const uint32_t reg0 = read32(kWakeIntStatusReg0);
        const uint32_t reg1 = read32(kWakeIntStatusReg1) & kWakeIntStatusReg1Mask;
        uint64_t status = (static_cast<uint64_t>(reg1) << 32) | static_cast<uint64_t>(reg0);

        while (status != 0) {
            const int group = __builtin_ctzll(status);
            status &= (status - 1ULL);
            const int basePin = group * 4;

            for (int j = 0; j < 4; ++j) {
                const int pin = basePin + j;
                if (!isValidPin(pin)) continue;

                const uint32_t off = pinOffset(pin);
                const uint32_t pinReg = read32(off);

                if ((pinReg & kStatusMask) == 0) continue;
                if ((pinReg & kBitInterruptMask) == 0) continue;

                PinSlot &slot = pins_[pin];
                if (slot.registered && slot.owner && slot.action) {
                    out.handledAny = true;
                    stats_.dispatchedCount++;

                    if (isLevelType(slot.irqType)) {
                        // Proactively mask BIT(12) and W1C-clear status bits so IRQ 7 de-asserts
                        // cleanly until WorkLoop services I2C and calls enableInterrupt(pin).
                        const uint32_t nextReg = (pinReg & ~kBitInterruptMask) | (pinReg & kStatusMask);
                        write32(off, nextReg);
                        slot.enabled = false;
                    } else {
                        // Edge-triggered: W1C-clear status bits while keeping BIT(12) unmasked.
                        write32(off, pinReg);
                    }

                    if (out.dispatchCount < kMaxDispatchPerIrq) {
                        out.items[out.dispatchCount++] = {slot.owner, slot.action, slot.refCon, pin};
                    }
                } else {
                    // Unregistered pin with BIT(12)=1 and status set: mask ONLY BIT(12) + W1C status,
                    // preserving its trigger config, debounce, and WAKE_CNTRL bits.
                    out.strayFound = true;
                    stats_.spuriousCount++;
                    stats_.lastSpuriousPin = pin;
                    const uint32_t nextReg = (pinReg & ~kBitInterruptMask) | (pinReg & kStatusMask);
                    write32(off, nextReg);
                }
            }
        }

        // Always issue controller EOI to WAKE_INT_MASTER_REG (0xFC |= BIT 29).
        writeEoi();

        if (out.handledAny || out.strayFound) {
            stats_.consecutiveEmptyIrqs = 0;
        } else {
            stats_.emptyIrqCount++;
            stats_.consecutiveEmptyIrqs++;
            if (stats_.consecutiveEmptyIrqs >= kStormEmptyThreshold && !stats_.stormTripped) {
                stats_.stormTripped = true;
                out.tripStorm = true;
            }
        }

        if (stats_.spuriousCount >= kStormSpuriousThreshold && !stats_.stormTripped) {
            stats_.stormTripped = true;
            out.tripStorm = true;
        }

        return out;
    }

    // Power management: ONLY save/restore pins registered by macOS clients (never touch firmware pins!).
    void suspendRegisteredPins() {
        for (int pin = 0; pin < kMaxPins; ++pin) {
            if (!isValidPin(pin)) continue;
            PinSlot &slot = pins_[pin];
            if (!slot.registered) continue;
            uint32_t reg = read32(pinOffset(pin));
            slot.savedReg = reg & ~kStatusMask;
            slot.hasSavedReg = true;
            // Mask delivery while suspended; preserve WAKE_CNTRL bits.
            write32(pinOffset(pin), slot.savedReg & ~kBitInterruptMask);
        }
    }

    void resumeRegisteredPins() {
        bool anyEnabled = false;
        for (int pin = 0; pin < kMaxPins; ++pin) {
            if (!isValidPin(pin)) continue;
            PinSlot &slot = pins_[pin];
            if (!slot.registered || !slot.hasSavedReg) continue;
            uint32_t restore = slot.savedReg & ~kStatusMask;
            // Clear any stale wake/interrupt status before re-enabling delivery.
            write32(pinOffset(pin), (restore & ~kBitInterruptMask) | kStatusMask);
            write32(pinOffset(pin), restore);
            if (restore & kBitInterruptMask) {
                anyEnabled = true;
                slot.enabled = true;
            }
            slot.hasSavedReg = false;
        }
        if (anyEnabled) {
            writeEoi();
        }
    }

    void writeEoi() {
        const uint32_t master = read32(kWakeIntMasterReg);
        write32(kWakeIntMasterReg, master | kBitMasterEoi);
    }

    uint32_t readRawReg(uint32_t offset) const {
        return read32(offset);
    }

    const Telemetry &telemetry() const {
        return stats_;
    }

private:
    uint32_t read32(uint32_t offset) const {
        return mmio_.read32(mmio_.ctx, offset);
    }

    void write32(uint32_t offset, uint32_t value) {
        mmio_.write32(mmio_.ctx, offset, value);
    }

    void applyTypeMasked(int pin, int type) {
        uint32_t modeBits = 0;
        if (!encodeTriggerBits(type, &modeBits)) return;
        const uint32_t off = pinOffset(pin);
        uint32_t reg = read32(off);
        reg &= ~(kTrigAndPolarityMask | kBitInterruptMask | kStatusMask);
        reg |= modeBits;
        // Write config with BIT(12)=0 (masked) and W1C-clear stale status bits on this pin.
        write32(off, reg | kStatusMask);
    }

    MmioOps mmio_ {};
    PinSlot pins_[kMaxPins] {};
    Telemetry stats_ {};
};

} // namespace AmdGpioHw
