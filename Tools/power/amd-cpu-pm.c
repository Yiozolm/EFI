/*
 * amd-cpu-pm.c — minimal IOKit CLI for AMDRyzenCPUPowerManagement.kext (3.40.0+).
 *
 * Exits 3 cleanly when AMDRyzenCPUPowerManagement is not loaded, so scripts can
 * call it safely before or after installing the kext.
 *
 * Usage:
 *   redmibook-amd-cpu-pm status             # print pkg power, Tctl, CC6, CPPC/EPP/limits, CPB, caps
 *   redmibook-amd-cpu-pm pmtable [--raw|--nowait]
 *                                           # read SMU PM Table (sel 56/57; decodes Phoenix 0x004C0007)
 *   redmibook-amd-cpu-pm c6 <0|1>           # enable/disable AMD CC6 deep idle (root)
 *   redmibook-amd-cpu-pm epp <0..255>       # engage CPPC autonomous mode + EPP (root)
 *   redmibook-amd-cpu-pm cppc <0|1>         # toggle CPPC autonomous mode (root)
 *   redmibook-amd-cpu-pm cap <min> <max>    # hold CPPC perf limits (sel 69) until SIGTERM/SIGINT
 *   redmibook-amd-cpu-pm cpb [0|1]          # read (sel 11) or toggle (sel 12, root) AMD Core Performance Boost
 *   redmibook-amd-cpu-pm stapm [5000..65000|--nowait]
 *                                           # read live STAPM/Fast/Slow/thermal limits, or set mobile APU
 *                                           # STAPM/Fast/Slow PPT ceiling in mW (sel 41, root)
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

#define STAPM_MIN_MW 5000ULL
#define STAPM_MAX_MW 65000ULL
#define PMTABLE_VER_PHOENIX 0x004C0007U
#define PMTABLE_MIN_SIZE_PHOENIX 0xB00U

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

static int parse_u64_bounds(const char *s, uint64_t min_val, uint64_t max_val, uint64_t *out)
{
    uint64_t v = 0;
    if (parse_u64_range(s, max_val, &v) != 0) return -1;
    if (v < min_val) return -1;
    *out = v;
    return 0;
}

static void print_usage(const char *prog)
{
    fprintf(stderr,
            "usage: %s status | pmtable [--raw|--nowait] | c6 <0|1> | epp <0..255> | "
            "cppc <0|1> | cap <min> <max> | cpb [0|1] | stapm [5000..65000|--nowait]\n",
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

static kern_return_t query_cpb(io_connect_t conn, uint64_t *supported, uint64_t *enabled)
{
    /* Selector 11 (getCPBState) uses a 16-byte structureOutput: [cpb_supported, cpb_enabled]. */
    uint64_t out[2] = {0, 0};
    size_t sz = sizeof(out);
    kern_return_t kr = IOConnectCallStructMethod(conn, 11, NULL, 0, out, &sz);
    if (kr != KERN_SUCCESS) return kr;
    if (sz < sizeof(out)) return kIOReturnUnderrun;
    if (supported) *supported = out[0];
    if (enabled) *enabled = out[1];
    return KERN_SUCCESS;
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

    uint64_t cpb_sup = 0, cpb_on = 0;
    kern_return_t kr_cpb = query_cpb(conn, &cpb_sup, &cpb_on);

    uint64_t pwr[3] = {0, 0, 0};
    uint32_t pwr_cnt = 3;
    kern_return_t kr_pwr = IOConnectCallScalarMethod(conn, 36, NULL, 0, pwr, &pwr_cnt);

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
    if (kr_cpb == KERN_SUCCESS) {
        printf(" cpb_on=%llu cpb_supported=%llu",
               (unsigned long long)cpb_on, (unsigned long long)cpb_sup);
    }
    if (kr_pwr == KERN_SUCCESS && pwr_cnt >= 3 &&
        kr_caps == KERN_SUCCESS && caps_cnt >= 1 && (caps[0] & 0x2ULL)) {
        printf(" stapm_set_mw=%llu", (unsigned long long)pwr[0]);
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

static uint32_t watts_to_mw(float w)
{
    if (!(w > 0.0f)) return 0U;
    double mw = (double)w * 1000.0 + 0.5;
    if (mw >= (double)UINT32_MAX) return UINT32_MAX;
    return (uint32_t)mw;
}

static int read_pmtable_buf(io_connect_t conn, int no_wait,
                            uint8_t **out_buf, size_t *out_got,
                            uint32_t *out_ver, uint32_t *out_size,
                            uint64_t *out_age_ms)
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

    *out_buf = buf;
    *out_got = got;
    *out_ver = ver;
    *out_size = size;
    *out_age_ms = age_ms;
    return 0;
}

