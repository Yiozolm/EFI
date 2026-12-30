#include "amd_gpio_hw.hpp"
#include <assert.h>
#include <stdio.h>
#include <string.h>

using namespace AmdGpioHw;

namespace {

struct FakeAmdFch {
    uint32_t regs[kMinMmioLength / 4];
    bool pinLow[kMaxPins];
    uint32_t writeCount;
    uint32_t eoiCount;
    bool forceUnlatchEnable;

    void reset() {
        memset(regs, 0, sizeof(regs));
        memset(pinLow, 0, sizeof(pinLow));
        writeCount = 0;
        eoiCount = 0;
        forceUnlatchEnable = false;
    }

    // Recompute WAKE_INT_STATUS_REG0/1 and Level-Low latching from hardware pin states.
    void syncHardware() {
        uint64_t status = 0;
        for (int p = 0; p < kMaxPins; ++p) {
            if (!isValidPin(p)) continue;
            uint32_t &r = regs[p];
            if (pinLow[p]) {
                r &= ~kBitPinSts;
            } else {
                r |= kBitPinSts;
            }
            const bool levelTrig = (r & kBitLevelTrig) != 0;
            const uint32_t pol = r & kActiveLevelMask;
            if (levelTrig && (r & kBitInterruptEnable)) {
                if ((pol == kActiveLevelLow && pinLow[p]) ||
                    (pol == kActiveLevelHigh && !pinLow[p])) {
                    r |= kBitInterruptSts;
                }
            }
            if (r & kStatusMask) {
                status |= (1ULL << (p / 4));
            }
        }
        regs[kWakeIntStatusReg0 / 4] = static_cast<uint32_t>(status & 0xFFFFFFFFULL);
        regs[kWakeIntStatusReg1 / 4] = static_cast<uint32_t>((status >> 32) & kWakeIntStatusReg1Mask);
    }

    void triggerEdge(int pin) {
        assert(isValidPin(pin));
        if (regs[pin] & kBitInterruptEnable) {
            regs[pin] |= kBitInterruptSts;
        }
        syncHardware();
    }

    static uint32_t read32(void *ctx, uint32_t off) {
        auto *hw = static_cast<FakeAmdFch *>(ctx);
        assert((off & 3U) == 0 && off < kMinMmioLength);
        hw->syncHardware();
        return hw->regs[off / 4];
    }

