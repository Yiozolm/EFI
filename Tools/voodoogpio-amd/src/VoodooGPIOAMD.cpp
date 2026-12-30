#include "VoodooGPIOAMD.hpp"

#include <IOKit/IOInterrupts.h>
#include <IOKit/IOLib.h>
#include <IOKit/pwr_mgt/IOPM.h>
#include <pexpert/pexpert.h>
#include <sys/sysctl.h>

OSDefineMetaClassAndStructors(VoodooGPIOAMD, VoodooGPIO)

namespace {

static IOPMPowerState gPowerStates[2] = {
    {kIOPMPowerStateVersion1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    {kIOPMPowerStateVersion1, kIOPMPowerOn, kIOPMPowerOn, kIOPMPowerOn, 0, 0, 0, 0, 0, 0, 0, 0},
};

VoodooGPIOAMD *volatile gActiveController = nullptr;

// Read-only sysctl handlers under debug.vgpio_amd_* (zero timers, zero ISR overhead).
enum SysctlMetric : int {
    kMetricIrqs = 1,
    kMetricDispatched = 2,
    kMetricSpurious = 3,
    kMetricEmpty = 4,
    kMetricReadbackTimeouts = 5,
    kMetricLastSpuriousPin = 6,
    kMetricRegisteredCount = 7,
    kMetricStormTripped = 8,
    kMetricPin8Reg = 9,
    kMetricMasterReg = 10,
    kMetricStatus0 = 11,
};

int sysctlMetricHandler(struct sysctl_oid * /*oidp*/, void *arg1, int /*arg2*/, struct sysctl_req *req) {
    VoodooGPIOAMD *inst = __atomic_load_n(&gActiveController, __ATOMIC_ACQUIRE);
    const int metric = static_cast<int>(reinterpret_cast<intptr_t>(arg1));
    if (!inst) {
        if (metric >= kMetricLastSpuriousPin && metric <= kMetricStatus0) {
            int32_t zero = (metric == kMetricLastSpuriousPin) ? -1 : 0;
            return SYSCTL_OUT(req, &zero, sizeof(zero));
        }
        uint64_t zero64 = 0;
        return SYSCTL_OUT(req, &zero64, sizeof(zero64));
    }

    if (metric == kMetricPin8Reg || metric == kMetricMasterReg || metric == kMetricStatus0) {
        uint32_t off = AmdGpioHw::pinOffset(8);
        if (metric == kMetricMasterReg) off = AmdGpioHw::kWakeIntMasterReg;
        else if (metric == kMetricStatus0) off = AmdGpioHw::kWakeIntStatusReg0;
        uint32_t val = 0;
        inst->readLiveMmio(off, &val);
        return SYSCTL_OUT(req, &val, sizeof(val));
    }

    const AmdGpioHw::Telemetry t = inst->snapshotTelemetry();
    switch (metric) {
        case kMetricIrqs:
            return SYSCTL_OUT(req, &t.irqCount, sizeof(t.irqCount));
        case kMetricDispatched:
            return SYSCTL_OUT(req, &t.dispatchedCount, sizeof(t.dispatchedCount));
        case kMetricSpurious:
            return SYSCTL_OUT(req, &t.spuriousCount, sizeof(t.spuriousCount));
        case kMetricEmpty:
            return SYSCTL_OUT(req, &t.emptyIrqCount, sizeof(t.emptyIrqCount));
        case kMetricReadbackTimeouts:
            return SYSCTL_OUT(req, &t.enableReadbackTimeouts, sizeof(t.enableReadbackTimeouts));
        case kMetricLastSpuriousPin:
            return SYSCTL_OUT(req, &t.lastSpuriousPin, sizeof(t.lastSpuriousPin));
        case kMetricRegisteredCount:
            return SYSCTL_OUT(req, &t.registeredCount, sizeof(t.registeredCount));
        case kMetricStormTripped: {
            int32_t tripped = t.stormTripped ? 1 : 0;
            return SYSCTL_OUT(req, &tripped, sizeof(tripped));
        }
        default:
            return EINVAL;
    }
}

SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_irqs, CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricIrqs)), 0,
            sysctlMetricHandler, "Q", "Total AMD GPIO IRQ 7 hits");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_dispatched, CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricDispatched)), 0,
            sysctlMetricHandler, "Q", "Total AMD GPIO client callbacks dispatched");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_spurious, CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricSpurious)), 0,
            sysctlMetricHandler, "Q", "Unregistered stray GPIO pins masked");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_empty, CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricEmpty)), 0,
            sysctlMetricHandler, "Q", "Empty AMD GPIO IRQ 7 hits");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_readback_timeouts, CTLTYPE_QUAD | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricReadbackTimeouts)), 0,
            sysctlMetricHandler, "Q", "Bounded enable readback timeouts");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_last_spurious_pin, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricLastSpuriousPin)), 0,
            sysctlMetricHandler, "I", "Last stray GPIO pin number (-1 if none)");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_registered, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricRegisteredCount)), 0,
            sysctlMetricHandler, "I", "Registered GPIO interrupt pin count");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_storm_tripped, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricStormTripped)), 0,
            sysctlMetricHandler, "I", "1 if IRQ storm circuit breaker tripped");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_pin8_reg, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricPin8Reg)), 0,
            sysctlMetricHandler, "IU", "Live AMDI0030 GPIO pin 8 MMIO register");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_master_reg, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricMasterReg)), 0,
            sysctlMetricHandler, "IU", "Live AMDI0030 WAKE_INT_MASTER_REG (0xFC)");
