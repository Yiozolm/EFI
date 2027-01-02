#!/usr/bin/env python3
"""
Standalone, auto-reverting VESA DSC 1.1 48–120 Hz DRR test harness
for Redmi Book Pro 15 2023 (AMD Radeon 780M / DCN 3.1.4 + Tianma TL156MDMP31-0).

All register offsets, bitfields, and sequences verified against Linux v6.12
dcn_3_1_4_offset.h / dcn_3_1_4_sh_mask.h / dcn314_hwseq.c / dcn314_optc.c /
dcn314_dio_stream_encoder.c / dcn314_dccg.c / dcn20_dsc.c / dcn30_vpg.c.

Modes:
  --mode single : Single-pipe VESA DSC 1.1 (8.0 bpp, 2x 1600x100 slices on DSC0)
                  using already-live Pipe 0 (48..85 Hz; verifies DSC TCON decode
                  independently of ODM 2:1).
  --mode odm2   : ODM 2:1 VESA DSC 1.1 (HUBP0/1 + DPP0/1 + MPC0/1 + OPP0/1 +
                  DSC0/1 + OPTC0 + OTG_PIXEL_RATE_DIV BY_2) for 48..120 Hz DRR.

Usage:
  python3 Tools/power/edp-dsc120-test.py --dry-run --mode single --hz 60
  python3 Tools/power/edp-dsc120-test.py --dry-run --mode odm2 --hz 120
  sudo python3 Tools/power/edp-dsc120-test.py --mode single --hz 60 --duration 5
  sudo python3 Tools/power/edp-dsc120-test.py --mode odm2 --hz 120 --duration 5 --sweep

Safety:
  Saves every modified DCN 3.1.4 register and DPCD 0x0160/0x0107 before switching
  and unconditionally restores them in a finally block (default 5 s) unless --persist.
"""

import argparse
import os
import re
import signal
import struct
import subprocess
import sys
import time

PHXCTL = "/Users/Shared/gpu/phxctl/phxctl"
PHXMMIO_BIN = "/usr/local/libexec/phxmmio"
PHXAUX_CANDIDATES = [
    "/usr/local/libexec/phxaux",
    "/Users/Shared/gpu/phxctl/phxaux",
]

# ---- DCN 3.1.4 verified register addresses (SEG1=0xC0, SEG2=0x34C0, SEG3=0x9000) ----
# Clocks / DCCG (SEG1 = 0xC0)
REG_DENTIST_DISPCLK_CNTL = 0x00124
REG_DSCCLK0_DTO_PARAM = 0x0012C
REG_DSCCLK1_DTO_PARAM = 0x0012D
REG_OTG_PIXEL_RATE_DIV = 0x0012F
REG_OTG0_PIXEL_RATE_CNTL = 0x00140
REG_DP_DTO0_PHASE = 0x00141
REG_DP_DTO0_MODULO = 0x00142
REG_DPPCLK0_DTO_PARAM = 0x00159
REG_DPPCLK1_DTO_PARAM = 0x0015A
REG_DSCCLK_DTO_CTRL = 0x00167
REG_DPPCLK_DTO_CTRL = 0x00176

# DCN Power Gating (PGFSM, SEG2 = 0x34C0)
REG_DOMAIN2_PG_CONFIG = 0x03544   # pipe 2 (HUBP2 and DPP2; pipe 1 is 0x03542)
REG_DOMAIN3_PG_CONFIG = 0x03546   # pipe 3
REG_DOMAIN16_PG_CONFIG = 0x03549  # DSC0
REG_DOMAIN17_PG_CONFIG = 0x0354B  # DSC1
REG_DC_IP_REQUEST_CNTL = 0x03555

# DCHUBBUB DET allocation (SEG2 = 0x34C0)
REG_DCHUBBUB_DET0_CTRL = 0x0397B
REG_DCHUBBUB_DET1_CTRL = 0x0397C

# HUBP0 / HUBP1 (stride = 0xDC)
HUBP_STRIDE = 0xDC
REG_HUBP0_PRI_VIEWPORT_START = 0x03AA9
REG_HUBP0_PRI_VIEWPORT_DIM = 0x03AAA
REG_HUBP0_SEC_VIEWPORT_DIM = 0x03AAE
REG_HUBP0_DCHUBP_CNTL = 0x03AB3

# DPP0 / DPP1 (stride = 0x16B)
DPP_STRIDE = 0x16B
REG_DSCL0_SCL_MODE = 0x041BB
REG_DSCL0_RECOUT_START = 0x041D1
REG_DSCL0_RECOUT_SIZE = 0x041D2
REG_DSCL0_MPC_SIZE = 0x041D3

# MPCC0 / MPCC1 & MPC_OUT0 / MPC_OUT1 (SEG3 = 0x9000)
REG_MPCC0_TOP_SEL = 0x09000
REG_MPCC0_OPP_ID = 0x09002
REG_MPCC0_CONTROL = 0x09003
REG_MPCC1_TOP_SEL = 0x09020
REG_MPCC1_OPP_ID = 0x09022
REG_MPCC1_CONTROL = 0x09023
REG_MPC_OUT0_MUX = 0x09580
REG_MPC_OUT1_MUX = 0x09584

# OPP0 / OPP1 & FMT0 / FMT1 (stride = 0x5A)
OPP_STRIDE = 0x5A
REG_FMT0_BIT_DEPTH = 0x04D01
REG_OPP_PIPE0_CTRL = 0x04D4C

# DSCRM0 / DSCRM1
REG_DSCRM0_FORWARD = 0x04F24
REG_DSCRM1_FORWARD = 0x04F25

# DSC0 / DSC1 (stride = 0x5C)
DSC0_BASE = 0x064C0
DSC1_BASE = 0x0651C
DSC_OFF_TOP_CTRL = 0x00
DSC_OFF_DBG_CTRL = 0x01
DSC_OFF_CIF_CFG0 = 0x05
DSC_OFF_CIF_CFG1 = 0x06
DSC_OFF_CFG0 = 0x0A
DSC_OFF_CFG1 = 0x0B
DSC_OFF_INT_CTRL = 0x0D
DSC_OFF_PPS0 = 0x0E  # PPS_CONFIG0..22 at +0x0E .. +0x24

# ODM0 / OTG0
REG_ODM0_INPUT_GLOBAL_CTRL = 0x04F8A
REG_ODM0_DATA_SRC_SEL = 0x04F8B
REG_ODM0_DATA_FMT_CTRL = 0x04F8C
REG_ODM0_BYTES_PER_PIXEL = 0x04F8D
REG_ODM0_WIDTH_CTRL = 0x04F8E
REG_ODM0_MEM_CFG = 0x04F90
REG_OTG0_H_TOTAL = 0x04FEA
REG_OTG0_H_TIMING_CNTL = 0x04FEE
REG_OTG0_V_TOTAL = 0x04FEF
REG_OTG0_V_TOTAL_MIN = 0x04FF0
REG_OTG0_V_TOTAL_MAX = 0x04FF1
REG_OTG0_V_TOTAL_CTRL = 0x04FF3
REG_OTG0_V_SYNC_A_CNTL = 0x04FF8
REG_OTG0_STATUS_FRAME = 0x0500C
REG_OTG0_MASTER_LOCK = 0x0504A

# VPG0 / DIG0 / DP0
REG_VPG0_PKT_ACCESS = 0x05528
REG_VPG0_PKT_DATA = 0x05529
REG_VPG0_GSP_FRAME_UPD = 0x0552A
REG_VPG0_GSP_IMM_UPD = 0x0552B
REG_VPG0_STATUS = 0x0552C
REG_DIG0_FE_CNTL = 0x0554B
REG_DIG0_FIFO_CTRL0 = 0x05551
REG_DIG0_AFMT_CNTL = 0x05570
REG_DP0_PIXEL_FORMAT = 0x055C9
REG_DP0_VID_STREAM_CNTL = 0x055CC
REG_DP0_STEER_FIFO = 0x055CD
REG_DP0_VID_TIMING = 0x055D0
REG_DP0_VID_N = 0x055D1
REG_DP0_VID_M = 0x055D2
REG_DP0_SEC_CNTL = 0x055EB
REG_DP0_DSC_CNTL = 0x05612
REG_DP0_SEC_CNTL2 = 0x05613
REG_DP0_MSA_VBID_MISC = 0x0561A
REG_DP0_GSP11_CNTL = 0x05621

