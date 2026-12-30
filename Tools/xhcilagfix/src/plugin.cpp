#include <Headers/plugin_start.hpp>
#include <pexpert/pexpert.h>
#include "fix.hpp"

namespace XhciLagFix {
static const char *paths[] = {
    "/System/Library/Extensions/IOUSBHostFamily.kext/Contents/PlugIns/AppleUSBXHCI.kext"
};
static KernelPatcher::KextInfo modules[] = {
    {"com.apple.driver.usb.AppleUSBXHCI", paths, 1, {true}}
};
static bool attempted {false};

static Options parseBootOptions() {
    Options opts{};
    int flag = 0;
    if (PE_parse_boot_argn("-xhciisofixoff", &flag, sizeof(flag))) {
        opts.isoMode = IsoMode::Off;
    } else if (PE_parse_boot_argn("-xhciisoring2", &flag, sizeof(flag))) {
        opts.isoMode = IsoMode::Ring2;
    } else {
        opts.isoMode = IsoMode::Ring0;
    }
    uint32_t pollUs = 1000;
    if (PE_parse_boot_argn("xhciisopoll", &pollUs, sizeof(pollUs))) {
        opts.pollPeriodUs = pollUs;
    }
    return opts;
}

static void loaded(void *, KernelPatcher &patcher, size_t id, mach_vm_address_t address, size_t size) {
    if (attempted || modules[0].loadIndex != id) return;
    attempted = true;
    install(patcher, id, address, size);
    publishStatus();
    publishCounters();
    const auto s = status();
    SYSLOG("xhcilagfix", "mode=%s active=%d irqTs=%d pollUs=%u failure=%s",
           isoModeName(s.isoMode), s.active, s.hasIrqEventTime, s.pollPeriodUs, s.failure);
}

static void initialize() {
    configure(parseBootOptions());
    const auto error = lilu.onKextLoad(modules, 1, loaded, nullptr);
    if (error != LiluAPI::Error::NoError) {
        SYSLOG("xhcilagfix", "module callback registration failed: %d", int(error));
    }
}
} // namespace XhciLagFix

static const char *disableArguments[] = {"-xhcilagfixoff", "-xhciallrouteoff"};

PluginConfiguration ADDPR(config) = {
    "XHCILagFix",
    parseModuleVersion("0.2.0"),
    LiluAPI::AllowNormal | LiluAPI::AllowInstallerRecovery,
    disableArguments,
    2,
    nullptr,
    0,
    nullptr,
    0,
    KernelVersion::BigSur,
    static_cast<KernelVersion>(0x7fffffff),
    XhciLagFix::initialize
};