SYSCTL_PROC(_debug, OID_AUTO, vgpio_amd_status0, CTLTYPE_INT | CTLFLAG_RD | CTLFLAG_LOCKED,
            reinterpret_cast<void *>(static_cast<intptr_t>(kMetricStatus0)), 0,
            sysctlMetricHandler, "IU", "Live AMDI0030 WAKE_INT_STATUS_REG0 (0x2F8)");

struct sysctl_oid *const gSysctlOids[] = {
    &sysctl__debug_vgpio_amd_irqs,
    &sysctl__debug_vgpio_amd_dispatched,
    &sysctl__debug_vgpio_amd_spurious,
    &sysctl__debug_vgpio_amd_empty,
    &sysctl__debug_vgpio_amd_readback_timeouts,
    &sysctl__debug_vgpio_amd_last_spurious_pin,
    &sysctl__debug_vgpio_amd_registered,
    &sysctl__debug_vgpio_amd_storm_tripped,
    &sysctl__debug_vgpio_amd_pin8_reg,
    &sysctl__debug_vgpio_amd_master_reg,
    &sysctl__debug_vgpio_amd_status0,
};

} // namespace

uint32_t VoodooGPIOAMD::mmioRead32(void *ctx, uint32_t offset) {
    auto *self = static_cast<VoodooGPIOAMD *>(ctx);
    return *reinterpret_cast<volatile uint32_t *>(self->mmioBase_ + offset);
}

void VoodooGPIOAMD::mmioWrite32(void *ctx, uint32_t offset, uint32_t value) {
    auto *self = static_cast<VoodooGPIOAMD *>(ctx);
    *reinterpret_cast<volatile uint32_t *>(self->mmioBase_ + offset) = value;
}

void VoodooGPIOAMD::interruptOccurredStatic(OSObject *target, void * /*refCon*/,
                                            IOService * /*nub*/, int /*source*/) {
    auto *self = OSDynamicCast(VoodooGPIOAMD, target);
    if (self) {
        self->handleHardwareInterrupt();
    }
}

IOService *VoodooGPIOAMD::probe(IOService *provider, SInt32 *score) {
    int disabled = 0;
    if (PE_parse_boot_argn("-vgpioamdoff", &disabled, sizeof(disabled))) {
        IOLog("VoodooGPIOAMD: disabled via -vgpioamdoff boot-arg\n");
        return nullptr;
    }
    return VoodooGPIO::probe(provider, score);
}

