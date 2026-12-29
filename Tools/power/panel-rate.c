/*
 * panel-rate: query or switch the built-in display's refresh rate (e.g. 120 Hz <-> 60 Hz)
 * without changing logical or pixel resolution.
 *
 * Adapted from UniXNU-xiaomipad8pro's piano-panel-rate.c (CoreGraphics mode selection).
 *
 * Build on macOS:
 *   clang -O2 -Wall -Wextra -o panel-rate Tools/power/panel-rate.c \
 *     -framework CoreFoundation -framework CoreGraphics
 *
 * Usage:
 *   panel-rate status
 *   panel-rate current
 *   panel-rate set <hz> [--permanent]
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static CGDirectDisplayID find_builtin_display(void)
{
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, ids, &count) != kCGErrorSuccess || count == 0) {
        return 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        if (CGDisplayIsBuiltin(ids[i])) {
            return ids[i];
        }
    }
    /* Fallback to main display if driver does not mark Built-In flag. */
    return CGMainDisplayID();
}

static bool rate_matches(double actual, double target)
{
    return fabs(actual - target) < 1.0;
}

static CFArrayRef copy_all_modes(CGDirectDisplayID display)
{
    const void *key = kCGDisplayShowDuplicateLowResolutionModes;
    const void *val = kCFBooleanTrue;
    CFDictionaryRef opts = CFDictionaryCreate(
        NULL, &key, &val, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!opts) {
        return NULL;
    }
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, opts);
    CFRelease(opts);
    return modes;
}

static int cmd_status(CGDirectDisplayID display, bool rate_only)
{
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(display);
    if (!cur) {
        fprintf(stderr, "panel-rate: failed to query current display mode\n");
        return 1;
    }
    size_t w = CGDisplayModeGetWidth(cur);
    size_t h = CGDisplayModeGetHeight(cur);
    size_t pw = CGDisplayModeGetPixelWidth(cur);
    size_t ph = CGDisplayModeGetPixelHeight(cur);
    double hz = CGDisplayModeGetRefreshRate(cur);

    if (rate_only) {
        printf("%.0f\n", hz);
        CGDisplayModeRelease(cur);
        return 0;
    }

    printf("display=0x%x builtin=%s logical=%zux%zu pixel=%zux%zu refresh=%.2fHz\n",
           display, CGDisplayIsBuiltin(display) ? "yes" : "no", w, h, pw, ph, hz);

    CFArrayRef modes = copy_all_modes(display);
    if (modes) {
        printf("available_rates_same_resolution:");
        double seen[32];
        int nseen = 0;
        CFIndex n = CFArrayGetCount(modes);
        for (CFIndex i = 0; i < n; ++i) {
            CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
            if (CGDisplayModeGetWidth(m) != w || CGDisplayModeGetHeight(m) != h ||
                CGDisplayModeGetPixelWidth(m) != pw || CGDisplayModeGetPixelHeight(m) != ph) {
                continue;
            }
            double r = CGDisplayModeGetRefreshRate(m);
            bool dup = false;
            for (int j = 0; j < nseen; ++j) {
                if (rate_matches(seen[j], r)) {
                    dup = true;
                    break;
                }
            }
            if (!dup && nseen < 32) {
                seen[nseen++] = r;
                printf(" %.2fHz", r);
            }
        }
        if (nseen == 0) {
            printf(" (none reported)");
        }
        printf("\n");
        CFRelease(modes);
    }

    CGDisplayModeRelease(cur);
    return 0;
}

static int cmd_set(CGDirectDisplayID display, double target_hz, bool permanent)
{
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(display);
    if (!cur) {
        fprintf(stderr, "panel-rate: failed to query current display mode\n");
        return 1;
    }
    double cur_hz = CGDisplayModeGetRefreshRate(cur);
    if (rate_matches(cur_hz, target_hz)) {
        printf("panel-rate: already at %.2f Hz\n", cur_hz);
        CGDisplayModeRelease(cur);
        return 0;
    }

    size_t w = CGDisplayModeGetWidth(cur);
    size_t h = CGDisplayModeGetHeight(cur);
    size_t pw = CGDisplayModeGetPixelWidth(cur);
    size_t ph = CGDisplayModeGetPixelHeight(cur);
    CGDisplayModeRelease(cur);

    CFArrayRef modes = copy_all_modes(display);
    if (!modes) {
        fprintf(stderr, "panel-rate: failed to enumerate display modes\n");
        return 1;
    }

    CGDisplayModeRef match = NULL;
    CFIndex n = CFArrayGetCount(modes);
    for (CFIndex i = 0; i < n; ++i) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (CGDisplayModeGetWidth(m) != w || CGDisplayModeGetHeight(m) != h ||
            CGDisplayModeGetPixelWidth(m) != pw || CGDisplayModeGetPixelHeight(m) != ph) {
            continue;
        }
        if (rate_matches(CGDisplayModeGetRefreshRate(m), target_hz)) {
            match = m;
            break;
        }
    }

    if (!match) {
        fprintf(stderr, "panel-rate: no %.0f Hz mode matching %zux%zu (pixel %zux%zu); leaving display at %.2f Hz\n",
                target_hz, w, h, pw, ph, cur_hz);
        CFRelease(modes);
        return 2;
    }

    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err != kCGErrorSuccess) {
        fprintf(stderr, "panel-rate: CGBeginDisplayConfiguration failed (%d)\n", err);
        CFRelease(modes);
        return 1;
    }

    err = CGConfigureDisplayWithDisplayMode(cfg, display, match, NULL);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(cfg);
        fprintf(stderr, "panel-rate: CGConfigureDisplayWithDisplayMode failed (%d)\n", err);
        CFRelease(modes);
        return 1;
    }

    CGConfigureOption opt = permanent ? kCGConfigurePermanently : kCGConfigureForSession;
    err = CGCompleteDisplayConfiguration(cfg, opt);
    double actual_hz = CGDisplayModeGetRefreshRate(match);
    CFRelease(modes);

    if (err != kCGErrorSuccess) {
        fprintf(stderr, "panel-rate: CGCompleteDisplayConfiguration failed (%d)\n", err);
        return 1;
    }
    printf("panel-rate: switched %.2f Hz -> %.2f Hz (%s)\n",
           cur_hz, actual_hz, permanent ? "permanent" : "session");
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: panel-rate status | current | set <hz> [--permanent]\n");
        return 2;
    }

    CGDirectDisplayID display = find_builtin_display();
    if (display == 0) {
        fprintf(stderr, "panel-rate: no online display found\n");
        return 1;
    }

    if (strcmp(argv[1], "status") == 0) {
        return cmd_status(display, false);
    }
    if (strcmp(argv[1], "current") == 0) {
        return cmd_status(display, true);
    }
    if (strcmp(argv[1], "set") == 0 && argc >= 3) {
        char *end = NULL;
        double hz = strtod(argv[2], &end);
        if (!end || *end != '\0' || hz < 24.0 || hz > 240.0) {
            fprintf(stderr, "panel-rate: invalid refresh rate '%s'\n", argv[2]);
            return 2;
        }
        bool permanent = (argc >= 4 && strcmp(argv[3], "--permanent") == 0);
        return cmd_set(display, hz, permanent);
    }

    fprintf(stderr, "usage: panel-rate status | current | set <hz> [--permanent]\n");
    return 2;
}
