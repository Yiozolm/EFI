/*
 * amd-cpu-pm.c — minimal IOKit CLI for AMDRyzenCPUPowerManagement.kext (3.40.0+).
 *
 * Exits 3 cleanly when AMDRyzenCPUPowerManagement is not loaded, so scripts can
 * call it safely before or after installing the kext.
 *
 * Usage:
 *   redmibook-amd-cpu-pm status             # print pkg power, Tctl, CC6, CPPC/EPP/limits, caps
 *   redmibook-amd-cpu-pm c6 <0|1>           # enable/disable AMD CC6 deep idle (root)
 *   redmibook-amd-cpu-pm epp <0..255>       # engage CPPC autonomous mode + EPP (root)
 *   redmibook-amd-cpu-pm cppc <0|1>         # toggle CPPC autonomous mode (root)
 *   redmibook-amd-cpu-pm cap <min> <max>    # hold CPPC perf limits (sel 69) until SIGTERM/SIGINT
 */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <ctype.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

static int parse_u64_range(const char *s, uint64_t max_val, uint64_t *out)
{
    if (!s || *s == '\0') return -1;
    if (isspace((unsigned char)*s) || *s == '+' || *s == '-') return -1;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 0);
    if (errno == ERANGE || end == s || *end != '\0') return -1;
    if (v > max_val) return -1;
    *out = (uint64_t)v;
    return 0;
}

static void print_usage(const char *prog)
{
    fprintf(stderr, "usage: %s status | c6 <0|1> | epp <0..255> | cppc <0|1> | cap <min> <max>\n", prog);
}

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

    uint64_t lim[8] = {0};
    uint32_t lim_cnt = 8;
    kern_return_t kr_lim = IOConnectCallScalarMethod(conn, 68, NULL, 0, lim, &lim_cnt);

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
    if (kr_lim == KERN_SUCCESS && lim_cnt >= 7) {
        printf(" cppc_lim=%llu..%llu(hw=%llu..%llu)",
               (unsigned long long)lim[5], (unsigned long long)lim[6],
               (unsigned long long)lim[1], (unsigned long long)lim[4]);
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
        print_usage(argv[0]);
        return 2;
    }

    enum { CMD_STATUS, CMD_C6, CMD_EPP, CMD_CPPC, CMD_CAP } cmd;
    uint64_t in[2] = {0, 0};

    if (strcmp(argv[1], "status") == 0 && argc == 2) {
        cmd = CMD_STATUS;
    } else if (strcmp(argv[1], "c6") == 0 && argc == 3) {
        if (parse_u64_range(argv[2], 1, &in[0]) != 0) {
            fprintf(stderr, "amd-cpu-pm: c6 expects 0 or 1 (got '%s')\n", argv[2]);
            return 2;
        }
        cmd = CMD_C6;
    } else if (strcmp(argv[1], "epp") == 0 && argc == 3) {
        if (parse_u64_range(argv[2], 255, &in[0]) != 0) {
            fprintf(stderr, "amd-cpu-pm: epp expects 0..255 (got '%s')\n", argv[2]);
            return 2;
        }
        cmd = CMD_EPP;
    } else if (strcmp(argv[1], "cppc") == 0 && argc == 3) {
        if (parse_u64_range(argv[2], 1, &in[0]) != 0) {
            fprintf(stderr, "amd-cpu-pm: cppc expects 0 or 1 (got '%s')\n", argv[2]);
            return 2;
        }
        cmd = CMD_CPPC;
    } else if (strcmp(argv[1], "cap") == 0 && argc == 4) {
        if (parse_u64_range(argv[2], 255, &in[0]) != 0 ||
            parse_u64_range(argv[3], 255, &in[1]) != 0 ||
            (in[0] && in[1] && in[0] > in[1])) {
            fprintf(stderr, "amd-cpu-pm: cap expects <min 0..255> <max 0..255> with min <= max\n");
            return 2;
        }
        cmd = CMD_CAP;
    } else {
        print_usage(argv[0]);
        return 2;
    }

    io_connect_t conn = IO_OBJECT_NULL;
    int rc = open_amd_pm(&conn);
    if (rc != 0) return rc;

    switch (cmd) {
    case CMD_STATUS:
        rc = cmd_status(conn);
        break;
    case CMD_C6: {
        kern_return_t kr = IOConnectCallScalarMethod(conn, 61, &in[0], 1, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "amd-cpu-pm: setC6Idle(%llu) failed (0x%08x)\n", (unsigned long long)in[0], kr);
            rc = 1;
        } else {
            printf("cc6=%llu\n", (unsigned long long)in[0]);
            rc = 0;
        }
        break;
    }
    case CMD_EPP: {
        kern_return_t kr = IOConnectCallScalarMethod(conn, 25, &in[0], 1, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "amd-cpu-pm: setEPP(%llu) failed (0x%08x)\n", (unsigned long long)in[0], kr);
            rc = 1;
        } else {
            printf("epp=%llu\n", (unsigned long long)in[0]);
            rc = 0;
        }
        break;
    }
    case CMD_CPPC: {
        kern_return_t kr = IOConnectCallScalarMethod(conn, 24, &in[0], 1, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "amd-cpu-pm: setCppcMode(%llu) failed (0x%08x)\n", (unsigned long long)in[0], kr);
            rc = 1;
        } else {
            printf("cppc=%llu\n", (unsigned long long)in[0]);
            rc = 0;
        }
        break;
    }
    case CMD_CAP: {
        sigset_t mask, oldmask;
        sigemptyset(&mask);
        sigaddset(&mask, SIGTERM);
        sigaddset(&mask, SIGINT);
        sigaddset(&mask, SIGHUP);
        if (sigprocmask(SIG_BLOCK, &mask, &oldmask) != 0) {
            perror("amd-cpu-pm: sigprocmask");
            rc = 1;
            break;
        }
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_sig;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGHUP, &sa, NULL);
        kern_return_t kr = IOConnectCallScalarMethod(conn, 69, in, 2, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr, "amd-cpu-pm: setCppcPerfLimits(%llu, %llu) failed (0x%08x)\n",
                    (unsigned long long)in[0], (unsigned long long)in[1], kr);
            sigprocmask(SIG_SETMASK, &oldmask, NULL);
            rc = 1;
        } else {
            printf("cppc_cap=%llu..%llu\n", (unsigned long long)in[0], (unsigned long long)in[1]);
            fflush(stdout);
            /* Kernel lifts limits automatically on IOServiceClose / process exit */
            while (!g_stop)
                sigsuspend(&oldmask);
            sigprocmask(SIG_SETMASK, &oldmask, NULL);
            rc = 0;
        }
        break;
    }
    }

    IOServiceClose(conn);
    return rc;
}
