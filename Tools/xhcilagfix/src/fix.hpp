#pragma once
#include <Headers/kern_api.hpp>
#include <stdint.h>
#include <stddef.h>

namespace XhciLagFix {

enum class IsoMode : uint8_t {
    Ring0 = 0, // Default: route iso to Ring 0 + zero-polling ISR-timestamped scavenge
    Ring2 = 1, // Fallback (-xhciisoring2): leave iso on Ring 2 + demand-gated poll timer
    Off = 2    // Diagnostic (-xhciisofixoff): route non-iso only, leave iso untouched
};

struct Options {
    IsoMode isoMode {IsoMode::Ring0};
    uint32_t pollPeriodUs {1000};
};

struct Status {
    bool active {false};
    const char *failure {"waiting for AppleUSBXHCI"};
    IsoMode isoMode {IsoMode::Ring0};
    uint32_t pollPeriodUs {1000};
    bool hasIrqEventTime {false};
};

struct Counters {
    uint64_t isoEnqueued {0};
    uint64_t isoEvents {0};
    uint64_t isoScavenged {0};
    uint64_t isoIrqTsHits {0};
    uint64_t isoFallbackTsHits {0};
    uint64_t isoPollTicks {0};
    uint32_t activeIsoRings {0};
};

const char *modeLabel(IsoMode mode);
const char *isoModeName(IsoMode mode);

void configure(const Options &opts);
void install(KernelPatcher &patcher, size_t index, mach_vm_address_t address, size_t size);
Status status();
Counters counters();
void publishStatus();
void publishCounters();

}
