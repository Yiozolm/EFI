/*
 * amd-cpu-pm.c — minimal IOKit CLI for AMDRyzenCPUPowerManagement.kext (3.40.0+).
 *
 * Exits 3 cleanly when AMDRyzenCPUPowerManagement is not loaded, so scripts can
 * call it safely before or after installing the kext.
 *
 * Usage:
 *   redmibook-amd-cpu-pm status             # print pkg power, Tctl, CC6, CPPC/EPP/limits, caps
 *   redmibook-amd-cpu-pm pmtable [--raw|--nowait]
 *                                           # read SMU PM Table (sel 56/57; decodes Phoenix 0x004C0007)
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
    fprintf(stderr,
            "usage: %s status | pmtable [--raw|--nowait] | c6 <0|1> | epp <0..255> | cppc <0|1> | cap <min> <max>\n",
            prog);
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

static float pm_f32(const uint8_t *buf, size_t off)
{
    float v = 0.0f;
    memcpy(&v, buf + off, sizeof(v));
    return v;
}

static uint32_t pm_u32(const uint8_t *buf, size_t off)
{
    uint32_t v = 0;
    memcpy(&v, buf + off, sizeof(v));
    return v;
}

static int cmd_pmtable(io_connect_t conn, int raw_mode, int no_wait)
{
    uint64_t meta[8] = {0};
    uint32_t meta_cnt = 8;
    kern_return_t kr = IOConnectCallScalarMethod(conn, 56, NULL, 0, meta, &meta_cnt);
    if (kr != KERN_SUCCESS || meta_cnt < 7) {
        fprintf(stderr, "amd-cpu-pm: PM table metadata query (sel 56) failed (0x%08x, cnt=%u)\n",
                kr, meta_cnt);
        return 1;
    }

    /* Calling selector 56 refreshes the consumer heartbeat; pollPMTable() captures within ~1 s. */
    if (!no_wait && (!meta[5] || meta[6] > 2000ULL)) {
        usleep(1300000);
        meta_cnt = 8;
        memset(meta, 0, sizeof(meta));
        kr = IOConnectCallScalarMethod(conn, 56, NULL, 0, meta, &meta_cnt);
        if (kr != KERN_SUCCESS || meta_cnt < 7) {
            fprintf(stderr, "amd-cpu-pm: PM table retry (sel 56) failed (0x%08x)\n", kr);
            return 1;
        }
    }

    uint32_t ver = (uint32_t)meta[0];
    uint32_t size = (uint32_t)meta[2];
    uint64_t valid = meta[5];
    uint64_t age_ms = meta[6];

    if (!valid || size == 0 || size > 16384U || (size & 3U) != 0) {
        fprintf(stderr, "amd-cpu-pm: PM table not ready (ver=0x%08x size=%u valid=%llu age_ms=%llu)\n",
                ver, size, (unsigned long long)valid, (unsigned long long)age_ms);
        return 1;
    }

    uint8_t *buf = (uint8_t *)calloc(1, size);
    if (!buf) {
        perror("amd-cpu-pm: calloc");
        return 1;
    }

    size_t got = 0;
    while (got < size) {
        uint64_t in_args[2] = {1ULL, (uint64_t)got};
        size_t chunk = size - got;
        if (chunk > 4096U) chunk = 4096U;
        kr = IOConnectCallMethod(conn, 57, in_args, 2, NULL, 0, NULL, NULL, buf + got, &chunk);
        if (kr != KERN_SUCCESS || chunk == 0) {
            fprintf(stderr, "amd-cpu-pm: PM table read (sel 57, off=%zu) failed (0x%08x, chunk=%zu)\n",
                    got, kr, chunk);
            free(buf);
            return 1;
        }
        got += chunk;
    }

    if (raw_mode) {
        printf("pmtable_ver=0x%08x size=%u age_ms=%llu\n",
               ver, size, (unsigned long long)age_ms);
        for (size_t off = 0; off + 4 <= got; off += 4) {
            uint32_t u = pm_u32(buf, off);
            if (u != 0) {
                printf("  0x%03zx [%3zu] u32=0x%08x f32=%.4f\n",
                       off, off / 4, u, pm_f32(buf, off));
            }
        }
        free(buf);
        return 0;
    }

    /* Fail-closed decoder: only decode offsets verified on Phoenix PM Table 0x004C0007 (0xB00 bytes). */
    if (ver != 0x004C0007U || got < 0xB00U) {
        printf("pmtable_ver=0x%08x size=%u age_ms=%llu unsupported_layout=1\n",
               ver, size, (unsigned long long)age_ms);
        free(buf);
        return 0;
    }

    float stapm_lim = pm_f32(buf, 0x000);
    float stapm_val = pm_f32(buf, 0x004);
    float fast_lim  = pm_f32(buf, 0x008);
    float fast_val  = pm_f32(buf, 0x00C);
    float slow_lim  = pm_f32(buf, 0x010);
    float slow_val  = pm_f32(buf, 0x014);

    float tctl_c    = pm_f32(buf, 0x044);
    float thm_gfx_c = pm_f32(buf, 0x04C);
    float thm_soc_c = pm_f32(buf, 0x054);
    float stt_apu_c = pm_f32(buf, 0x05C);

    float vdd_w     = pm_f32(buf, 0x09C);
    float soc_w     = pm_f32(buf, 0x0A0);
    float sr_w      = pm_f32(buf, 0x0A4);
    float rail_b0_w = pm_f32(buf, 0x0B0);
    float other_w   = pm_f32(buf, 0x0A8) + pm_f32(buf, 0x0AC) + rail_b0_w +
                      pm_f32(buf, 0x0B4) + pm_f32(buf, 0x0B8);
    float socket_w  = pm_f32(buf, 0x0BC);

    float vdd_v     = pm_f32(buf, 0x1B8);
    float vdd_a     = pm_f32(buf, 0x1BC);
    float soc_v     = pm_f32(buf, 0x1C8);
    float soc_a     = pm_f32(buf, 0x1CC);

    float p0_pct    = pm_f32(buf, 0x164);
    float p1_pct    = pm_f32(buf, 0x168);
    float p2_pct    = pm_f32(buf, 0x16C);

    float gfx_v     = pm_f32(buf, 0x358);
    float gfxclk    = pm_f32(buf, 0x364);
    float fclk      = pm_f32(buf, 0x380);
    float fclk_eff  = pm_f32(buf, 0x3BC);
    float uclk      = pm_f32(buf, 0x384);
    float mclk      = pm_f32(buf, 0x388);
    float dcfclk    = pm_f32(buf, 0x3A4);
    float dcf_eff   = pm_f32(buf, 0x3E0);
    float dispclk   = pm_f32(buf, 0x3AC);
    float disp_eff  = pm_f32(buf, 0x3E4);

    float cores_w = 0.0f, core_t_max = 0.0f, c0_sum = 0.0f, c1_sum = 0.0f, cc6_sum = 0.0f, eff_ghz_sum = 0.0f;
    for (int i = 0; i < 8; i++) {
        size_t off = (size_t)i * 4U;
        cores_w     += pm_f32(buf, 0x804U + off);
        float ct     = pm_f32(buf, 0x844U + off);
        if (ct > core_t_max) core_t_max = ct;
        eff_ghz_sum += pm_f32(buf, 0x8C4U + off);
        c0_sum      += pm_f32(buf, 0x8E4U + off);
        c1_sum      += pm_f32(buf, 0x904U + off);
        cc6_sum     += pm_f32(buf, 0x924U + off);
    }
    float vdd_noncore_w = vdd_w - cores_w;

    printf("pmtable_ver=0x%08x size=%u age_ms=%llu\n", ver, size, (unsigned long long)age_ms);
    printf("power: socket=%.2fW vdd=%.2fW(cores=%.2fW noncore=%.2fW %.3fV %.2fA) soc=%.2fW(%.3fV %.2fA) sr=%.2fW other=%.2fW(b0=%.2fW)\n",
           socket_w, vdd_w, cores_w, vdd_noncore_w, vdd_v, vdd_a, soc_w, soc_v, soc_a, sr_w, other_w, rail_b0_w);
    printf("limits: stapm=%.2f/%.1fW fast=%.2f/%.1fW slow=%.2f/%.1fW\n",
           stapm_val, stapm_lim, fast_val, fast_lim, slow_val, slow_lim);
    printf("temp: tctl=%.1fC core_max=%.1fC gfx=%.1fC soc=%.1fC stt_apu=%.1fC\n",
           tctl_c, core_t_max, thm_gfx_c, thm_soc_c, stt_apu_c);
    printf("clocks: gfx=%.0fMHz(%.3fV) fclk=%.0f/%.0fMHz uclk=%.0fMHz mclk=%.0fMHz dcf=%.0f/%.0fMHz disp=%.0f/%.0fMHz mem_pstate=%.1f%%/%.1f%%/%.1f%%\n",
           gfxclk, gfx_v, fclk, fclk_eff, uclk, mclk, dcfclk, dcf_eff, dispclk, disp_eff, p0_pct, p1_pct, p2_pct);
    printf("cores: avg_c0=%.1f%% avg_c1=%.1f%% avg_cc6=%.1f%% avg_eff=%.2fGHz\n",
           c0_sum / 8.0f, c1_sum / 8.0f, cc6_sum / 8.0f, eff_ghz_sum / 8.0f);

    free(buf);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        print_usage(argv[0]);
        return 2;
    }

    enum { CMD_STATUS, CMD_PMTABLE, CMD_C6, CMD_EPP, CMD_CPPC, CMD_CAP } cmd;
    uint64_t in[2] = {0, 0};
    int pmt_raw = 0;
    int pmt_nowait = 0;

    if (strcmp(argv[1], "status") == 0 && argc == 2) {
        cmd = CMD_STATUS;
    } else if (strcmp(argv[1], "pmtable") == 0 && argc <= 4) {
        cmd = CMD_PMTABLE;
        for (int i = 2; i < argc; i++) {
            if (strcmp(argv[i], "--raw") == 0) {
                pmt_raw = 1;
            } else if (strcmp(argv[i], "--nowait") == 0) {
                pmt_nowait = 1;
            } else {
                fprintf(stderr, "amd-cpu-pm: unknown pmtable option '%s'\n", argv[i]);
                return 2;
            }
        }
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
    case CMD_PMTABLE:
        rc = cmd_pmtable(conn, pmt_raw, pmt_nowait);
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
