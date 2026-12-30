#pragma once

#include "VoodooGPIO.hpp"
#include "amd_gpio_hw.hpp"
#include <IOKit/IOLocks.h>
#include <IOKit/IOMemoryDescriptor.h>

class EXPORT VoodooGPIOAMD : public VoodooGPIO {
    OSDeclareDefaultStructors(VoodooGPIOAMD)

public:
    IOService *probe(IOService *provider, SInt32 *score) override;
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;

    IOReturn registerInterrupt(int source, OSObject *target,
                               IOInterruptAction handler, void *refCon = nullptr) override;
    IOReturn unregisterInterrupt(int source) override;
    IOReturn getInterruptType(int source, int *interruptType) override;
    IOReturn enableInterrupt(int source) override;
    IOReturn disableInterrupt(int source) override;

    IOReturn setPowerState(unsigned long powerState, IOService *whatDevice) override;
    IOReturn setInterruptTypeForPin(int pin, int type) override;

    // Live read-only diagnostic helpers (used by sysctl debug.vgpio_amd_*).
    bool readLiveMmio(uint32_t offset, uint32_t *outVal) const;
    AmdGpioHw::Telemetry snapshotTelemetry() const;

private:
    static uint32_t mmioRead32(void *ctx, uint32_t offset);
    static void mmioWrite32(void *ctx, uint32_t offset, uint32_t value);
    static void interruptOccurredStatic(OSObject *target, void *refCon, IOService *nub, int source);

    void handleHardwareInterrupt();
    void publishPropertiesLockedSnapshot(const AmdGpioHw::Telemetry &t, const char *state);
    void registerSysctls();
    void unregisterSysctls();

    IOService *provider_ {nullptr};
    IOMemoryMap *mmioMap_ {nullptr};
    volatile uint8_t *mmioBase_ {nullptr};
    IOByteCount mmioLength_ {0};

    IOSimpleLock *irqLock_ {nullptr};
    IOLock *mgmtLock_ {nullptr};

    AmdGpioHw::ControllerCore core_ {};
    bool controllerAwake_ {true};
    bool providerIrqRegistered_ {false};
    volatile bool providerIrqEnabled_ {false};
    bool sysctlsRegistered_ {false};
};
