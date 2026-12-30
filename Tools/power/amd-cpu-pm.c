/*
 * amd-cpu-pm.c — minimal IOKit CLI for AMDRyzenCPUPowerManagement.kext (3.40.0+).
 *
 * Exits 3 cleanly when AMDRyzenCPUPowerManagement is not loaded, so scripts can
 * call it safely before or after installing the kext.
 *
 * Usage:
 *   redmibook-amd-cpu-pm status        # print pkg power, Tctl, CC6, CPPC/EPP, caps
 *   redmibook-amd-cpu-pm c6 <0|1>      # enable/disable AMD CC6 deep idle (root)
 *   redmibook-amd-cpu-pm epp <0..255>  # engage CPPC autonomous mode + EPP (root)
 *   redmibook-amd-cpu-pm cppc <0|1>    # toggle CPPC autonomous mode (root)
 */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int open_amd_pm(io_connect_t *out_conn)
{
    io_service_t svc = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching("AMDRyzenCPUPowerManagement"));
    if (!svc) return 3;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, out_conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "amd-cpu-pm: IOServiceOpen failed (0x%08x)\n", kr);
        return 1;
    }
    return 0;
}

static int cmd_status(io_connect_t conn)
{
    uint64_t c6[6] = {0};
    uint32_t c6_cnt = 6;
    kern_return_t kr_c6 = IOConnectCallScalarMethod(conn, 34, NULL, 0, c6, &c6_cnt);

    uint64_t cppc[2] = {0};
    uint32_t cppc_cnt = 2;
    kern_return_t kr_cppc = IOConnectCallScalarMethod(conn, 23, NULL, 0, cppc, &cppc_cnt);

    uint64_t caps[5] = {0};
    uint32_t caps_cnt = 5;
    kern_return_t kr_caps = IOConnectCallScalarMethod(conn, 62, NULL, 0, caps, &caps_cnt);

    uint64_t ncores = 0;
    uint32_t ncores_cnt = 1;
    float telemetry[70];
    size_t tsz = sizeof(telemetry);
    kern_return_t kr_tel = IOConnectCallMethod(
        conn, 4, NULL, 0, NULL, 0, &ncores, &ncores_cnt, telemetry, &tsz);

    if (kr_tel == KERN_SUCCESS && tsz >= 2 * sizeof(float)) {
        printf("pkg_power_w=%.2f pkg_temp_c=%.1f cores=%llu",
               telemetry[0], telemetry[1], (unsigned long long)ncores);
    } else {
        printf("pkg_power_w=? pkg_temp_c=?");
    }
    if (kr_c6 == KERN_SUCCESS && c6_cnt >= 6) {
        printf(" cc6_on=%llu cc6_supported=%llu cc6_forbidden=%llu cstate_io=0x%llx",
               (unsigned long long)c6[2], (unsigned long long)c6[4],
               (unsigned long long)c6[5], (unsigned long long)c6[3]);
    }
    if (kr_cppc == KERN_SUCCESS && cppc_cnt >= 2) {
        printf(" cppc_active=%llu epp=%llu",
               (unsigned long long)cppc[0], (unsigned long long)cppc[1]);
    }
    if (kr_caps == KERN_SUCCESS && caps_cnt >= 1) {
        printf(" caps=0x%llx", (unsigned long long)caps[0]);
    }
    printf("\n");
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s status | c6 <0|1> | epp <0..255> | cppc <0|1>\n", argv[0]);
        return 2;
    }

    io_connect_t conn = IO_OBJECT_NULL;
    int rc = open_amd_pm(&conn);
    if (rc != 0) return rc;

    if (strcmp(argv[1], "status") == 0) {
        rc = cmd_status(conn);
    } else if (strcmp(argv[1], "c6") == 0 && argc >= 3) {
        uint64_t val = (uint64_t)strtoull(argv[2], NULL, 0);
        if (val > 1) { fprintf(stderr, "amd-cpu-pm: c6 expects 0 or 1\n"); rc = 2; }
        else {
            kern_return_t kr = IOConnectCallScalarMethod(conn, 61, &val, 1, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "amd-cpu-pm: setC6Idle(%llu) failed (0x%08x)\n", (unsigned long long)val, kr);
                rc = 1;
            } else {
                printf("cc6=%llu\n", (unsigned long long)val);
                rc = 0;
            }
        }
    } else if (strcmp(argv[1], "epp") == 0 && argc >= 3) {
        uint64_t val = (uint64_t)strtoull(argv[2], NULL, 0);
        if (val > 255) { fprintf(stderr, "amd-cpu-pm: epp expects 0..255\n"); rc = 2; }
        else {
            kern_return_t kr = IOConnectCallScalarMethod(conn, 25, &val, 1, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "amd-cpu-pm: setEPP(%llu) failed (0x%08x)\n", (unsigned long long)val, kr);
                rc = 1;
            } else {
                printf("epp=%llu\n", (unsigned long long)val);
                rc = 0;
            }
        }
    } else if (strcmp(argv[1], "cppc") == 0 && argc >= 3) {
        uint64_t val = (uint64_t)strtoull(argv[2], NULL, 0);
        if (val > 1) { fprintf(stderr, "amd-cpu-pm: cppc expects 0 or 1\n"); rc = 2; }
        else {
            kern_return_t kr = IOConnectCallScalarMethod(conn, 24, &val, 1, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                fprintf(stderr, "amd-cpu-pm: setCppcMode(%llu) failed (0x%08x)\n", (unsigned long long)val, kr);
                rc = 1;
            } else {
                printf("cppc=%llu\n", (unsigned long long)val);
                rc = 0;
            }
        }
    } else {
        fprintf(stderr, "usage: %s status | c6 <0|1> | epp <0..255> | cppc <0|1>\n", argv[0]);
        rc = 2;
    }

    IOServiceClose(conn);
    return rc;
}