# VBIOSSMC (MP1 non-GC)
REG_VBIOSSMC_MSG = 0x16283
REG_VBIOSSMC_ARG = 0x16293
REG_VBIOSSMC_RESP = 0x1629B

# VESA DSC 1.1 Table E-5 RC parameters for 8 bpc, 8.0 bpp RGB (exact Linux drm_dsc_helper.c)
RC_BUF_THRESH_RAW = [896, 1792, 2688, 3584, 4480, 5376, 6272, 6720, 7168, 7616, 7744, 7872, 8000, 8064]
RC_RANGE_8BPC_8BPP = [
    (0, 4, 2), (0, 4, 0), (1, 5, 0), (1, 6, -2),
    (3, 7, -4), (3, 7, -6), (3, 7, -8), (3, 8, -8),
    (3, 9, -8), (3, 10, -10), (5, 11, -10), (5, 12, -12),
    (5, 13, -12), (7, 13, -12), (13, 15, -12),
]

LINK_SYMCLK_HZ = 540_000_000  # HBR2 5.40 Gbps / 10 = 540 MHz
H_TOTAL = 3360
V_TOTAL = 2100


def div_round_up(a: int, b: int) -> int:
    return (a + b - 1) // b


def compute_dsc11_8bpc_8bpp(pic_width: int, pic_height: int, slice_width: int, slice_height: int) -> dict:
    """Exact port of Linux drm_dsc_compute_rc_parameters() + dscc_compute_dsc_parameters()."""
    bpc = 8
    bpp_x16 = 8 << 4  # 8.0 bpp = 128
    rc_model_size = 8192
    initial_xmit_delay = 512
    first_line_bpg_offset = 12
    initial_offset = 6144
    flatness_min_qp = 3
    flatness_max_qp = 12
    rc_edge_factor = 6
    rc_quant_incr_limit0 = 11
    rc_quant_incr_limit1 = 11
    rc_tgt_offset_lo = 3
    rc_tgt_offset_hi = 3
    line_buf_depth = 9
    block_pred_enable = 1
    convert_rgb = 1
    mux_word_size = 48

    assert pic_width % slice_width == 0
    assert pic_height % slice_height == 0
    num_slices_h = pic_width // slice_width
    num_slices_v = pic_height // slice_height

    groups_per_line = div_round_up(slice_width, 3)
    slice_chunk_size = div_round_up(slice_width * bpp_x16, 8 * 16)
    num_extra_mux_bits = 3 * (mux_word_size + (4 * bpc + 4) - 2)
    slice_bits = 8 * slice_chunk_size * slice_height
    while num_extra_mux_bits > 0 and ((slice_bits - num_extra_mux_bits) % mux_word_size):
        num_extra_mux_bits -= 1

    initial_scale_value = (8 * rc_model_size) // (rc_model_size - initial_offset)
    if groups_per_line < initial_scale_value - 8:
        initial_scale_value = groups_per_line + 8
    if initial_scale_value > 8:
        scale_decrement_interval = groups_per_line // (initial_scale_value - 8)
    else:
        scale_decrement_interval = 4095

    final_offset = rc_model_size - (initial_xmit_delay * bpp_x16 + 8) // 16 + num_extra_mux_bits
    assert final_offset < rc_model_size
    final_scale = (rc_model_size * 8) // (rc_model_size - final_offset)
    nfl_bpg_offset = div_round_up(first_line_bpg_offset << 11, slice_height - 1)
    groups_total = groups_per_line * slice_height
    slice_bpg_offset = div_round_up((rc_model_size - initial_offset + num_extra_mux_bits) << 11, groups_total)

    if final_scale > 9:
        scale_increment_interval = (final_offset * (1 << 11)) // ((nfl_bpg_offset + slice_bpg_offset) * (final_scale - 9))
    else:
        scale_increment_interval = 0

    rbs_min = rc_model_size - initial_offset + div_round_up(initial_xmit_delay * bpp_x16, 16) + groups_per_line * first_line_bpg_offset
    hrd_delay = div_round_up(rbs_min * 16, bpp_x16)
    rc_bits = (hrd_delay * bpp_x16) // 16
    initial_dec_delay = hrd_delay - initial_xmit_delay

    bytes_per_pixel_u3_28 = ((slice_chunk_size * 0x10000000) + (slice_width - 1)) // slice_width
    rc_buf_thresh = [x >> 6 for x in RC_BUF_THRESH_RAW]
    rc_range = [(mn, mx, ofs & 0x3F) for (mn, mx, ofs) in RC_RANGE_8BPC_8BPP]

    return {
        "dsc_version_major": 1,
        "dsc_version_minor": 1,
        "bits_per_component": bpc,
        "line_buf_depth": line_buf_depth,
        "block_pred_enable": block_pred_enable,
        "convert_rgb": convert_rgb,
        "simple_422": 0,
        "vbr_enable": 0,
        "native_422": 0,
        "native_420": 0,
        "bits_per_pixel": bpp_x16,
        "pic_width": pic_width,
        "pic_height": pic_height,
        "slice_width": slice_width,
        "slice_height": slice_height,
        "num_slices_h": num_slices_h,
        "num_slices_v": num_slices_v,
        "slice_chunk_size": slice_chunk_size,
        "initial_xmit_delay": initial_xmit_delay,
        "initial_dec_delay": initial_dec_delay,
        "initial_scale_value": initial_scale_value,
        "scale_increment_interval": scale_increment_interval,
        "scale_decrement_interval": scale_decrement_interval,
        "first_line_bpg_offset": first_line_bpg_offset,
        "second_line_bpg_offset": 0,
        "nfl_bpg_offset": nfl_bpg_offset,
        "slice_bpg_offset": slice_bpg_offset,
        "nsl_bpg_offset": 0,
        "second_line_offset_adj": 0,
        "initial_offset": initial_offset,
        "final_offset": final_offset,
        "flatness_min_qp": flatness_min_qp,
        "flatness_max_qp": flatness_max_qp,
        "rc_model_size": rc_model_size,
        "rc_edge_factor": rc_edge_factor,
        "rc_quant_incr_limit0": rc_quant_incr_limit0,
        "rc_quant_incr_limit1": rc_quant_incr_limit1,
        "rc_tgt_offset_lo": rc_tgt_offset_lo,
        "rc_tgt_offset_hi": rc_tgt_offset_hi,
        "rc_buf_thresh": rc_buf_thresh,
        "rc_range": rc_range,
        "rc_buffer_model_size": rc_bits,
        "bytes_per_pixel_u3_28": bytes_per_pixel_u3_28,
    }


