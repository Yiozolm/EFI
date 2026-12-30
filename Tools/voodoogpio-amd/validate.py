#!/usr/bin/env python3
"""Offline build + unit tests + macOS Tahoe BootKernelExtensions.kc & VoodooI2C ABI audit."""
from pathlib import Path
import hashlib
import json
import plistlib
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent.parent
KC_DEFAULT = Path("/System/Library/KernelCollections/BootKernelExtensions.kc")
VOODOOI2C_BIN = REPO / "EFI/OC/Kexts/VoodooI2C.kext/Contents/MacOS/VoodooI2C"


def run(args, cwd=ROOT):
    r = subprocess.run(args, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if r.returncode:
        raise RuntimeError(f"Command failed ({r.returncode}): {args}\n{r.stdout}")
    return r.stdout


def parse_kc_kernel(kc_path: Path):
    data = kc_path.read_bytes()
    assert struct.unpack_from("<I", data, 0)[0] == 0xfeedfacf
    _, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    off = 32
    k_entry = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x80000035:
            vmaddr, fileoff, eid_off, _ = struct.unpack_from("<QQII", data, off + 8)
            eid = data[off + eid_off : data.find(b"\x00", off + eid_off)].decode("ascii", "replace")
            if eid == "com.apple.kernel":
                k_entry = (vmaddr, fileoff)
                break
        off += cmdsize
    assert k_entry, "Missing com.apple.kernel in BootKernelExtensions.kc"

    _, _, _, _, nc, _, _, _ = struct.unpack_from("<IIIIIIII", data, k_entry[1])
    o = k_entry[1] + 32
    segs = []
    symtab = None
    for _ in range(nc):
        c, cs = struct.unpack_from("<II", data, o)
        if c == 0x19:
            segs.append(struct.unpack_from("<QQQQ", data, o + 24))
        elif c == 0x2:
            symtab = struct.unpack_from("<IIII", data, o + 8)
        o += cs
    syms = {}
    symoff, nsyms, stroff, _ = symtab
    for i in range(nsyms):
        n_strx, _, _, _, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if not n_value:
            continue
        end = data.find(b"\x00", stroff + n_strx)
        syms[data[stroff + n_strx : end].decode("ascii", "replace")] = n_value
    return data, segs, syms


def read_macho_vtable(binary: Path, kc_data: bytes, k_segs, k_syms, vtable_sym: str,
                      allowed_overrides: dict, expected_extra_slot_850: str):
    p_data = binary.read_bytes()
    assert struct.unpack_from("<I", p_data, 0)[0] == 0xfeedfacf
    p_segs = []
    cur = 32
    for _ in range(struct.unpack_from("<I", p_data, 16)[0]):
        c, cs = struct.unpack_from("<II", p_data, cur)
        if c == 0x19:
            p_segs.append(struct.unpack_from("<QQQQ", p_data, cur + 24))
        cur += cs

    def read_img(buf, segs, addr, n):
        for base, _, fo, fsz in segs:
            if base <= addr and addr + n <= base + fsz:
                return buf[fo + addr - base : fo + addr - base + n]
        raise ValueError(f"Unmapped address {addr:#x}")

    p_syms = {}
    for line in run(["nm", "-arch", "x86_64", "-n", str(binary)]).splitlines():
        m = re.match(r"([0-9a-f]{16})\s+([a-zA-Z])\s+(\S+)$", line)
        if m:
            p_syms[m[3]] = int(m[1], 16)
    sym_at_p = {}
    for n, a in p_syms.items():
        sym_at_p.setdefault(a, []).append(n)
    sym_at_k = {}
    for n, a in k_syms.items():
        sym_at_k.setdefault(a, []).append(n)

    external = {}
    for line in run(["otool", "-rV", str(binary)]).splitlines():
        m = re.match(r"([0-9a-f]{8})\s+False\s+\?\( 3\)\s+True\s+UNSIGND\s+False\s+(\S+)", line)
        if m:
            external[int(m[1], 16)] = m[2]

    p_base = p_syms[vtable_sym]
    k_base = k_syms["__ZTV9IOService"]
    kc_base = 0xffffff8000100000

    # Check all IOService slots: vptr offset 0x000..0x848 (vtable raw offset 0x10..0x858)
    checked = 0
    for offset in range(16, 0x860, 8):
        pval = struct.unpack("<Q", read_img(p_data, p_segs, p_base + offset, 8))[0]
        kraw = struct.unpack("<Q", read_img(kc_data, k_segs, k_base + offset, 8))[0]
        kval = (kc_base + (kraw & 0xffffffff)) if (kraw >> 48) != 0xffff and kraw != 0 else kraw
        psym = external.get(p_base + offset) or (sym_at_p.get(pval) or [None])[0]
        ksyms = sym_at_k.get(kval) or []
        valid = psym in ksyms
        if psym and ("VoodooGPIO" in psym):
            if any(m in psym for m in ("D0Ev", "D1Ev", "D2Ev")):
                valid = any("IOServiceD" in k for k in ksyms)
            else:
                valid = any(m in psym and any(exp in k for k in ksyms) for m, exp in allowed_overrides.items())
        assert valid, {
            "vtable": vtable_sym,
            "vptr_offset": hex(offset - 16),
            "plugin": psym,
            "kernel": ksyms,
        }
        checked += 1

    # Check exact VoodooGPIO ABI slot +0x850 (raw offset 0x860 from __ZTV symbol)
    slot_850_val = struct.unpack("<Q", read_img(p_data, p_segs, p_base + 0x860, 8))[0]
    slot_850_syms = sym_at_p.get(slot_850_val) or []
    assert expected_extra_slot_850 in slot_850_syms, {
        "vtable": vtable_sym,
        "slot_0x850_actual": slot_850_syms,
        "slot_0x850_expected": expected_extra_slot_850,
    }
    return checked


def main():
    outputs = {}
    outputs["build"] = run(["sh", "build.sh"])

    # Host-side C++ unit tests
    with tempfile.TemporaryDirectory(prefix="voodoogpio-amd-test-") as tmp:
        b_test = str(Path(tmp) / "test_amd_gpio_hw")
        run([
            "clang++", "-arch", "x86_64", "-mmacosx-version-min=11.0",
            "-std=c++14", "-O2", "-Wall", "-Wextra", "-Werror",
            "-I", "src", "tests/test_amd_gpio_hw.cpp", "-o", b_test,
        ])
        outputs["unit_tests"] = run([b_test]).strip()

    binary = ROOT / "build/VoodooGPIO.kext/Contents/MacOS/VoodooGPIO"
    undefined = sorted({l.split()[-1] for l in run(["nm", "-u", str(binary)]).splitlines() if l.strip()})
    defined_global = {
        l.split()[-1]
        for l in run(["nm", "-arch", "x86_64", "-gU", str(binary)]).splitlines()
        if l.strip()
    }

    # Verify zero SSE/AVX/MMX registers in kernel binary
    disasm = run(["otool", "-tvV", str(binary)])
    assert not re.search(r"%(?:[xyz]mm\d+|mm[0-7])\b", disasm), "Forbidden vector/MMX instruction found!"

    # Verify Info.plist & ad-hoc codesign
    info = plistlib.loads((binary.parent.parent / "Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == "org.coolstar.VoodooGPIO"
    assert info["OSBundleCompatibleVersion"] == "1.1"
    assert "AMDI0030" in info["IOKitPersonalities"]["VoodooGPIOAMD"]["IONameMatch"]
    run(["codesign", "--verify", "--strict", str(binary.parent.parent.parent)])

    # Verify VoodooI2C's required symbol (__ZN10VoodooGPIO9metaClassE) is exported
    v2c_undef = {l.split()[-1] for l in run(["nm", "-u", str(VOODOOI2C_BIN)]).splitlines() if "VoodooGPIO" in l}
    assert v2c_undef, "Expected VoodooI2C to reference VoodooGPIO::metaClass"
    missing_for_v2c = sorted(s for s in v2c_undef if s not in defined_global)
    assert not missing_for_v2c, f"Missing VoodooGPIO exports needed by VoodooI2C: {missing_for_v2c}"

    # Audit link symbols & full vtables against live macOS Tahoe BootKernelExtensions.kc
    kc_data, k_segs, k_syms = parse_kc_kernel(KC_DEFAULT)
    missing_link = [s for s in undefined if s not in k_syms]
    assert not missing_link, f"Unresolved kernel symbols: {missing_link}"

    overrides_base = {
        "12getMetaClass": "IOService12getMetaClass",
        "11getWorkLoop": "IOService11getWorkLoop",
    }
    overrides_amd = {
        "12getMetaClass": "IOService12getMetaClass",
        "11getWorkLoop": "IOService11getWorkLoop",
        "5probe": "IOService5probe",
        "5start": "IOService5start",
        "4stop": "IOService4stop",
        "17registerInterrupt": "IOService17registerInterrupt",
        "19unregisterInterrupt": "IOService19unregisterInterrupt",
        "16getInterruptType": "IOService16getInterruptType",
        "15enableInterrupt": "IOService15enableInterrupt",
        "16disableInterrupt": "IOService16disableInterrupt",
        "13setPowerState": "IOService13setPowerState",
    }
    base_slots = read_macho_vtable(
        binary, kc_data, k_segs, k_syms,
        "__ZTV10VoodooGPIO", overrides_base,
        "__ZN10VoodooGPIO22setInterruptTypeForPinEii",
    )
    amd_slots = read_macho_vtable(
        binary, kc_data, k_segs, k_syms,
        "__ZTV13VoodooGPIOAMD", overrides_amd,
        "__ZN13VoodooGPIOAMD22setInterruptTypeForPinEii",
    )

    sha256 = hashlib.sha256(binary.read_bytes()).hexdigest()
    report = {
        "passed": True,
        "version": info["CFBundleVersion"],
        "binary_bytes": binary.stat().st_size,
        "binary_sha256": sha256,
        "undefined_symbols_count": len(undefined),
        "missing_link_symbols": missing_link,
        "voodooi2c_exports_verified": sorted(v2c_undef),
        "tahoe_vtable_slots_VoodooGPIO": base_slots,
        "tahoe_vtable_slots_VoodooGPIOAMD": amd_slots,
        "slot_0x850_verified": True,
        "zero_simd_mmx_verified": True,
        "codesign_verified": True,
        "tests": outputs,
    }
    (ROOT / "build/validation.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