static int cmd_pmtable(io_connect_t conn, int raw_mode, int no_wait)
{
    uint8_t *buf = NULL;
    size_t got = 0;
    uint32_t ver = 0, size = 0;
    uint64_t age_ms = 0;
    if (read_pmtable_buf(conn, no_wait, &buf, &got, &ver, &size, &age_ms) != 0)
        return 1;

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
    if (ver != PMTABLE_VER_PHOENIX || got < PMTABLE_MIN_SIZE_PHOENIX) {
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

static int cmd_cpb_get(io_connect_t conn)
{
    uint64_t sup = 0, on = 0;
    kern_return_t kr = query_cpb(conn, &sup, &on);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "amd-cpu-pm: getCPBState (sel 11) failed (0x%08x)\n", kr);
        return 1;
    }
    printf("cpb_on=%llu cpb_supported=%llu\n",
           (unsigned long long)on, (unsigned long long)sup);
    return 0;
}

static int cmd_cpb_set(io_connect_t conn, uint64_t enable)
{
    uint64_t sup = 0, before = 0;
    kern_return_t kr = query_cpb(conn, &sup, &before);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "amd-cpu-pm: getCPBState (sel 11) failed (0x%08x)\n", kr);
        return 1;
    }
    if (!sup) {
        fprintf(stderr, "amd-cpu-pm: CPB control is not supported by this CPU\n");
        return 1;
    }
    kr = IOConnectCallScalarMethod(conn, 12, &enable, 1, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "amd-cpu-pm: setCPBState(%llu) (sel 12) failed (0x%08x)\n",
                (unsigned long long)enable, kr);
        return 1;
    }
    uint64_t after = 0;
    kr = query_cpb(conn, NULL, &after);
    if (kr != KERN_SUCCESS || after != enable) {
        fprintf(stderr, "amd-cpu-pm: CPB readback verification failed (want=%llu got=%llu kr=0x%08x)\n",
                (unsigned long long)enable, (unsigned long long)after, kr);
        return 1;
    }
    printf("cpb_on=%llu\n", (unsigned long long)after);
    return 0;
}

static int cmd_stapm_get(io_connect_t conn, int no_wait)
{
    uint64_t caps[5] = {0};
    uint32_t caps_cnt = 5;
    kern_return_t kr_caps = IOConnectCallScalarMethod(conn, 62, NULL, 0, caps, &caps_cnt);
    unsigned apu_sup = (kr_caps == KERN_SUCCESS && caps_cnt >= 1 && (caps[0] & 0x2ULL)) ? 1U : 0U;

    uint64_t pwr[3] = {0, 0, 0};
    uint32_t pwr_cnt = 3;
    kern_return_t kr_pwr = IOConnectCallScalarMethod(conn, 36, NULL, 0, pwr, &pwr_cnt);
    uint64_t drv_mw = (kr_pwr == KERN_SUCCESS && pwr_cnt >= 3) ? pwr[0] : 0ULL;

    uint8_t *buf = NULL;
    size_t got = 0;
    uint32_t ver = 0, size = 0;
    uint64_t age_ms = 0;
    if (read_pmtable_buf(conn, no_wait, &buf, &got, &ver, &size, &age_ms) != 0)
        return 1;

    if (ver != PMTABLE_VER_PHOENIX || got < PMTABLE_MIN_SIZE_PHOENIX) {
        fprintf(stderr, "amd-cpu-pm: unsupported PM table layout 0x%08x (size=%u)\n", ver, size);
        free(buf);
        return 1;
    }

    uint32_t stapm_lim_mw = watts_to_mw(pm_f32(buf, 0x000));
    uint32_t stapm_cur_mw = watts_to_mw(pm_f32(buf, 0x004));
    uint32_t fast_lim_mw  = watts_to_mw(pm_f32(buf, 0x008));
    uint32_t slow_lim_mw  = watts_to_mw(pm_f32(buf, 0x010));
    float tctl_lim_c      = pm_f32(buf, 0x040);
    float tctl_c          = pm_f32(buf, 0x044);
    float stt_lim_c       = pm_f32(buf, 0x058);
    float stt_apu_c       = pm_f32(buf, 0x05C);

    printf("stapm_lim_mw=%u stapm_cur_mw=%u fast_lim_mw=%u slow_lim_mw=%u "
           "tctl_c=%.1f tctl_lim_c=%.1f stt_apu_c=%.1f stt_lim_c=%.1f "
           "driver_set_mw=%llu stapm_supported=%u age_ms=%llu\n",
           stapm_lim_mw, stapm_cur_mw, fast_lim_mw, slow_lim_mw,
           tctl_c, tctl_lim_c, stt_apu_c, stt_lim_c,
           (unsigned long long)drv_mw, apu_sup, (unsigned long long)age_ms);
    free(buf);
    return 0;
}