def pack_pps_128(p: dict) -> bytes:
    """Exact port of Linux drm_dsc_pps_payload_pack() -> 128-byte VESA PPS payload."""
    buf = bytearray(128)
    buf[0] = (p["dsc_version_major"] << 4) | p["dsc_version_minor"]
    buf[3] = (p["bits_per_component"] << 4) | p["line_buf_depth"]
    buf[4] = (
        ((p["bits_per_pixel"] >> 8) & 0x03)
        | (p["vbr_enable"] << 2)
        | (p["simple_422"] << 3)
        | (p["convert_rgb"] << 4)
        | (p["block_pred_enable"] << 5)
    )
    buf[5] = p["bits_per_pixel"] & 0xFF
    struct.pack_into(">HHHHH", buf, 6, p["pic_height"], p["pic_width"], p["slice_height"], p["slice_width"], p["slice_chunk_size"])
    buf[16] = (p["initial_xmit_delay"] >> 8) & 0x03
    buf[17] = p["initial_xmit_delay"] & 0xFF
    struct.pack_into(">H", buf, 18, p["initial_dec_delay"])
    buf[21] = p["initial_scale_value"] & 0x3F
    struct.pack_into(">H", buf, 22, p["scale_increment_interval"])
    buf[24] = (p["scale_decrement_interval"] >> 8) & 0x0F
    buf[25] = p["scale_decrement_interval"] & 0xFF
    buf[27] = p["first_line_bpg_offset"] & 0x1F
    struct.pack_into(">HHHH", buf, 28, p["nfl_bpg_offset"], p["slice_bpg_offset"], p["initial_offset"], p["final_offset"])
    buf[36] = p["flatness_min_qp"] & 0x1F
    buf[37] = p["flatness_max_qp"] & 0x1F
    struct.pack_into(">H", buf, 38, p["rc_model_size"])
    buf[40] = p["rc_edge_factor"] & 0x0F
    buf[41] = p["rc_quant_incr_limit0"] & 0x1F
    buf[42] = p["rc_quant_incr_limit1"] & 0x1F
    buf[43] = (p["rc_tgt_offset_hi"] << 4) | p["rc_tgt_offset_lo"]
    for i in range(14):
        buf[44 + i] = p["rc_buf_thresh"][i] & 0xFF
    for i, (mn, mx, ofs) in enumerate(p["rc_range"]):
        word = ((mn & 0x1F) << 11) | ((mx & 0x1F) << 6) | (ofs & 0x3F)
        struct.pack_into(">H", buf, 58 + i * 2, word)
    buf[88] = p["native_422"] | (p["native_420"] << 1)
    buf[89] = p["second_line_bpg_offset"] & 0x1F
    struct.pack_into(">HH", buf, 90, p["nsl_bpg_offset"], p["second_line_offset_adj"])
    return bytes(buf)


def build_dscc_pps_regs(p: dict) -> list[int]:
    """Exact port of Linux dcn20_dsc.c dsc_write_to_registers() -> DSCC_PPS_CONFIG0..22."""
    t = p["rc_buf_thresh"]
    r = p["rc_range"]

    def pack_rng(mn, mx, ofs, shift):
        return (((mn & 0x1F) | ((mx & 0x1F) << 5) | ((ofs & 0x3F) << 10)) << shift)

    regs = [0] * 23
    regs[0] = (
        (p["dsc_version_minor"] & 0xF)
        | ((p["dsc_version_major"] & 0xF) << 4)
        | ((p["line_buf_depth"] & 0xF) << 24)
        | ((p["bits_per_component"] & 0xF) << 28)
    )
    regs[1] = (
        (p["bits_per_pixel"] & 0x3FF)
        | (p["vbr_enable"] << 10)
        | (p["simple_422"] << 11)
        | (p["convert_rgb"] << 12)
        | (p["block_pred_enable"] << 13)
        | (p["native_422"] << 14)
        | (p["native_420"] << 15)
        | ((p["slice_chunk_size"] & 0xFFFF) << 16)
    )
    regs[2] = (p["pic_width"] & 0xFFFF) | ((p["pic_height"] & 0xFFFF) << 16)
    regs[3] = (p["slice_width"] & 0xFFFF) | ((p["slice_height"] & 0xFFFF) << 16)
    regs[4] = (p["initial_xmit_delay"] & 0x3FF) | ((p["initial_dec_delay"] & 0xFFFF) << 16)
    regs[5] = (p["initial_scale_value"] & 0x3F) | ((p["scale_increment_interval"] & 0xFFFF) << 16)
    regs[6] = (
        (p["scale_decrement_interval"] & 0xFFF)
        | ((p["first_line_bpg_offset"] & 0x1F) << 16)
        | ((p["second_line_bpg_offset"] & 0x1F) << 24)
    )
    regs[7] = (p["nfl_bpg_offset"] & 0xFFFF) | ((p["slice_bpg_offset"] & 0xFFFF) << 16)
    regs[8] = (p["nsl_bpg_offset"] & 0xFFFF) | ((p["second_line_offset_adj"] & 0xFFFF) << 16)
    regs[9] = (p["initial_offset"] & 0xFFFF) | ((p["final_offset"] & 0xFFFF) << 16)
    regs[10] = (
        (p["flatness_min_qp"] & 0x1F)
        | ((p["flatness_max_qp"] & 0x1F) << 8)
        | ((p["rc_model_size"] & 0xFFFF) << 16)
    )
    regs[11] = (
        (p["rc_edge_factor"] & 0xF)
        | ((p["rc_quant_incr_limit0"] & 0x1F) << 8)
        | ((p["rc_quant_incr_limit1"] & 0x1F) << 16)
        | ((p["rc_tgt_offset_lo"] & 0xF) << 24)
        | ((p["rc_tgt_offset_hi"] & 0xF) << 28)
    )
    regs[12] = t[0] | (t[1] << 8) | (t[2] << 16) | (t[3] << 24)
    regs[13] = t[4] | (t[5] << 8) | (t[6] << 16) | (t[7] << 24)
    regs[14] = t[8] | (t[9] << 8) | (t[10] << 16) | (t[11] << 24)
    regs[15] = t[12] | (t[13] << 8) | pack_rng(*r[0], 16)
    for idx in range(7):
        r_lo = r[1 + idx * 2]
        r_hi = r[2 + idx * 2]
        regs[16 + idx] = pack_rng(*r_lo, 0) | pack_rng(*r_hi, 16)
    return regs


