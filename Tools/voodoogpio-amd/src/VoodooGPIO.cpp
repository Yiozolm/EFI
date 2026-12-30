#include "VoodooGPIO.hpp"
#include <mach/kmod.h>

OSDefineMetaClassAndStructors(VoodooGPIO, IOService)

IOWorkLoop *VoodooGPIO::getWorkLoop() const {
    return workLoop_;
}

IOReturn VoodooGPIO::setInterruptTypeForPin(int /*pin*/, int /*type*/) {
    return kIOReturnUnsupported;
}

extern "C" kern_return_t _start(kmod_info_t *, void *);
extern "C" kern_return_t _stop(kmod_info_t *, void *);
KMOD_EXPLICIT_DECL(org.coolstar.VoodooGPIO, "1.2.0", _start, _stop)

extern "C" {
__attribute__((visibility("hidden"))) kmod_start_func_t *_realmain = nullptr;
__attribute__((visibility("hidden"))) kmod_stop_func_t *_antimain = nullptr;
__attribute__((visibility("hidden"))) int _kext_apple_cc = __APPLE_CC__;
}