bool VoodooGPIOAMD::start(IOService *provider) {
    if (!VoodooGPIO::start(provider)) return false;

    provider_ = provider;
    workLoop_ = IOWorkLoop::workLoop();
    if (!workLoop_) {
        IOLog("VoodooGPIOAMD: failed to allocate IOWorkLoop\n");
        return false;
    }

    irqLock_ = IOSimpleLockAlloc();
    mgmtLock_ = IOLockAlloc();
    if (!irqLock_ || !mgmtLock_) {
        IOLog("VoodooGPIOAMD: failed to allocate locks\n");
        stop(provider);
        return false;
    }

    mmioMap_ = provider->mapDeviceMemoryWithIndex(0);
    if (!mmioMap_) {
        IOLog("VoodooGPIOAMD: failed to map BAR 0 MMIO\n");
        stop(provider);
        return false;
    }

    mmioLength_ = mmioMap_->getLength();
    IOVirtualAddress vaddr = mmioMap_->getVirtualAddress();
    if (!vaddr || mmioLength_ < AmdGpioHw::kMinMmioLength) {
        IOLog("VoodooGPIOAMD: invalid MMIO map (len=0x%llx)\n", static_cast<unsigned long long>(mmioLength_));
        stop(provider);
        return false;
    }
    mmioBase_ = reinterpret_cast<volatile uint8_t *>(vaddr);

    // Initialize hardware state machine WITHOUT modifying any hardware registers.
    AmdGpioHw::MmioOps ops = {&VoodooGPIOAMD::mmioRead32, &VoodooGPIOAMD::mmioWrite32, this};
    core_.init(ops);
    controllerAwake_ = true;
    providerIrqRegistered_ = false;
    __atomic_store_n(&providerIrqEnabled_, false, __ATOMIC_RELEASE);

    uint32_t masterReg = 0;
    uint32_t pin8Reg = 0;
    readLiveMmio(AmdGpioHw::kWakeIntMasterReg, &masterReg);
    readLiveMmio(AmdGpioHw::pinOffset(8), &pin8Reg);

    PMinit();
    provider->joinPMtree(this);
    registerPowerDriver(this, gPowerStates, 2);

    registerSysctls();
    publishPropertiesLockedSnapshot(snapshotTelemetry(), "ready");
    setProperty("InitialMasterReg", masterReg, 32);
    setProperty("InitialPin8Reg", pin8Reg, 32);

    IOLog("VoodooGPIOAMD: 1.2.0 ready (AMDI0030 mmioLen=0x%llx master=0x%08x pin8=0x%08x)\n",
          static_cast<unsigned long long>(mmioLength_), masterReg, pin8Reg);

    registerService();
    return true;
}

void VoodooGPIOAMD::stop(IOService *provider) {
    unregisterSysctls();

    if (mgmtLock_) {
        IOLockLock(mgmtLock_);
        if (providerIrqRegistered_ && provider_) {
            if (__atomic_exchange_n(&providerIrqEnabled_, false, __ATOMIC_ACQ_REL)) {
                provider_->disableInterrupt(0);
            }
            provider_->unregisterInterrupt(0);
            providerIrqRegistered_ = false;
        }
        IOLockUnlock(mgmtLock_);
    }

    // Restore any pins still registered on teardown.
    if (irqLock_ && mmioBase_) {
        IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
        for (int pin = 0; pin < AmdGpioHw::kMaxPins; ++pin) {
            if (core_.isPinRegistered(pin)) {
                core_.unregisterPin(pin, nullptr);
            }
        }
        IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
    }

    PMstop();

    if (mmioMap_) {
        mmioMap_->release();
        mmioMap_ = nullptr;
    }
    mmioBase_ = nullptr;
    mmioLength_ = 0;

    if (workLoop_) {
        workLoop_->release();
        workLoop_ = nullptr;
    }
    if (mgmtLock_) {
        IOLockFree(mgmtLock_);
        mgmtLock_ = nullptr;
    }
    if (irqLock_) {
        IOSimpleLockFree(irqLock_);
        irqLock_ = nullptr;
    }
    provider_ = nullptr;

    VoodooGPIO::stop(provider);
}

IOReturn VoodooGPIOAMD::setInterruptTypeForPin(int pin, int type) {
    if (!irqLock_) return kIOReturnNotReady;
    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const bool ok = core_.setInterruptTypeForPin(pin, type);
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
    return ok ? kIOReturnSuccess : kIOReturnBadArgument;
}

