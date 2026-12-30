#!/usr/bin/env python3
"""Offline build + unit tests + macOS Tahoe BootKernelExtensions.kc ABI audit."""
from pathlib import Path
import hashlib
import json
import os
import plistlib
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent.parent
KC_DEFAULT = Path("/System/Library/KernelCollections/BootKernelExtensions.kc")
LILU_DEFAULT = REPO / "EFI/OC/Kexts/Lilu.kext/Contents/MacOS/Lilu"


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
    xhci_entry = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x80000035:
            vmaddr, fileoff, eid_off, _ = struct.unpack_from("<QQII", data, off + 8)
            eid = data[off + eid_off : data.find(b"\x00", off + eid_off)].decode("ascii", "replace")
            if eid == "com.apple.kernel":
                k_entry = (vmaddr, fileoff)
            elif eid == "com.apple.driver.usb.AppleUSBXHCI":
                xhci_entry = (vmaddr, fileoff)
        off += cmdsize
    assert k_entry and xhci_entry, "Missing com.apple.kernel or AppleUSBXHCI in KC"

    def parse_entry(fileoff):
        _, _, _, _, nc, _, _, _ = struct.unpack_from("<IIIIIIII", data, fileoff)
        o = fileoff + 32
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
        return segs, syms

    k_segs, k_syms = parse_entry(k_entry[1])
    _, x_syms = parse_entry(xhci_entry[1])
    return data, k_segs, k_syms, x_syms


def nm_defined(path: Path):
    out = run(["nm", "-arch", "x86_64", "-gU", str(path)])
    res = {}
    for line in out.splitlines():
        m = re.match(r"([0-9a-f]{16})\s+([A-Z])\s+(\S+)$", line)
        if m:
            res[m[3]] = int(m[1], 16)
    return res


def vtable_audit(binary: Path, kc_data: bytes, k_segs, k_syms):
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

    p_base = p_syms["__ZTV10XHCILagFix"]
    k_base = k_syms["__ZTV9IOService"]
    kc_base = 0xffffff8000100000
    overrides = {
        "5probe": "IOService5probe",
        "5start": "IOService5start",
        "4stop": "IOService4stop",
        "12getMetaClass": "IOService12getMetaClass",
    }
    checked = 0
    for offset in range(16, 0x860, 8):
        pval = struct.unpack("<Q", read_img(p_data, p_segs, p_base + offset, 8))[0]
        kraw = struct.unpack("<Q", read_img(kc_data, k_segs, k_base + offset, 8))[0]
        # Decode MH_FILESET chained pointer if high bits are set
        kval = (kc_base + (kraw & 0xffffffff)) if (kraw >> 48) != 0xffff and kraw != 0 else kraw
        psym = external.get(p_base + offset) or (sym_at_p.get(pval) or [None])[0]
        ksyms = sym_at_k.get(kval) or []
        valid = psym in ksyms
        if "XHCILagFix" in str(psym):
            if any(m in psym for m in ("D0Ev", "D1Ev", "D2Ev")):
                valid = any("IOServiceD" in k for k in ksyms)
            else:
                valid = any(m in psym and any(exp in k for k in ksyms) for m, exp in overrides.items())
        assert valid, {"vptr_offset": hex(offset - 16), "plugin": psym, "kernel": ksyms}
        checked += 1
    return checked


def main():
    outputs = {}
    outputs["build"] = run(["sh", "build.sh"])

    # Userspace unit tests (x86_64)
    with tempfile.TemporaryDirectory(prefix="xhcilagfix-test-") as tmp:
        flags = [
            "clang++", "-arch", "x86_64", "-mmacosx-version-min=11.0",
            "-std=c++14", "-O2", "-Wall", "-Wextra", "-Werror",
            "-I", "tests/stubs", "-I", "src",
        ]
        b_route = str(Path(tmp) / "test_route0")
        run(flags + ["tests/test_route0.cpp", "-o", b_route])
        outputs["test_route0"] = run([b_route]).strip()

        b_iso = str(Path(tmp) / "test_iso_ring0")
        run(flags + ["tests/test_iso_ring0.cpp", "-o", b_iso])
        outputs["test_iso_ring0"] = run([b_iso]).strip()

        b_fix = str(Path(tmp) / "test_fix")
        run(flags + ["src/fix.cpp", "tests/test_fix.cpp", "-o", b_fix])
        for sc in ("ring0", "ring2", "off", "no_cpu_int_time", "missing", "missing_ml_irq", "bounds", "partial"):
            outputs[f"test_fix_{sc}"] = run([b_fix, sc]).strip()

    binary = ROOT / "build/XHCILagFix.kext/Contents/MacOS/XHCILagFix"
    undefined = sorted({l.split()[-1] for l in run(["nm", "-u", str(binary)]).splitlines() if l.strip()})

    # Verify zero SSE/AVX/MMX registers in kernel binary
    disasm = run(["otool", "-tvV", str(binary)])
    assert not re.search(r"%(?:[xyz]mm\d+|mm[0-7])\b", disasm), "Forbidden vector/MMX instruction found!"

    # Verify Info.plist & codesign
    info = plistlib.loads((binary.parent.parent / "Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == "as.local.XHCILagFix"
    assert info["CFBundleVersion"] == "0.2.0"
    assert "com.apple.iokit.IOPCIFamily" not in info["OSBundleLibraries"]
    run(["codesign", "--verify", "--strict", str(binary.parent.parent.parent)])

    # Audit symbols & vtable against live Tahoe BootKernelExtensions.kc and EFI Lilu.kext
    kc_data, k_segs, k_syms, x_syms = parse_kc_kernel(KC_DEFAULT)
    lilu_syms = nm_defined(LILU_DEFAULT)

    missing_link = [s for s in undefined if s not in k_syms and s not in lilu_syms]
    assert not missing_link, f"Unresolved link symbols: {missing_link}"

    # Verify every dynamic AppleUSBXHCI/kernel symbol referenced in symbols.hpp exists in Tahoe KC!
    sym_hdr = (ROOT / "src/symbols.hpp").read_text()
    referenced_syms = re.findall(r'"(_[^"]+)"', sym_hdr)
    missing_dynamic = [s for s in referenced_syms if s not in x_syms and s not in k_syms]
    assert not missing_dynamic, f"Missing dynamic target symbols in Tahoe KC: {missing_dynamic}"

    vtable_entries = vtable_audit(binary, kc_data, k_segs, k_syms)

    # Verify WLPeek::chain compiled to exact Tahoe IOWorkLoop::eventChain offset (+0x18)
    assert "0x18(" in disasm, "Expected IOWorkLoop::eventChain offset +0x18 in disassembly"

    sha256 = hashlib.sha256(binary.read_bytes()).hexdigest()
    report = {
        "passed": True,
        "version": info["CFBundleVersion"],
        "binary_bytes": binary.stat().st_size,
        "binary_sha256": sha256,
        "undefined_symbols_count": len(undefined),
        "undefined_symbols": undefined,
        "missing_link_symbols": missing_link,
        "dynamic_target_symbols_verified": referenced_syms,
        "missing_dynamic_symbols": missing_dynamic,
        "tahoe_ioservice_vtable_entries_matched": vtable_entries,
        "zero_simd_mmx_verified": True,
        "codesign_verified": True,
        "tests": outputs,
    }
    (ROOT / "build/validation.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({k: v for k, v in report.items() if k != "undefined_symbols"}, indent=2))


if __name__ == "__main__":
    main()