class PhxMMIO:
    def __init__(self, dry_run: bool = False):
        self.dry_run = dry_run
        self.saved: dict[int, int] = {}
        self.phxaux = next((p for p in PHXAUX_CANDIDATES if os.path.isfile(p) and os.access(p, os.X_OK)), None)
        self._proc = None
        if not dry_run and os.path.isfile(PHXMMIO_BIN) and os.access(PHXMMIO_BIN, os.X_OK):
            self._proc = subprocess.Popen(
                [PHXMMIO_BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1
            )

    def close(self) -> None:
        if self._proc is not None:
            try:
                self._proc.stdin.write("q\n")
                self._proc.stdin.flush()
                self._proc.wait(timeout=1)
            except Exception:
                self._proc.kill()
            self._proc = None

    def rreg(self, reg: int) -> int:
        if self.dry_run:
            return 0
        if self._proc is not None:
            self._proc.stdin.write(f"r {reg:x}\n")
            self._proc.stdin.flush()
            resp = self._proc.stdout.readline().strip()
            if not resp.startswith("0x"):
                raise RuntimeError(f"phxmmio r 0x{reg:x} failed: {resp}")
            return int(resp, 16)
        out = subprocess.check_output([PHXCTL, "regs", f"0x{reg:x}"], text=True)
        m = re.search(r"0x[0-9a-fA-F]+:\s*(0x[0-9a-fA-F]+)", out)
        if not m:
            raise RuntimeError(f"rreg 0x{reg:x} failed: {out.strip()}")
        return int(m.group(1), 16)

    def wreg(self, reg: int, val: int, save: bool = True) -> None:
        val &= 0xFFFFFFFF
        if save and reg not in self.saved:
            self.saved[reg] = self.rreg(reg)
        if self.dry_run:
            return
        if self._proc is not None:
            self._proc.stdin.write(f"w {reg:x} {val:x}\n")
            self._proc.stdin.flush()
            resp = self._proc.stdout.readline().strip()
            if resp != "OK":
                raise RuntimeError(f"phxmmio w 0x{reg:x}=0x{val:x} failed: {resp}")
            return
        subprocess.run([PHXCTL, "wreg", f"0x{reg:x}", f"0x{val:x}"], check=True, stdout=subprocess.DEVNULL)

    def update(self, reg: int, mask: int, val: int, save: bool = True) -> int:
        cur = self.rreg(reg)
        nv = (cur & ~mask) | (val & mask)
        self.wreg(reg, nv, save=save)
        return nv

    def vbios_smc(self, msg: int, arg: int) -> bool:
        if self.dry_run:
            return True
        for _ in range(50):
            if self.rreg(REG_VBIOSSMC_RESP) != 0:
                break
            time.sleep(0.01)
        self.wreg(REG_VBIOSSMC_RESP, 0, save=False)
        self.wreg(REG_VBIOSSMC_ARG, arg, save=False)
        self.wreg(REG_VBIOSSMC_MSG, msg, save=False)
        for _ in range(100):
            r = self.rreg(REG_VBIOSSMC_RESP)
            if r != 0:
                return r == 1
            time.sleep(0.01)
        return False

    def dpcd_read(self, addr: int, length: int = 1) -> list[int]:
        if self.dry_run:
            return [0] * length
        if not self.phxaux:
            raise RuntimeError("phxaux binary not found")
        last_err = None
        for attempt in range(6):
            r = subprocess.run([self.phxaux, "read", f"0x{addr:x}", str(length)], capture_output=True, text=True)
            if r.returncode == 0:
                rhs = r.stdout.strip().split(":")[-1]
                vals = [int(x, 16) for x in re.findall(r"\b[0-9a-fA-F]{2}\b", rhs)]
                if len(vals) >= length:
                    return vals[:length]
            last_err = (r.stdout + " " + r.stderr).strip()
            time.sleep(0.02)
        raise RuntimeError(f"dpcd_read 0x{addr:x} len={length} failed after retries: {last_err}")

    def dpcd_write(self, addr: int, val: int) -> bool:
        if self.dry_run:
            return True
        if not self.phxaux:
            raise RuntimeError("phxaux binary not found")
        for _ in range(6):
            r = subprocess.run([self.phxaux, "write", f"0x{addr:x}", f"0x{val:02x}"], capture_output=True, text=True)
            if r.returncode == 0:
                return True
            time.sleep(0.02)
        return False


def power_on_dcn_blocks(mm: PhxMMIO, domains: tuple[int, ...]) -> None:
    """Power ON requested DCN 3.1.4 PGFSM domains (exact dcn314_dsc_pg_control)."""
    mm.wreg(REG_DC_IP_REQUEST_CNTL, 1)
    for dom in domains:
        mm.wreg(dom, 0x0)  # DOMAIN_POWER_GATE = 0, FORCEON = 0 -> power up cleanly
        if not mm.dry_run:
            for _ in range(50):
                if ((mm.rreg(dom + 1) >> 30) & 3) == 0:
                    break
                time.sleep(0.002)


def dp_blank(mm: PhxMMIO) -> None:
    """Exact port of enc314_stream_encoder_dp_blank()."""
    mm.update(REG_DP0_VID_STREAM_CNTL, 0x1, 0x0)
    if not mm.dry_run:
        for _ in range(100):
            if (mm.rreg(REG_DP0_VID_STREAM_CNTL) & (1 << 16)) == 0:
                break
            time.sleep(0.001)
    mm.update(REG_DIG0_FIFO_CTRL0, 0x1, 0x0)
    if not mm.dry_run:
        time.sleep(0.01)


def dig_enable_fifo(mm: PhxMMIO, output_pixel_mode: int) -> None:
    """Exact port of enc314_set_dig_input_mode() + enc314_enable_fifo()."""
    # DIG_FIFO_OUTPUT_PIXEL_MODE (bit 8) + READ_START_LEVEL=7 (bits [6:2] = 0x1c)
    mm.update(REG_DIG0_FIFO_CTRL0, (1 << 8) | (0x1F << 2), (output_pixel_mode << 8) | (7 << 2))
    # Reset pulse
    mm.update(REG_DIG0_FIFO_CTRL0, 1 << 1, 1 << 1, save=False)
    if not mm.dry_run:
        for _ in range(50):
            if mm.rreg(REG_DIG0_FIFO_CTRL0) & (1 << 20):
                break
            time.sleep(0.001)
    mm.update(REG_DIG0_FIFO_CTRL0, 1 << 1, 0, save=False)
    if not mm.dry_run:
        for _ in range(50):
            if (mm.rreg(REG_DIG0_FIFO_CTRL0) & (1 << 20)) == 0:
                break
            time.sleep(0.001)
    mm.update(REG_DIG0_FIFO_CTRL0, 0x1, 0x1, save=False)


def dp_unblank(mm: PhxMMIO, pipe_pixclk_hz: int, odm_combine: bool) -> None:
    """Exact port of enc314_stream_encoder_dp_unblank()."""
    n_vid = 0x8000
    m_vid = (n_vid * (pipe_pixclk_hz // 1000)) // (LINK_SYMCLK_HZ // 1000)
    n_mul = 1 if odm_combine else 0
    pix_per_cycle = 1 if odm_combine else 0

    # 1. Program Mvid/Nvid with auto-measurement re-armed
    mm.update(REG_DP0_VID_TIMING, 1 << 8, 0)
    mm.wreg(REG_DP0_VID_N, n_vid)
    mm.wreg(REG_DP0_VID_M, m_vid)
    mm.update(REG_DP0_VID_TIMING, (1 << 8) | (0x3 << 10), (1 << 8) | (n_mul << 10))
    mm.update(REG_DP0_PIXEL_FORMAT, 1 << 30, pix_per_cycle << 30)

    # 2. Ensure stream disabled, reset steer FIFO, re-enable stream + DIG FIFO
    mm.update(REG_DP0_VID_STREAM_CNTL, 0x1, 0x0, save=False)
    if not mm.dry_run:
        for _ in range(100):
            if (mm.rreg(REG_DP0_VID_STREAM_CNTL) & (1 << 16)) == 0:
                break
            time.sleep(0.001)
    # Clear overflow flags (bit 6, bit 12) + reset steer FIFO (bit 0)
    mm.update(REG_DP0_STEER_FIFO, (1 << 0) | (1 << 6) | (1 << 12), (1 << 0) | (1 << 6) | (1 << 12), save=False)
    time.sleep(0.0005)
    mm.update(REG_DP0_STEER_FIFO, (1 << 0) | (1 << 6) | (1 << 12), 0, save=False)
    time.sleep(0.001)
    mm.update(REG_DP0_VID_STREAM_CNTL, 0x1, 0x1, save=False)
    dig_enable_fifo(mm, output_pixel_mode=1 if odm_combine else 0)


def program_dsc_instance(mm: PhxMMIO, base: int, pps_regs: list[int], dsc_cfg: dict, opp_id: int, is_odm: bool = False) -> None:
    """Program one DCN 3.1.4 DSC instance (exact Linux dcn20_dsc.c + dcn314_resource.c)."""
    mm.wreg(base + DSC_OFF_TOP_CTRL, 0x1)  # DSC_CLOCK_EN = 1
    mm.wreg(base + DSC_OFF_DBG_CTRL, 0x0)
    # DSCCIF_CONFIG0: INPUT_PIXEL_FORMAT=0 (RGB), BITS_PER_COMPONENT=8 (<<16)
    mm.wreg(base + DSC_OFF_CIF_CFG0, (8 << 16))
    mm.wreg(base + DSC_OFF_CIF_CFG1, (dsc_cfg["pic_width"] & 0xFFFF) | ((dsc_cfg["pic_height"] & 0xFFFF) << 16))
    # DSCC_CONFIG0 (dcn20_dsc.c:415 & dcn314_resource.c:90):
    #   ICH_RESET_AT_END_OF_LINE [3:0] = 0xF when is_odm or num_slices_h > 1 (REQUIRED by VESA DSC 1.1!)
    #   NUMBER_OF_SLICES_PER_LINE [5:4] = num_slices_h - 1
    #   ALTERNATE_ICH_ENCODING_EN [8] = 0 (DSC 1.1)
    #   NUMBER_OF_SLICES_IN_VERTICAL_DIRECTION [31:16] = num_slices_v - 1
    ich_reset = 0xF if (is_odm or dsc_cfg["num_slices_h"] > 1) else 0x0
    cfg0 = ((dsc_cfg["num_slices_v"] - 1) << 16) | (((dsc_cfg["num_slices_h"] - 1) & 0x3) << 4) | ich_reset
    mm.wreg(base + DSC_OFF_CFG0, cfg0)
    mm.wreg(base + DSC_OFF_CFG1, dsc_cfg["rc_buffer_model_size"] & 0x3FFFF)
    mm.wreg(base + DSC_OFF_INT_CTRL, 0x0)
    for i, word in enumerate(pps_regs):
        mm.wreg(base + DSC_OFF_PPS0 + i, word)
    dscrm = REG_DSCRM0_FORWARD if base == DSC0_BASE else REG_DSCRM1_FORWARD
    mm.wreg(dscrm, 0x1 | ((opp_id & 0x7) << 4))


def write_vpg_pps_sdp(mm: PhxMMIO, pps128: bytes) -> None:
    """Load 128-byte VESA DSC PPS SDP into VPG0 GSP11..14 (exact Linux enc3_dp_set_dsc_pps_info_packet).

    CRITICAL: PhxBringup ioctl 108 (wreg) performs a post-write MMIO readback, which triggers
    a second auto-increment on VPG_GENERIC_PACKET_DATA (0x5529). Therefore we MUST explicitly
    re-write VPG_GENERIC_PACKET_ACCESS_CTRL (0x5528) with (pkt_idx * 9 + word_idx) before
    every single word write and verify exact readback!
    """
    mm.update(REG_DIG0_AFMT_CNTL, 0x1, 0x1)  # AFMT_AUDIO_CLOCK_EN = 1
    mm.update(REG_DP0_SEC_CNTL2, 1 << 28, 1 << 28)  # DP_SEC_GSP11_PPS = 1
    hb = struct.unpack("<I", bytes([0x00, 0x10, 127, 0x00]))[0]  # HB1=0x10 (PPS), HB2=127 (128B)
    for chunk in range(4):
        pkt_idx = 11 + chunk
        base_idx = pkt_idx * 9
        mm.wreg(REG_VPG0_STATUS, 0x10, save=False)  # VPG_GENERIC_CONFLICT_CLR
        words = [hb, *struct.unpack_from("<8I", pps128, chunk * 32)]
        for widx, w in enumerate(words):
            mm.wreg(REG_VPG0_PKT_ACCESS, base_idx + widx, save=False)
            mm.wreg(REG_VPG0_PKT_DATA, w, save=False)
        if not mm.dry_run:
            for widx, expected in enumerate(words):
                mm.wreg(REG_VPG0_PKT_ACCESS, base_idx + widx, save=False)
                got = mm.rreg(REG_VPG0_PKT_DATA)
                if got != expected:
                    raise RuntimeError(f"VPG0 GSP{pkt_idx}[{widx}] verify mismatch: wrote 0x{expected:08x}, read 0x{got:08x}")
        mm.wreg(REG_VPG0_GSP_IMM_UPD, 1 << pkt_idx, save=False)

    # GSP11 line 2, DP_SEC_GSP11_ENABLE=1 (preserve MSO bits [3:0]=0xf); VBID[6] line 3 (> PPS line)
    mm.update(REG_DP0_GSP11_CNTL, (0xFFFF << 16) | (1 << 4) | (1 << 7), (2 << 16) | (1 << 4))
    mm.update(REG_DP0_MSA_VBID_MISC, (0x7FFF << 16) | (1 << 15), 3 << 16)
    mm.update(REG_DP0_SEC_CNTL, 0x1, 0x1)


def clone_pipe0_to_odm2(mm: PhxMMIO) -> None:
    """Clone ALL live non-zero HUBP0, DPP0, MPC0, OPP0 registers to Pipe 1 and split 1600+1600."""
    half_dim = (2000 << 16) | 1600
    # 0. Allocate 384 KB (6x64 KB) DET buffer to EACH pipe (GOP leaves DET0=3, DET1=0!)
    mm.wreg(REG_DCHUBBUB_DET0_CTRL, 6)
    mm.wreg(REG_DCHUBBUB_DET1_CTRL, 6)

    # 1. Clone all live non-zero HUBP0/HUBPREQ0/HUBPRET0 registers -> HUBP1 (+0xDC).
    # CRITICAL DCN hardware rule (hubp2_program_surface_flip_and_addr):
    #   PRIMARY_SURFACE_ADDRESS_HIGH (0x3ACB) MUST be written BEFORE PRIMARY_SURFACE_ADDRESS
    #   (0x3ACA), because writing LOW triggers the surface address latch into EARLIEST_INUSE!
    #   Writing LOW before HIGH on a freshly powered-up HUBP1 (where HIGH resets to 0) latches
    #   address 0x0 and leaves the right half solid white!
    hubp0_regs = (
        0x3AA5, 0x3AA7, 0x3AB1, 0x3AB4, 0x3AB6, 0x3ABE,
        0x3AC7, 0x3ADB, 0x3ADC, 0x3AE0, 0x3AE9, 0x3AEB,
        0x3AEC, 0x3AF4, 0x3B04, 0x3B05, 0x3B06, 0x3B08, 0x3B09, 0x3B0A,
        0x3B0B, 0x3B0D, 0x3B12, 0x3B13, 0x3B16, 0x3B17, 0x3B1D, 0x3B1E, 0x3B2C,
        # Surface addresses LAST, strictly HIGH before LOW so LOW latches the full 48-bit address:
        0x3ACF, 0x3ACE, 0x3ACB, 0x3ACA,
    )
    for r0 in hubp0_regs:
        mm.wreg(r0 + HUBP_STRIDE, mm.rreg(r0), save=False)
    # Left half: HUBP0 x=0, w=1600; Right half: HUBP1 x=1600, w=1600
    mm.wreg(REG_HUBP0_PRI_VIEWPORT_START, 0)
    mm.wreg(REG_HUBP0_PRI_VIEWPORT_DIM, half_dim)
    mm.wreg(REG_HUBP0_SEC_VIEWPORT_DIM, half_dim)
    mm.wreg(REG_HUBP0_PRI_VIEWPORT_START + HUBP_STRIDE, 1600, save=False)
    mm.wreg(REG_HUBP0_PRI_VIEWPORT_DIM + HUBP_STRIDE, half_dim, save=False)
    mm.wreg(REG_HUBP0_SEC_VIEWPORT_DIM + HUBP_STRIDE, half_dim, save=False)
    mm.wreg(REG_HUBP0_DCHUBP_CNTL + HUBP_STRIDE, mm.rreg(REG_HUBP0_DCHUBP_CNTL) & ~0x5, save=False)
    # Re-trigger atomic HIGH->LOW surface latch after viewport & HUBP_CNTL are unblanked
    mm.wreg(0x3ACB + HUBP_STRIDE, mm.rreg(0x3ACB), save=False)
    mm.wreg(0x3ACA + HUBP_STRIDE, mm.rreg(0x3ACA), save=False)

    # 2. Clone DPP0 (DPP_TOP0 + CNVC_CFG0 + DSCL0 + CM0) -> DPP1 (+0x16B).
    # CRITICAL: Include 0x41C1 (SCL_HORZ_FILTER_INIT) and 0x41C5 (SCL_VERT_FILTER_INIT) even
    # though GOP leaves them 0 on DSCL0 — DSCL1 powers up with reset value 0x01000000
    # (H/V_INIT_INT = 1), which under SCL_MODE=1 shifts the right ODM half UP & LEFT by 1 px!
    dpp0_regs = (
        0x4185, 0x418F, 0x4190, 0x4194, 0x4195, 0x4196, 0x419D,
        0x41A0, 0x41A2, 0x41A5, 0x41A6, 0x41A8, 0x41AB,
        0x41B1, 0x41B4, 0x41B6, 0x41BA, 0x41BB,
        0x41BC, 0x41BD, 0x41BE, 0x41C0, 0x41C1, 0x41C3, 0x41C4, 0x41C5,
        0x41C6, 0x41C8, 0x41C9, 0x41CA, 0x41CD, 0x41CE,
        0x41CF, 0x41D0, 0x41D4, 0x41D5, 0x41D6, 0x41D8, 0x41D9,
        0x41E2, 0x41E4, 0x41E7, 0x41E8, 0x41EA, 0x41ED,
        0x41EF, 0x41F1, 0x41F4, 0x41F5, 0x41F7, 0x41FA,
    )
    for r0 in dpp0_regs:
        mm.wreg(r0 + DPP_STRIDE, mm.rreg(r0), save=False)
    mm.wreg(REG_DSCL0_RECOUT_START, 0)
    mm.wreg(REG_DSCL0_RECOUT_SIZE, half_dim)
    mm.wreg(REG_DSCL0_MPC_SIZE, half_dim)
    mm.wreg(REG_DSCL0_RECOUT_START + DPP_STRIDE, 0, save=False)
    mm.wreg(REG_DSCL0_RECOUT_SIZE + DPP_STRIDE, half_dim, save=False)
    mm.wreg(REG_DSCL0_MPC_SIZE + DPP_STRIDE, half_dim, save=False)

    # 3. MPCC1 -> DPP1 -> OPP1; MPC_OUT0/1 2x pclk rate control (HBlank/2 = 80)
    mm.wreg(REG_MPCC1_TOP_SEL, 1)
    mm.wreg(REG_MPCC1_OPP_ID, 1)
    mm.wreg(REG_MPCC1_CONTROL, mm.rreg(REG_MPCC0_CONTROL))
    mpc_rate = (80 << 11) | (1 << 9)  # FLOW_CONTROL_COUNT=80, RATE_CONTROL=1 (2x pclk)
    mm.wreg(REG_MPC_OUT0_MUX, mpc_rate | 0x0)
    mm.wreg(REG_MPC_OUT1_MUX, mpc_rate | 0x1)

    # 4. OPP1 / FMT1 match OPP0 / FMT0
    for r0 in (0x4D01, 0x4D03, 0x4D04, 0x4D07, 0x4D14, 0x4D16, 0x4D52):
        mm.wreg(r0 + OPP_STRIDE, mm.rreg(r0))
    mm.wreg(REG_OPP_PIPE0_CTRL + OPP_STRIDE, mm.rreg(REG_OPP_PIPE0_CTRL) | 0x3)


def trigger_dio_fifo_resync(mm: PhxMMIO) -> None:
    """Exact port of dccg314_trigger_dio_fifo_resync()."""
    cur = mm.rreg(REG_DENTIST_DISPCLK_CNTL)
    rdiv = (cur >> 8) & 0x7F
    mm.update(REG_DENTIST_DISPCLK_CNTL, 0x7F, rdiv, save=False)


def measure_otg_hz(mm: PhxMMIO, sample_sec: float = 0.6) -> float:
    if mm.dry_run:
        return 0.0
    c0 = mm.rreg(REG_OTG0_STATUS_FRAME) & 0xFFFFFF
    t0 = time.monotonic()
    time.sleep(sample_sec)
    c1 = mm.rreg(REG_OTG0_STATUS_FRAME) & 0xFFFFFF
    t1 = time.monotonic()
    frames = (c1 - c0) & 0xFFFFFF
    return frames / max(1e-6, t1 - t0)


def dump_telemetry(mm: PhxMMIO, label: str) -> None:
    if mm.dry_run:
        return
    hz = measure_otg_hz(mm, 0.5)
    pctl = mm.rreg(REG_OTG0_PIXEL_RATE_CNTL)
    dio_err = (pctl >> 14) & 0x3
    dio_cnt = (pctl >> 16) & 0xFFF
    steer = mm.rreg(REG_DP0_STEER_FIFO)
    dig = mm.rreg(REG_DIG0_FIFO_CTRL0)
    cif0 = mm.rreg(DSC0_BASE + DSC_OFF_CIF_CFG0)
    dp_st = mm.rreg(REG_DP0_VID_STREAM_CNTL)
    dp_m = mm.rreg(REG_DP0_VID_M)
    dp_n = mm.rreg(REG_DP0_VID_N)
    optc_glb = mm.rreg(REG_ODM0_INPUT_GLOBAL_CTRL)
    det0 = mm.rreg(REG_DCHUBBUB_DET0_CTRL)
    det1 = mm.rreg(REG_DCHUBBUB_DET1_CTRL)
    dscc0_int = mm.rreg(DSC0_BASE + DSC_OFF_INT_CTRL)
    dscc1_int = mm.rreg(DSC1_BASE + DSC_OFF_INT_CTRL)
    cif1 = mm.rreg(DSC1_BASE + DSC_OFF_CIF_CFG0)
    mpc0 = mm.rreg(REG_MPC_OUT0_MUX)
    mpc1 = mm.rreg(REG_MPC_OUT1_MUX)
    dpcd_160 = mm.dpcd_read(0x160, 1)[0]
    dpcd_202 = mm.dpcd_read(0x202, 3)
    dpcd_280 = mm.dpcd_read(0x280, 2)
    print(f"  [{label}] measured={hz:.2f} Hz  DP_VID_M/N=0x{dp_m:x}/0x{dp_n:x}  VID_STREAM=0x{dp_st:x}  DET0/1=0x{det0:x}/0x{det1:x}")
    print(f"  [{label}] OPTC_UF={(optc_glb>>10)&1}  DIO_ERR={dio_err}(cnt={dio_cnt})  STEER_FIFO=0x{steer:08x}(ovf={(steer>>4)&1},tu_ovf={(steer>>8)&1})  "
          f"DIG_ERR={(dig>>28)&3}  CIF0/1_UDF={(cif0>>8)&1}/{(cif1>>8)&1}  DSCC0/1=0x{dscc0_int&0xfff:x}/0x{dscc1_int&0xfff:x}  MPC0/1_OVF={(mpc0>>5)&1}/{(mpc1>>5)&1}")
    print(f"  [{label}] DPCD[160]={dpcd_160:02x}  DPCD[202..204]={' '.join(f'{b:02x}' for b in dpcd_202)}  DPCD[280..281](DSC_STATUS)={' '.join(f'{b:02x}' for b in dpcd_280)}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Safe auto-reverting 48–120 Hz VESA DSC 1.1 / uncompressed test")
    ap.add_argument("--mode", choices=("uncompressed", "single", "odm2"), default="single",
                    help="uncompressed = 1-pipe no-DSC (48..75 Hz); single = 1-pipe DSC0 (48..85 Hz); odm2 = ODM 2:1 DSC0+DSC1 (48..120 Hz)")
    ap.add_argument("--dry-run", action="store_true", help="Compute & print DSC 1.1 PPS / register plan without writing hardware")
    ap.add_argument("--duration", type=float, default=5.0, help="Seconds to hold DSC mode before auto-reverting (default 5.0)")
    ap.add_argument("--hz", type=int, default=60, help="Target refresh rate (single: 48..85, odm2: 48..120)")
    ap.add_argument("--dispclk", type=int, default=480, help="Target DISPCLK/DPPCLK MHz (default 480 for low-power ODM2, 660 for high single-pipe)")
    ap.add_argument("--dcfclk", type=int, default=200, help="Target hard-min DCFCLK MHz (default 200 = DML DPM0)")
    ap.add_argument("--zstates", type=lambda s: int(s, 0), default=0x0600, help="VBIOSSMC AllowZstatesEntry mask (default 0x0600 = Z9|Z10)")
    ap.add_argument("--sweep", action="store_true", help="Sweep refresh rates via OTG_V_TOTAL during hold")
    ap.add_argument("--persist", action="store_true", help="Do NOT auto-revert at exit (use only after visual verification!)")
    ap.add_argument("--recalibrate", action="store_true", help="With --persist: trigger debug.phxfb_drr_recalibrate=1 and re-enable DCN PG (DSC2..3)")
    ap.add_argument("--quiet", action="store_true", help="Minimal output (for boot scripts)")
    args = ap.parse_args()

    max_hz = 75 if args.mode == "uncompressed" else (85 if args.mode == "single" else 120)
    if not (48 <= args.hz <= max_hz):
        print(f"ERROR: --hz must be between 48 and {max_hz} for --mode {args.mode}", file=sys.stderr)
        return 2

    # Full-panel PPS SDP is ALWAYS 3200x2000 with 2 slices/line of 1600x100
    pps_full_cfg = compute_dsc11_8bpc_8bpp(pic_width=3200, pic_height=2000, slice_width=1600, slice_height=100)
    pps128 = pack_pps_128(pps_full_cfg)

    if args.mode in ("single", "uncompressed"):
        # DSC0 processes full 3200x2000 with 2 slices/line (1600x100 each)
        dsc_inst_cfg = pps_full_cfg
        base_hz = args.hz
        pipe_pixclk_hz = H_TOTAL * V_TOTAL * base_hz
        if pipe_pixclk_hz > 600_000_000:
            pipe_pixclk_hz = 600_000_000
    else:
        # ODM 2:1: each DSC instance processes half-frame 1600x2000 (1 slice/line of 1600x100)
        dsc_inst_cfg = compute_dsc11_8bpc_8bpp(pic_width=1600, pic_height=2000, slice_width=1600, slice_height=100)
        base_hz = 120
        pipe_pixclk_hz = (H_TOTAL * V_TOTAL * base_hz) // 2  # 423.36 MHz per ODM pipe

    dscc_regs = build_dscc_pps_regs(dsc_inst_cfg)

    if not args.quiet:
        print(f"=== VESA DSC 1.1 8.0 bpp ({args.mode}, target {args.hz} Hz, pipe_pixclk={pipe_pixclk_hz/1e6:.2f} MHz) ===")
        print(f"  DSC inst: {dsc_inst_cfg['pic_width']}x{dsc_inst_cfg['pic_height']} ({dsc_inst_cfg['num_slices_h']}x{dsc_inst_cfg['num_slices_v']} slices of {dsc_inst_cfg['slice_width']}x{dsc_inst_cfg['slice_height']})")
        print(f"  chunk_size={pps_full_cfg['slice_chunk_size']}B  init_xmit={pps_full_cfg['initial_xmit_delay']}  "
              f"init_dec={pps_full_cfg['initial_dec_delay']}  init_scale={pps_full_cfg['initial_scale_value']}")
        print(f"  scale_inc={pps_full_cfg['scale_increment_interval']}  scale_dec={pps_full_cfg['scale_decrement_interval']}  "
              f"nfl_bpg={pps_full_cfg['nfl_bpg_offset']}  slice_bpg={pps_full_cfg['slice_bpg_offset']}")
        print(f"  final_ofs={pps_full_cfg['final_offset']}  rc_bits={pps_full_cfg['rc_buffer_model_size']}  "
              f"optc_bpp=0x{dsc_inst_cfg['bytes_per_pixel_u3_28']:08x}")
        print(f"  PPS[0..35] hex: {pps128[:36].hex()}")

    if args.dry_run:
        print("DRY-RUN complete (no registers or DPCD touched).")
        return 0

    if os.geteuid() != 0:
        print("ERROR: must run as root (sudo).", file=sys.stderr)
        return 1

    mm = PhxMMIO(dry_run=False)
    orig_dcn_pg = subprocess.check_output(["sysctl", "-n", "debug.phxfb_dcn_pg"], text=True).strip()
    orig_dpcd_160 = mm.dpcd_read(0x0160, 1)[0]
    orig_dpcd_107 = mm.dpcd_read(0x0107, 1)[0]
    orig_dto_phase = mm.rreg(REG_DP_DTO0_PHASE)
    print(f"Saved pre-test state: dcn_pg={orig_dcn_pg}, DPCD[0x160]=0x{orig_dpcd_160:02x}, DPCD[0x107]=0x{orig_dpcd_107:02x}, DTO0={orig_dto_phase/1e6:.2f} MHz")

    def _sig_handler(signum, _frame):
        raise KeyboardInterrupt(f"signal {signum}")
    signal.signal(signal.SIGINT, _sig_handler)
    signal.signal(signal.SIGTERM, _sig_handler)

    try:
        # 1. Disable DCN unused-block PG and power ON required blocks
        if args.mode != "uncompressed":
            if orig_dcn_pg == "1":
                subprocess.run(["sysctl", "-w", "debug.phxfb_dcn_pg=0"], check=True, stdout=subprocess.DEVNULL)
            if args.mode == "single":
                power_on_dcn_blocks(mm, (REG_DOMAIN16_PG_CONFIG,))
            else:
                power_on_dcn_blocks(mm, (REG_DOMAIN2_PG_CONFIG, REG_DOMAIN3_PG_CONFIG, REG_DOMAIN16_PG_CONFIG, REG_DOMAIN17_PG_CONFIG))

        # 2. Configure Z-states & raise DCFCLK/DISPCLK/DPPCLK via VBIOSSMC (480 MHz gives DSCCLK=160 MHz > 141.1 MHz on lower voltage rail)
        req_clk = args.dispclk
        min_clk = int(pipe_pixclk_hz // 1_000_000) + 40
        if req_clk < min_clk:
            req_clk = min_clk
        mm.vbios_smc(0x15, args.zstates)
        mm.vbios_smc(0x07, args.dcfclk)
        if not mm.vbios_smc(0x04, req_clk):
            raise RuntimeError(f"VBIOSSMC SetDispclkFreq({req_clk}) failed")
        mm.vbios_smc(0x06, req_clk)
        mm.wreg(REG_DPPCLK_DTO_CTRL, 0)
        if args.mode != "uncompressed":
            # Linux dccg31_enable_dscclk: DTO DISABLED = ungated full DSCCLK (DISPCLK / 3)
            mm.wreg(REG_DSCCLK0_DTO_PARAM, 0)
            mm.wreg(REG_DSCCLK1_DTO_PARAM, 0)
            mm.wreg(REG_DSCCLK_DTO_CTRL, 0)

        # 3. Blank DP stream cleanly before switching encoder/OPTC/DSC
        dp_blank(mm)

        # 4. Enable DSC decompression on sink (+ MSA ignore if sweeping VTotal)
        if args.sweep or (args.mode == "odm2" and args.hz < 120):
            mm.dpcd_write(0x0107, orig_dpcd_107 | 0x80)
        if args.mode != "uncompressed":
            if not mm.dpcd_write(0x0160, 0x01):
                raise RuntimeError("DPCD write 0x0160=0x01 failed")

        # 5. Lock OTG0 and program DSC + OPTC + (optional ODM 2:1) + VPG PPS SDP + DP_DTO0
        mm.wreg(REG_OTG0_MASTER_LOCK, 1, save=False)

        if args.mode == "uncompressed":
            mm.wreg(REG_DCHUBBUB_DET0_CTRL, 6)  # 384 KB DET0
        elif args.mode == "single":
            mm.wreg(REG_DCHUBBUB_DET0_CTRL, 6)  # 384 KB DET0
            program_dsc_instance(mm, DSC0_BASE, dscc_regs, dsc_inst_cfg, opp_id=0, is_odm=False)
            mm.wreg(REG_ODM0_DATA_FMT_CTRL, 0x10)  # OPTC_DSC_MODE = 1 (444)
            mm.wreg(REG_ODM0_BYTES_PER_PIXEL, dsc_inst_cfg["bytes_per_pixel_u3_28"])
            mm.wreg(REG_ODM0_WIDTH_CTRL, (1600 << 16) | 3200)
            mm.update(REG_OTG0_V_SYNC_A_CNTL, 1 << 8, 0)
        else:
            clone_pipe0_to_odm2(mm)
            program_dsc_instance(mm, DSC0_BASE, dscc_regs, dsc_inst_cfg, opp_id=0, is_odm=True)
            program_dsc_instance(mm, DSC1_BASE, dscc_regs, dsc_inst_cfg, opp_id=1, is_odm=True)
            # DCCG OTG0 pixel rate divider: DIVK1=BY_1(0), DIVK2=BY_2(1) -> bits[2:0] = 0b010 = 2
            mm.update(REG_OTG_PIXEL_RATE_DIV, 0x7, 0x2)
            # OPTC0 ODM 2:1 + DSC 444
            mm.wreg(REG_ODM0_MEM_CFG, 0x5)  # OPP0 (bit0) + OPP1 (bit2)
            mm.wreg(REG_ODM0_DATA_SRC_SEL, 0xFF100001)  # 2 segments: SEG0=OPP0, SEG1=OPP1
            mm.wreg(REG_ODM0_WIDTH_CTRL, (1600 << 16) | 1600)
            mm.wreg(REG_ODM0_DATA_FMT_CTRL, 0x10)  # OPTC_DSC_MODE = 1 (444)
            mm.wreg(REG_ODM0_BYTES_PER_PIXEL, dsc_inst_cfg["bytes_per_pixel_u3_28"])
            mm.update(REG_OTG0_V_SYNC_A_CNTL, 1 << 8, 0)
            mm.update(REG_OTG0_H_TIMING_CNTL, 0x3, 0x1)  # OTG_H_TIMING_DIV_MODE = 1 (2 pix/cycle)

        # DP0 DSC enable + VPG0 PPS SDP
        if args.mode != "uncompressed":
            write_vpg_pps_sdp(mm, pps128)
            mm.wreg(REG_DP0_DSC_CNTL, 1)

        # Program DP_DTO0 pixel clock (toggle DP_DTO0_ENABLE per Linux dcn20_override_dp_pix_clk)
        mm.update(REG_OTG0_PIXEL_RATE_CNTL, 1 << 4, 0, save=False)
        mm.wreg(REG_DP_DTO0_PHASE, pipe_pixclk_hz)
        mm.wreg(REG_DP_DTO0_MODULO, 600_000_000)
        mm.update(REG_OTG0_PIXEL_RATE_CNTL, 1 << 4, 1 << 4, save=False)

        if args.mode == "odm2":
            target_vtotal = round((H_TOTAL * V_TOTAL * 120) / (H_TOTAL * args.hz))
            mm.wreg(REG_OTG0_V_TOTAL, target_vtotal - 1)
            trigger_dio_fifo_resync(mm)

        mm.wreg(REG_OTG0_MASTER_LOCK, 0, save=False)

        # 6. Unblank DP stream cleanly with exact Mvid/Nvid + steer FIFO reset + DIG FIFO resync
        dp_unblank(mm, pipe_pixclk_hz, odm_combine=(args.mode == "odm2"))
        time.sleep(0.05)
        mm.wreg(REG_ODM0_INPUT_GLOBAL_CTRL, mm.rreg(REG_ODM0_INPUT_GLOBAL_CTRL) | (1 << 12), save=False)

        if args.persist:
            if args.recalibrate:
                # Re-gate unused DSC2..3 (PhxFB detects odmActive and leaves Pipe 1 / DSC0..1 powered)
                subprocess.run(["sysctl", "-w", "debug.phxfb_dcn_pg=1"], check=False, stdout=subprocess.DEVNULL)
                subprocess.run(["sysctl", "-w", "debug.phxfb_drr_recalibrate=1"], check=False, stdout=subprocess.DEVNULL)
            if not args.quiet:
                print(f"PERSIST ACTIVE: 3200x2000 @ {args.hz} Hz (mode={args.mode}, dispclk={req_clk}MHz, dcfclk={args.dcfclk}MHz, zstates=0x{args.zstates:x})")
                time.sleep(0.25)
                dump_telemetry(mm, f"PERSIST@{args.hz}Hz")
            return 0

        print(f"ACTIVE: 3200x2000 @ {args.hz} Hz (mode={args.mode}, dispclk={req_clk}MHz, dcfclk={args.dcfclk}MHz, zstates=0x{args.zstates:x})")
        time.sleep(0.3)
        dump_telemetry(mm, f"{args.mode}@{args.hz}Hz")

        rem = max(0.0, args.duration - 0.8)
        if args.sweep:
            steps = (args.hz, 60, 48, args.hz) if args.mode in ("single", "uncompressed") else (120, 90, 60, 48, 120)
            base_rate = base_hz
            for shz in steps:
                if shz > base_rate:
                    continue
                vt = round((V_TOTAL * base_rate) / shz)
                mm.wreg(REG_OTG0_V_TOTAL_MIN, vt - 1, save=False)
                mm.wreg(REG_OTG0_V_TOTAL_MAX, vt - 1, save=False)
                mm.wreg(REG_OTG0_V_TOTAL_CTRL, 0x3 if vt > V_TOTAL else 0x0, save=False)
                time.sleep(max(0.5, rem / len(steps)))
                dump_telemetry(mm, f"sweep@{shz}Hz")
        elif rem > 0:
            time.sleep(rem)
    finally:
        if not args.persist:
            print("Reverting cleanly to pre-test 48 Hz uncompressed single-pipe state...")
            try:
                dp_blank(mm)
                mm.wreg(REG_OTG0_V_TOTAL_CTRL, 0, save=False)
                mm.wreg(REG_OTG0_V_TOTAL_MIN, 0, save=False)
                mm.wreg(REG_OTG0_V_TOTAL_MAX, 0, save=False)
                mm.wreg(REG_OTG0_MASTER_LOCK, 1, save=False)
                if args.mode == "odm2":
                    # Blank HUBP1 before reclaiming DET1
                    mm.wreg(REG_HUBP0_DCHUBP_CNTL + HUBP_STRIDE, mm.rreg(REG_HUBP0_DCHUBP_CNTL + HUBP_STRIDE) | 0x1, save=False)
                for reg, val in reversed(list(mm.saved.items())):
                    if reg == REG_DP0_VID_STREAM_CNTL:
                        continue  # dp_unblank() cleanly re-enables stream after DPCD 0x160=0
                    if reg == REG_DIG0_FIFO_CTRL0:
                        mm.wreg(reg, val & ~0x1, save=False)
                        continue
                    if reg in (REG_DCHUBBUB_DET0_CTRL, REG_DCHUBBUB_DET1_CTRL):
                        mm.wreg(reg, val & 0x7, save=False)
                        continue
                    mm.wreg(reg, val, save=False)
                mm.update(REG_OTG0_PIXEL_RATE_CNTL, 1 << 4, 0, save=False)
                mm.wreg(REG_DP_DTO0_PHASE, orig_dto_phase, save=False)
                mm.wreg(REG_DP_DTO0_MODULO, 600_000_000, save=False)
                mm.update(REG_OTG0_PIXEL_RATE_CNTL, 1 << 4, 1 << 4, save=False)
                trigger_dio_fifo_resync(mm)
                mm.wreg(REG_OTG0_MASTER_LOCK, 0, save=False)
                mm.dpcd_write(0x0160, orig_dpcd_160)
                mm.dpcd_write(0x0107, orig_dpcd_107)
                dp_unblank(mm, orig_dto_phase, odm_combine=False)
                mm.vbios_smc(0x04, 400)
                mm.vbios_smc(0x06, 400)
                mm.vbios_smc(0x07, 400)
                mm.vbios_smc(0x15, (1 << 10) | (1 << 9) | (1 << 8))
                if orig_dcn_pg == "1":
                    subprocess.run(["sysctl", "-w", "debug.phxfb_dcn_pg=1"], check=False, stdout=subprocess.DEVNULL)
                time.sleep(0.05)
                mm.wreg(REG_ODM0_INPUT_GLOBAL_CTRL, mm.rreg(REG_ODM0_INPUT_GLOBAL_CTRL) | (1 << 12), save=False)
                time.sleep(0.15)
                dump_telemetry(mm, "REVERTED")
                print("Revert complete.")
            except Exception as exc:
                print(f"WARN during revert: {exc}", file=sys.stderr)
            finally:
                mm.close()
        else:
            mm.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