IOReturn VoodooGPIOAMD::getInterruptType(int source, int *interruptType) {
    if (!AmdGpioHw::isValidPin(source) || !interruptType || !provider_) {
        return kIOReturnBadArgument;
    }
    if (irqLock_) {
        IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
        const int pinType = core_.getPinIrqType(source);
        IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
        if (AmdGpioHw::isSupportedIrqType(pinType)) {
            *interruptType = AmdGpioHw::isLevelType(pinType) ? kIOInterruptTypeLevel : kIOInterruptTypeEdge;
            return kIOReturnSuccess;
        }
    }
    // Before setInterruptTypeForPin is called (e.g. during IOInterruptEventSource::init),
    // inherit AMDI0030's own IRQ 7 type (kIOInterruptTypeLevel on Phoenix).
    return provider_->getInterruptType(0, interruptType);
}

IOReturn VoodooGPIOAMD::registerInterrupt(int source, OSObject *target,
                                          IOInterruptAction handler, void *refCon) {
    if (!AmdGpioHw::isValidPin(source) || !target || !handler || !provider_ || !irqLock_ || !mgmtLock_) {
        return kIOReturnBadArgument;
    }

    IOLockLock(mgmtLock_);

    bool firstClient = false;
    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const bool ok = core_.registerPin(source, target, reinterpret_cast<void *>(handler), refCon, &firstClient);
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);

    if (!ok) {
        IOLockUnlock(mgmtLock_);
        return kIOReturnNoResources;
    }

    if (firstClient && !providerIrqRegistered_) {
        IOReturn kr = provider_->registerInterrupt(0, this, &VoodooGPIOAMD::interruptOccurredStatic, nullptr);
        if (kr != kIOReturnSuccess) {
            IOLog("VoodooGPIOAMD: provider registerInterrupt(0) failed: 0x%x\n", kr);
            IOInterruptState istate2 = IOSimpleLockLockDisableInterrupt(irqLock_);
            core_.unregisterPin(source, nullptr);
            IOSimpleLockUnlockEnableInterrupt(irqLock_, istate2);
            IOLockUnlock(mgmtLock_);
            return kr;
        }
        providerIrqRegistered_ = true;
    }

    IOLockUnlock(mgmtLock_);

    const AmdGpioHw::Telemetry t = snapshotTelemetry();
    publishPropertiesLockedSnapshot(t, "registered");
    setProperty("RegisteredPin", static_cast<uint64_t>(source), 32);
    IOLog("VoodooGPIOAMD: registered GPIO IRQ pin %d (type=%d)\n", source, core_.getPinIrqType(source));
    return kIOReturnSuccess;
}

IOReturn VoodooGPIOAMD::unregisterInterrupt(int source) {
    if (!AmdGpioHw::isValidPin(source) || !provider_ || !irqLock_ || !mgmtLock_) {
        return kIOReturnBadArgument;
    }

    IOLockLock(mgmtLock_);

    bool lastClient = false;
    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const bool ok = core_.unregisterPin(source, &lastClient);
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);

    if (!ok) {
        IOLockUnlock(mgmtLock_);
        return kIOReturnBadArgument;
    }

    if (lastClient && providerIrqRegistered_) {
        if (__atomic_exchange_n(&providerIrqEnabled_, false, __ATOMIC_ACQ_REL)) {
            provider_->disableInterrupt(0);
        }
        provider_->unregisterInterrupt(0);
        providerIrqRegistered_ = false;
    }

    IOLockUnlock(mgmtLock_);

    publishPropertiesLockedSnapshot(snapshotTelemetry(), lastClient ? "idle" : "registered");
    IOLog("VoodooGPIOAMD: unregistered GPIO IRQ pin %d\n", source);
    return kIOReturnSuccess;
}

IOReturn VoodooGPIOAMD::enableInterrupt(int source) {
    if (!AmdGpioHw::isValidPin(source) || !provider_ || !irqLock_) {
        return kIOReturnBadArgument;
    }

    // Fast path: once provider IRQ 7 is enabled, hot-path WorkLoop re-enables only touch pin MMIO.
    const bool needProviderEnable = !__atomic_load_n(&providerIrqEnabled_, __ATOMIC_ACQUIRE);

    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const bool ok = core_.enablePin(source, needProviderEnable);
    const bool storm = core_.telemetry().stormTripped;
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);

    if (!ok) {
        return storm ? kIOReturnAborted : kIOReturnBadArgument;
    }

    if (needProviderEnable && mgmtLock_) {
        IOLockLock(mgmtLock_);
        if (providerIrqRegistered_ && !__atomic_load_n(&providerIrqEnabled_, __ATOMIC_ACQUIRE)) {
            IOReturn kr = provider_->enableInterrupt(0);
            if (kr != kIOReturnSuccess) {
                IOLog("VoodooGPIOAMD: provider enableInterrupt(0) failed: 0x%x\n", kr);
                IOLockUnlock(mgmtLock_);
                return kr;
            }
            __atomic_store_n(&providerIrqEnabled_, true, __ATOMIC_RELEASE);
        }
        IOLockUnlock(mgmtLock_);
    }

    return kIOReturnSuccess;
}