    static void write32(void *ctx, uint32_t off, uint32_t val) {
        auto *hw = static_cast<FakeAmdFch *>(ctx);
        assert((off & 3U) == 0 && off < kMinMmioLength);
        hw->writeCount++;

        if (off == kWakeIntMasterReg) {
            if (val & kBitMasterEoi) {
                hw->eoiCount++;
            }
            // EOI bit is self-clearing; preserve lower config bits written.
            hw->regs[off / 4] = val & ~kBitMasterEoi;
            return;
        }
        if (off == kWakeIntStatusReg0 || off == kWakeIntStatusReg1) {
            return;
        }

        const int pin = static_cast<int>(off / 4);
        assert(isValidPin(pin));
        uint32_t cur = hw->regs[pin];
        // RW1C semantics on bits 28 & 29; PIN_STS (bit 16) is RO.
        uint32_t clearedStatus = (cur & kStatusMask) & ~(val & kStatusMask);
        uint32_t next = (val & ~(kStatusMask | kBitPinSts)) | (cur & kBitPinSts) | clearedStatus;
        if (hw->forceUnlatchEnable) {
            next &= ~(kBitInterruptEnable | kBitInterruptMask);
        }
        hw->regs[pin] = next;
        hw->syncHardware();
    }
};

void testInitTouchesZeroHardwareRegs() {
    FakeAmdFch hw;
    hw.reset();
    // Live RedmiBook Phoenix BIOS values:
    hw.regs[kMasterRegPinIndex] = 0x0000A800U; // WAKE_INT_MASTER_REG (0xFC) with bits [15:11] set!
    hw.regs[8] = 0x08152B00U;                  // Live ELAN2310 pin 8
    hw.regs[2] = 0x0010E800U;                  // Simulated firmware wake/EC pin

    ControllerCore core;
    core.init({&FakeAmdFch::read32, &FakeAmdFch::write32, &hw});

    assert(hw.writeCount == 0);
    assert(hw.regs[kMasterRegPinIndex] == 0x0000A800U);
    assert(hw.regs[8] == 0x08152B00U);
    assert(hw.regs[2] == 0x0010E800U);
    assert(!isValidPin(-1));
    assert(!isValidPin(63));
    assert(!isValidPin(184));
    assert(isValidPin(0) && isValidPin(8) && isValidPin(183));
}

void testLevelLowElanPin8FullCycle() {
    FakeAmdFch hw;
    hw.reset();
    hw.regs[kMasterRegPinIndex] = 0x0000A800U;
    hw.regs[8] = 0x08152B00U; // BIOS config: Level, ActiveLow, IntEn=1, Mask=0, WakeS0i3=1, PullUp=1
    hw.regs[19] = 0x00112800U; // Untouched firmware pin (PIN_STS=1 High)

    ControllerCore core;
    core.init({&FakeAmdFch::read32, &FakeAmdFch::write32, &hw});

    int dummyOwner = 1, dummyAction = 2, dummyRef = 3;
    assert(core.setInterruptTypeForPin(8, kIrqTypeLevelLow));
    assert(!core.setInterruptTypeForPin(63, kIrqTypeLevelLow));
    assert(!core.setInterruptTypeForPin(8, 5)); // invalid type

    bool firstClient = false;
    assert(core.registerPin(8, &dummyOwner, &dummyAction, &dummyRef, &firstClient));
    assert(firstClient);
    // Pin 8 remains masked, preserves WakeS0i3 (bit 13) + PullUp (bit 20) + LevelLow (0x300)
    assert((hw.regs[8] & kBitInterruptMask) == 0);
    assert((hw.regs[8] & 0x08152F00U) == 0x08152B00U);
    assert(hw.regs[kMasterRegPinIndex] == 0x0000A800U);

    // Enable pin 8 (with initial EOI)
    assert(core.enablePin(8, true));
    assert(hw.eoiCount == 1);
    assert(hw.regs[kMasterRegPinIndex] == 0x0000A800U); // Master bits untouched!
    assert((hw.regs[8] & (kBitInterruptEnable | kBitInterruptMask)) == (kBitInterruptEnable | kBitInterruptMask));

    // Finger touches ELAN2310 -> pulls pin 8 LOW
    hw.pinLow[8] = true;
    hw.syncHardware();
    assert((hw.regs[8] & kBitInterruptSts) != 0);

    // Primary hardware ISR runs
    IrqOutcome out = core.handleIrq();
    assert(out.handledAny && !out.strayFound && !out.tripStorm);
    assert(out.dispatchCount == 1 && out.items[0].pin == 8);
    assert(out.items[0].owner == &dummyOwner && out.items[0].action == &dummyAction);
    assert(hw.eoiCount == 2);
    // CRITICAL: Level pin 8 MUST be masked (BIT 12 = 0) while preserving LevelLow + IntEnable + WakeS0i3!
    assert((hw.regs[8] & kBitInterruptMask) == 0);
    assert((hw.regs[8] & kTrigAndPolarityMask) == (kBitLevelTrig | kActiveLevelLow));
    assert((hw.regs[8] & kBitInterruptEnable) != 0);
    assert((hw.regs[8] & (1U << 13)) != 0); // WAKE_CNTRL_S0I3 preserved!

    // Simulate IOInterruptEventSource::interruptOccurred calling disablePin(8) synchronously
    assert(core.disablePin(8));
    assert((hw.regs[8] & kBitInterruptMask) == 0);
    assert((hw.regs[8] & kTrigAndPolarityMask) == (kBitLevelTrig | kActiveLevelLow));

    // WorkLoop reads ELAN I2C packet -> ELAN releases pin 8 HIGH
    hw.pinLow[8] = false;
    hw.syncHardware();
    // Stale INTERRUPT_STS was still latched from before I2C read; enablePin must clear it cleanly!
    assert((hw.regs[8] & kBitInterruptSts) != 0);
    assert(core.enablePin(8, false));
    assert((hw.regs[8] & kBitInterruptSts) == 0);
    assert((hw.regs[8] & (kBitInterruptEnable | kBitInterruptMask)) == (kBitInterruptEnable | kBitInterruptMask));

    // Now test back-to-back queued frame: pin 8 stays LOW when enablePin runs -> status MUST stay asserted!
    hw.pinLow[8] = true;
    hw.syncHardware();
    IrqOutcome out2 = core.handleIrq();
    assert(out2.dispatchCount == 1);
    assert(core.disablePin(8));
    // Pin still low (2nd packet queued in ELAN FIFO)
    assert(core.enablePin(8, false));
    assert((hw.regs[8] & kBitInterruptSts) != 0);
    assert((hw.regs[8] & kBitInterruptMask) != 0);
    IrqOutcome out3 = core.handleIrq();
    assert(out3.dispatchCount == 1);

    // Untouched firmware pin 19 never modified
    assert(hw.regs[19] == 0x00112800U);

    // Unregister restores masked BIOS config
    bool lastClient = false;
    assert(core.unregisterPin(8, &lastClient));
    assert(lastClient);
    assert((hw.regs[8] & kBitInterruptMask) == 0);
}

void testEdgeTriggeredPinPreservesStatusOnMask() {
    FakeAmdFch hw;
    hw.reset();
    hw.regs[12] = 0x00100055U; // includes debounce bits [7:0] = 0x55

    ControllerCore core;
    core.init({&FakeAmdFch::read32, &FakeAmdFch::write32, &hw});

    int owner = 1, action = 2;
    assert(core.setInterruptTypeForPin(12, kIrqTypeEdgeFalling));
    assert(core.registerPin(12, &owner, &action, nullptr, nullptr));
    assert((hw.regs[12] & 0xFFU) == 0x55U); // debounce preserved!
    assert((hw.regs[12] & kTrigAndPolarityMask) == kActiveLevelLow);

    assert(core.enablePin(12, true));
    hw.triggerEdge(12);
    IrqOutcome out = core.handleIrq();
    assert(out.dispatchCount == 1 && out.items[0].pin == 12);
    // Edge pin stays unmasked and status cleared
    assert((hw.regs[12] & kBitInterruptMask) != 0);
    assert((hw.regs[12] & kBitInterruptSts) == 0);

    // Disable pin, trigger edge while masked, re-enable -> edge status MUST NOT be wiped!
    assert(core.disablePin(12));
    assert((hw.regs[12] & 0xFFU) == 0x55U);
    hw.triggerEdge(12);
    assert((hw.regs[12] & kBitInterruptSts) != 0);
    assert(core.enablePin(12, false));
    assert((hw.regs[12] & kBitInterruptSts) != 0);
}

void testStrayPinAndStormCircuitBreaker() {
    FakeAmdFch hw;
    hw.reset();
    // Stray unregistered pin 19 arrives with BIT(12)=1 and INTERRUPT_STS=1 + WakeS0i3=1
    hw.regs[19] = 0x10113B00U;
    // Masked unregistered pin 20 has BIT(28)=1 but BIT(12)=0 -> must NOT be touched!
    hw.regs[20] = 0x10112B00U;

    ControllerCore core;
    core.init({&FakeAmdFch::read32, &FakeAmdFch::write32, &hw});

    IrqOutcome out = core.handleIrq();
    assert(!out.handledAny && out.strayFound && !out.tripStorm);
    assert((hw.regs[19] & kBitInterruptMask) == 0);
    assert((hw.regs[19] & kBitInterruptSts) == 0);
    assert((hw.regs[19] & (1U << 13)) != 0); // WakeS0i3 preserved
    assert(hw.regs[20] == 0x10112B00U);      // Masked pin completely untouched
    assert(core.telemetry().spuriousCount == 1);
    assert(core.telemetry().lastSpuriousPin == 19);

    // Now test empty IRQ storm breaker (500 consecutive empty IRQs)
    for (uint32_t i = 0; i < kStormEmptyThreshold - 1; ++i) {
        IrqOutcome e = core.handleIrq();
        assert(!e.tripStorm);
    }
    IrqOutcome trip = core.handleIrq();
    assert(trip.tripStorm);
    assert(core.telemetry().stormTripped);

    // Once tripped, enablePin must refuse!
    int owner = 1, action = 2;
    assert(core.setInterruptTypeForPin(8, kIrqTypeLevelLow));
    assert(core.registerPin(8, &owner, &action, nullptr, nullptr));
    assert(!core.enablePin(8, false));
}

void testBoundedReadbackNeverHangsAndPmSuspendResume() {
    FakeAmdFch hw;
    hw.reset();
    hw.regs[8] = 0x08152B00U;
    hw.regs[25] = 0x00112B00U; // unregistered firmware pin

    ControllerCore core;
    core.init({&FakeAmdFch::read32, &FakeAmdFch::write32, &hw});

    int owner = 1, action = 2;
    assert(core.setInterruptTypeForPin(8, kIrqTypeLevelLow));
    assert(core.registerPin(8, &owner, &action, nullptr, nullptr));

    // Simulate unlatchable register: must terminate in 64 reads and record timeout, never hang!
    hw.forceUnlatchEnable = true;
    assert(core.enablePin(8, false));
    assert(core.telemetry().enableReadbackTimeouts == 1);

    // Normal enable -> suspend -> firmware clobbers pin 8 -> resume restores pin 8 only!
    hw.forceUnlatchEnable = false;
    assert(core.enablePin(8, false));
    assert((hw.regs[8] & kBitInterruptMask) != 0);

    core.suspendRegisteredPins();
    assert((hw.regs[8] & kBitInterruptMask) == 0);
    assert(hw.regs[25] == 0x00112B00U); // untouched!

    hw.regs[8] = 0x00000000U; // simulate S3/S4 reset loss on pin 8
    hw.regs[25] = 0x0011AB00U; // firmware changed pin 25 on resume -> must NOT overwrite!
    const uint32_t eoiBefore = hw.eoiCount;
    core.resumeRegisteredPins();
    assert((hw.regs[8] & (kBitInterruptEnable | kBitInterruptMask | kTrigAndPolarityMask)) ==
           (kBitInterruptEnable | kBitInterruptMask | kBitLevelTrig | kActiveLevelLow));
    assert(hw.regs[25] == 0x0011AB00U);
    assert(hw.eoiCount == eoiBefore + 1);
}

} // namespace

int main() {
    testInitTouchesZeroHardwareRegs();
    testLevelLowElanPin8FullCycle();
    testEdgeTriggeredPinPreservesStatusOnMask();
    testStrayPinAndStormCircuitBreaker();
    testBoundedReadbackNeverHangsAndPmSuspendResume();
    printf("PASS: all 5 AMD FCH GPIO hardware state-machine test suites passed.\n");
    return 0;
}