static int cmd_stapm_set(io_connect_t conn, uint64_t mw)
{
    uint64_t caps[5] = {0};
    uint32_t caps_cnt = 5;
    kern_return_t kr = IOConnectCallScalarMethod(conn, 62, NULL, 0, caps, &caps_cnt);
    if (kr != KERN_SUCCESS || caps_cnt < 1 || (caps[0] & 0x2ULL) == 0ULL) {
        fprintf(stderr, "amd-cpu-pm: mobile APU STAPM/PPT power limits not supported (caps=0x%llx kr=0x%08x)\n",
                (unsigned long long)(caps_cnt >= 1 ? caps[0] : 0ULL), kr);
        return 1;
    }

    /*
     * AMDRyzenCPUPowerManagement 3.52.1 sel 41 (setPowerLimits) validates all 3 scalar
     * inputs in [1000, 500000] mW; on mobile APU (caps bit 1), it writes args[0] to
     * Phoenix RSMU 0x31 (STAPM), 0x32 (Fast PPT), and 0x33 (Slow PPT) and stores args[0]
     * in driver state readable via sel 36.
     */
    uint64_t args[3] = {mw, mw, mw};
    kr = IOConnectCallScalarMethod(conn, 41, args, 3, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "amd-cpu-pm: setPowerLimits(%llu mW) (sel 41) failed (0x%08x)\n",
                (unsigned long long)mw, kr);
        return 1;
    }

    uint64_t pwr[3] = {0, 0, 0};
    uint32_t pwr_cnt = 3;
    kr = IOConnectCallScalarMethod(conn, 36, NULL, 0, pwr, &pwr_cnt);
    if (kr != KERN_SUCCESS || pwr_cnt < 1 || pwr[0] != mw) {
        fprintf(stderr, "amd-cpu-pm: STAPM readback verification failed (want=%llu got=%llu kr=0x%08x)\n",
                (unsigned long long)mw, (unsigned long long)(pwr_cnt >= 1 ? pwr[0] : 0ULL), kr);
        return 1;
    }

    printf("stapm_mw=%llu fast_mw=%llu slow_mw=%llu\n",
           (unsigned long long)mw, (unsigned long long)mw, (unsigned long long)mw);
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        print_usage(argv[0]);
        return 2;
    }

    enum {
        CMD_STATUS, CMD_PMTABLE, CMD_C6, CMD_EPP, CMD_CPPC, CMD_CAP,
        CMD_CPB_GET, CMD_CPB_SET, CMD_STAPM_GET, CMD_STAPM_SET
    } cmd;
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
    } else if (strcmp(argv[1], "cpb") == 0 && argc == 2) {
        cmd = CMD_CPB_GET;
    } else if (strcmp(argv[1], "cpb") == 0 && argc == 3) {
        if (parse_u64_range(argv[2], 1, &in[0]) != 0) {
            fprintf(stderr, "amd-cpu-pm: cpb expects 0 or 1 (got '%s')\n", argv[2]);
            return 2;
        }
        cmd = CMD_CPB_SET;
    } else if (strcmp(argv[1], "stapm") == 0 && argc == 2) {
        cmd = CMD_STAPM_GET;
    } else if (strcmp(argv[1], "stapm") == 0 && argc == 3 && strcmp(argv[2], "--nowait") == 0) {
        pmt_nowait = 1;
        cmd = CMD_STAPM_GET;
    } else if (strcmp(argv[1], "stapm") == 0 && argc == 3) {
        if (parse_u64_bounds(argv[2], STAPM_MIN_MW, STAPM_MAX_MW, &in[0]) != 0) {
            fprintf(stderr,
                    "amd-cpu-pm: stapm expects <%llu..%llu> mW (e.g. 15000 for 15W, got '%s')\n",
                    (unsigned long long)STAPM_MIN_MW, (unsigned long long)STAPM_MAX_MW, argv[2]);
            return 2;
        }
        cmd = CMD_STAPM_SET;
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
    case CMD_CPB_GET:
        rc = cmd_cpb_get(conn);
        break;
    case CMD_CPB_SET:
        rc = cmd_cpb_set(conn, in[0]);
        break;
    case CMD_STAPM_GET:
        rc = cmd_stapm_get(conn, pmt_nowait);
        break;
    case CMD_STAPM_SET:
        rc = cmd_stapm_set(conn, in[0]);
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