IOReturn VoodooGPIOAMD::disableInterrupt(int source) {
    // ISR-safe: called synchronously from IOInterruptEventSource::interruptOccurred on Level IRQs.
    // Masks ONLY BIT(12) on `source`; never disables shared provider IRQ 7 here.
    if (!AmdGpioHw::isValidPin(source) || !irqLock_) {
        return kIOReturnBadArgument;
    }

    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const bool ok = core_.disablePin(source);
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
    return ok ? kIOReturnSuccess : kIOReturnBadArgument;
}

void VoodooGPIOAMD::handleHardwareInterrupt() {
    if (!irqLock_ || !mmioBase_) return;

    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const AmdGpioHw::IrqOutcome out = core_.handleIrq();
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);

    // Dispatch client handlers OUTSIDE irqLock so IOInterruptEventSource can call disableInterrupt().
    for (int i = 0; i < out.dispatchCount; ++i) {
        auto *owner = static_cast<OSObject *>(out.items[i].owner);
        auto action = reinterpret_cast<IOInterruptAction>(out.items[i].action);
        action(owner, out.items[i].refCon, this, out.items[i].pin);
    }

    if (out.tripStorm && provider_) {
        if (__atomic_exchange_n(&providerIrqEnabled_, false, __ATOMIC_ACQ_REL)) {
            provider_->disableInterrupt(0);
        }
    }
}

IOReturn VoodooGPIOAMD::setPowerState(unsigned long powerState, IOService *whatDevice) {
    if (whatDevice != this || !irqLock_) return kIOPMAckImplied;

    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    if (powerState == 0) {
        if (controllerAwake_) {
            controllerAwake_ = false;
            core_.suspendRegisteredPins();
        }
    } else {
        if (!controllerAwake_) {
            controllerAwake_ = true;
            core_.resumeRegisteredPins();
        }
    }
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
    return kIOPMAckImplied;
}

bool VoodooGPIOAMD::readLiveMmio(uint32_t offset, uint32_t *outVal) const {
    if (!outVal || !mmioBase_ || offset + 4U > mmioLength_) return false;
    *outVal = *reinterpret_cast<volatile uint32_t *>(mmioBase_ + offset);
    return true;
}

AmdGpioHw::Telemetry VoodooGPIOAMD::snapshotTelemetry() const {
    if (!irqLock_) return {};
    IOInterruptState istate = IOSimpleLockLockDisableInterrupt(irqLock_);
    const AmdGpioHw::Telemetry copy = core_.telemetry();
    IOSimpleLockUnlockEnableInterrupt(irqLock_, istate);
    return copy;
}

void VoodooGPIOAMD::publishPropertiesLockedSnapshot(const AmdGpioHw::Telemetry &t, const char *state) {
    setProperty("Version", "1.2.0-phoenix-fix");
    setProperty("State", state);
    setProperty("RegisteredPins", static_cast<uint64_t>(t.registeredCount), 32);
    setProperty("StormTripped", t.stormTripped);
}

void VoodooGPIOAMD::registerSysctls() {
    VoodooGPIOAMD *expected = nullptr;
    if (!__atomic_compare_exchange_n(&gActiveController, &expected, this, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        return;
    }
    for (struct sysctl_oid *oid : gSysctlOids) {
        sysctl_register_oid(oid);
    }
    sysctlsRegistered_ = true;
}

void VoodooGPIOAMD::unregisterSysctls() {
    if (!sysctlsRegistered_) return;
    __atomic_store_n(&gActiveController, nullptr, __ATOMIC_RELEASE);
    for (struct sysctl_oid *oid : gSysctlOids) {
        sysctl_unregister_oid(oid);
    }
    sysctlsRegistered_ = false;
}
