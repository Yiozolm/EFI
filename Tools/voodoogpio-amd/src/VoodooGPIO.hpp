#pragma once

#include <IOKit/IOService.h>
#include <IOKit/IOWorkLoop.h>

#ifndef EXPORT
#define EXPORT __attribute__((visibility("default")))
#endif

// Exact ABI-compatible base class for VoodooI2C 2.9.1:
// - Exports VoodooGPIO::metaClass (__ZN10VoodooGPIO9metaClassE)
// - Overrides IOService::getWorkLoop() const (+0x688)
// - Adds setInterruptTypeForPin(int, int) at exact vtable slot +0x850
class EXPORT VoodooGPIO : public IOService {
    OSDeclareDefaultStructors(VoodooGPIO)

public:
    IOWorkLoop *getWorkLoop() const override;

    // First and only new virtual method on VoodooGPIO -> vtable slot +0x850.
    virtual IOReturn setInterruptTypeForPin(int pin, int type);

protected:
    IOWorkLoop *workLoop_ {nullptr};
};
