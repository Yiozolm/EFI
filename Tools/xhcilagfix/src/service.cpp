#include <Headers/plugin_start.hpp>
#include <IOKit/IOLocks.h>
#include <IOKit/IOService.h>
#include <mach/kmod.h>
#include "fix.hpp"

namespace {
IOSimpleLock *statusLock {nullptr};
IOService *statusService {nullptr};

IOService *acquireStatusService() {
    IOSimpleLock *lock = __atomic_load_n(&statusLock, __ATOMIC_ACQUIRE);
    if (!lock) return nullptr;
    IOSimpleLockLock(lock);
    IOService *svc = statusService;
    if (svc) svc->retain();
    IOSimpleLockUnlock(lock);
    return svc;
}
} // namespace

namespace XhciLagFix {

void publishStatus() {
    IOService *svc = acquireStatusService();
    if (!svc) return;
    const auto s = status();
    svc->setProperty("Version", "0.2.0");
    svc->setProperty("Mode", modeLabel(s.isoMode));
    svc->setProperty("IsoMode", isoModeName(s.isoMode));
    svc->setProperty("Active", s.active);
    svc->setProperty("Failure", s.failure);
    svc->setProperty("PollPeriodUs", s.pollPeriodUs, 32);
    svc->setProperty("IrqTsSource", s.hasIrqEventTime ? "ml_cpu_int_event_time" : "mach_absolute_time");
    svc->release();
}

void publishCounters() {
    IOService *svc = acquireStatusService();
    if (!svc) return;
    const auto c = counters();
    svc->setProperty("IsoEnqueued", c.isoEnqueued, 64);
    svc->setProperty("IsoEvents", c.isoEvents, 64);
    svc->setProperty("IsoScavenged", c.isoScavenged, 64);
    svc->setProperty("IsoIrqTsHits", c.isoIrqTsHits, 64);
    svc->setProperty("IsoFallbackTsHits", c.isoFallbackTsHits, 64);
    svc->setProperty("IsoPollTicks", c.isoPollTicks, 64);
    svc->setProperty("ActiveIsoRings", c.activeIsoRings, 32);
    svc->release();
}

} // namespace XhciLagFix

class EXPORT XHCILagFix : public IOService {
    OSDeclareDefaultStructors(XHCILagFix)
public:
    IOService *probe(IOService *provider, SInt32 *score) override {
        return ADDPR(startSuccess) ? IOService::probe(provider, score) : nullptr;
    }

    bool start(IOService *provider) override {
        if (!IOService::start(provider)) return false;
        IOSimpleLock *lock = __atomic_load_n(&statusLock, __ATOMIC_ACQUIRE);
        if (!lock) {
            IOSimpleLock *fresh = IOSimpleLockAlloc();
            if (!fresh) return false;
            IOSimpleLock *expected = nullptr;
            if (!__atomic_compare_exchange_n(&statusLock, &expected, fresh, false,
                                             __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
                IOSimpleLockFree(fresh);
                lock = expected;
            } else {
                lock = fresh;
            }
        }
        IOSimpleLockLock(lock);
        statusService = this;
        IOSimpleLockUnlock(lock);
        XhciLagFix::publishStatus();
        XhciLagFix::publishCounters();
        registerService();
        return true;
    }

    void stop(IOService *provider) override {
        IOSimpleLock *lock = __atomic_load_n(&statusLock, __ATOMIC_ACQUIRE);
        if (lock) {
            IOSimpleLockLock(lock);
            if (statusService == this) statusService = nullptr;
            IOSimpleLockUnlock(lock);
        }
        IOService::stop(provider);
    }
};

OSDefineMetaClassAndStructors(XHCILagFix, IOService)

extern "C" kern_return_t ADDPR(kern_start)(kmod_info_t *, void *);
extern "C" kern_return_t ADDPR(kern_stop)(kmod_info_t *, void *);
extern "C" kern_return_t _start(kmod_info_t *, void *);
extern "C" kern_return_t _stop(kmod_info_t *, void *);
KMOD_EXPLICIT_DECL(as.local.XHCILagFix, "0.2.0", _start, _stop)

extern "C" {
__attribute__((visibility("hidden"))) kmod_start_func_t *_realmain = ADDPR(kern_start);
__attribute__((visibility("hidden"))) kmod_stop_func_t *_antimain = ADDPR(kern_stop);
__attribute__((visibility("hidden"))) int _kext_apple_cc = __APPLE_CC__;
}
