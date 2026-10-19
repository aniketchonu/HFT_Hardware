#!/usr/bin/env python3
"""
build_sw.py - compile a C program in sw/programs/<name>/ into BRAM images.

    python scripts/build_sw.py smoke          # one program
    python scripts/build_sw.py --all          # every folder in sw/programs

Output in build/<name>/:
    <name>.elf   the compiled program
    <name>.dis   disassembly (read this when debugging the core)
    imem.hex     I-BRAM contents, one 32-bit word per line ($readmemh)
    dmem.hex     D-BRAM contents (.rodata + the saved copy of .data), one 32-bit word per line

Every program is linked with sw/lib/crt0.S (start-up code) and the C files in
sw/lib/ (string.c, printf.c: our small C library, see sw/lib/libc.h). Functions a
program doesn't use are dropped by the linker (-ffunction-sections, --gc-sections).

Compiler: the first one found of
    riscv-none-elf-gcc (xPack, easiest on Windows), riscv64-unknown-elf-gcc,
    riscv32-unknown-elf-gcc, or clang with ld.lld.
Set RISCV_PREFIX (e.g. "riscv-none-elf-") to force a particular GCC.

The ELF is turned into hex by our own small reader below, so objcopy is not
needed. It also checks that code is only in I-BRAM, data only in D-BRAM, and
that no compressed (16-bit) instructions slipped in. Each loaded part goes to its
load address: for .data that is the saved copy, which crt0.S copies over .data at
every start (see sw/lib/linker.ld).
"""
import argparse
import os
import shutil
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "model"))
import hw_defs as H  # noqa: E402

LIB = ROOT / "sw/lib"
MARCH = "rv32im_zicsr"
COMMON_FLAGS = [f"-march={MARCH}", "-mabi=ilp32", "-std=gnu99", "-O2", "-g", "-ffreestanding", "-fno-builtin",
                "-nostdlib", "-Wall", "-Wextra", "-ffunction-sections", "-fdata-sections", "-Wl,--gc-sections",
                f"-I{LIB}", f"-T{LIB / 'linker.ld'}"]
# GCC only: stop GCC from turning the loops inside memset/memcpy into calls to memset/memcpy
GCC_FLAGS = ["-fno-tree-loop-distribute-patterns"]


def find_toolchain():
    forced = os.environ.get("RISCV_PREFIX")
    prefixes = [forced] if forced else ["riscv-none-elf-", "riscv64-unknown-elf-", "riscv32-unknown-elf-"]
    for p in prefixes:
        if shutil.which(p + "gcc"):
            return {"kind": "gcc", "cc": p + "gcc", "objdump": p + "objdump"}
    if shutil.which("clang") and shutil.which("ld.lld"):
        od = shutil.which("llvm-objdump") or next((shutil.which(f"llvm-objdump-{v}") for v in range(20, 13, -1)
                                                   if shutil.which(f"llvm-objdump-{v}")), None)
        return {"kind": "clang", "cc": "clang", "objdump": od}
    sys.exit("No RISC-V compiler found. Install xPack riscv-none-elf-gcc (Windows) or "
             "gcc-riscv64-unknown-elf (Linux), or set RISCV_PREFIX.")


def compile_program(name, tc, out_dir):
    src_dir = ROOT / "sw/programs" / name
    sources = sorted(src_dir.glob("*.c")) + sorted(src_dir.glob("*.S"))
    if not sources:
        sys.exit(f"no .c or .S files in {src_dir}")
    out_dir.mkdir(parents=True, exist_ok=True)
    elf = out_dir / f"{name}.elf"
    lib_sources = sorted(LIB.glob("*.c"))          # our small C library (string.c, printf.c)
    cmd = ([tc["cc"]] + COMMON_FLAGS + [str(LIB / "crt0.S")] + [str(s) for s in lib_sources]
           + [str(s) for s in sources] + ["-o", str(elf)])
    if tc["kind"] == "gcc":
        cmd[1:1] = GCC_FLAGS
        cmd += ["-nostartfiles", "-lgcc"]
    else:
        cmd[1:1] = ["--target=riscv32-unknown-elf", "-fuse-ld=lld"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(" ".join(cmd))
        print(r.stdout + r.stderr)
        sys.exit(f"compile failed for {name}")
    if r.stderr.strip():
        print(r.stderr.strip())
    if tc["objdump"]:
        dis = subprocess.run([tc["objdump"], "-d", "-S", str(elf)], capture_output=True, text=True).stdout
        (out_dir / f"{name}.dis").write_text(dis)
    return elf


def read_elf_segments(elf_path):
    """Return (entry, [(vaddr, paddr, bytes, memsz, flags)]) for every PT_LOAD segment.
    vaddr is where the program uses it, paddr where its bytes are stored (load address)."""
    data = Path(elf_path).read_bytes()
    if data[:4] != b"\x7fELF" or data[4] != 1 or data[5] != 1:
        raise ValueError("not a 32-bit little-endian ELF")
    (e_type, e_machine, _, e_entry, e_phoff, _, _, _, e_phentsize, e_phnum) = struct.unpack_from(
        "<HHIIIIIHHH", data, 16)
    if e_machine != 243:
        raise ValueError("ELF is not RISC-V")
    segs = []
    for i in range(e_phnum):
        p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, _ = struct.unpack_from(
            "<IIIIIIII", data, e_phoff + i * e_phentsize)
        if p_type == 1 and p_memsz:
            segs.append((p_vaddr, p_paddr, data[p_offset:p_offset + p_filesz], p_memsz, p_flags))
    return e_entry, segs


def elf_to_images(elf_path):
    entry, segs = read_elf_segments(elf_path)
    if entry != H.MEM_IMEM_BASE:
        raise ValueError(f"entry point is 0x{entry:08X}, must be 0x{H.MEM_IMEM_BASE:08X}")
    imem = bytearray()
    dmem = bytearray()

    def inside(base, size, start, length):
        return base <= start and start + length <= base + size

    for vaddr, paddr, blob, memsz, flags in segs:
        end = vaddr + memsz
        if paddr != vaddr and not (inside(H.MEM_DMEM_BASE, H.MEM_DMEM_BYTES, vaddr, memsz)
                                   and inside(H.MEM_DMEM_BASE, H.MEM_DMEM_BYTES, paddr, len(blob))):
            raise ValueError(f"segment 0x{vaddr:08X} with load address 0x{paddr:08X}: both must be in D-BRAM")
        if H.MEM_IMEM_BASE <= vaddr and end <= H.MEM_IMEM_BASE + H.MEM_IMEM_BYTES:
            if not flags & 1:
                raise ValueError(f"non-executable segment at 0x{vaddr:08X} landed in I-BRAM")
            img, base = imem, H.MEM_IMEM_BASE
        elif H.MEM_DMEM_BASE <= vaddr and end <= H.MEM_DMEM_BASE + H.MEM_DMEM_BYTES:
            if flags & 1:
                raise ValueError(f"executable segment at 0x{vaddr:08X} landed in D-BRAM")
            img, base = dmem, H.MEM_DMEM_BASE
        else:
            raise ValueError(f"segment 0x{vaddr:08X}..0x{end:08X} is outside I-BRAM and D-BRAM")
        if not blob:                             # only .bss: nothing to store
            continue
        off = paddr - base                       # bytes go to the load address (saved copy for .data)
        if len(img) < off + len(blob):
            img.extend(b"\0" * (off + len(blob) - len(img)))
        img[off:off + len(blob)] = blob          # .bss (memsz > filesz) stays out: crt0 clears it
                                                 # .data's run address stays 0: crt0 copies it in
    for img in (imem, dmem):
        img.extend(b"\0" * (-len(img) % 4))
    words_i = list(struct.unpack(f"<{len(imem) // 4}I", imem))
    words_d = list(struct.unpack(f"<{len(dmem) // 4}I", dmem))
    for i, w in enumerate(words_i):
        if w and (w & 3) != 3:
            raise ValueError(f"compressed or bad instruction 0x{w:08X} at 0x{4 * i:08X} (need -march without C)")
    return words_i, words_d


def write_hex(words, path):
    with open(path, "w", newline="\n") as f:
        for w in words:
            f.write(f"{w:08X}\n")


def build(name, tc=None):
    tc = tc or find_toolchain()
    out_dir = ROOT / "build" / name
    elf = compile_program(name, tc, out_dir)
    imem, dmem = elf_to_images(elf)
    write_hex(imem, out_dir / "imem.hex")
    write_hex(dmem, out_dir / "dmem.hex")
    print(f"built {name}: {len(imem) * 4} bytes code, {len(dmem) * 4} bytes data "
          f"({tc['cc']}) -> build/{name}/")
    return out_dir


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("programs", nargs="*")
    ap.add_argument("--all", action="store_true")
    a = ap.parse_args()
    names = sorted(p.name for p in (ROOT / "sw/programs").iterdir() if p.is_dir()) if a.all else a.programs
    if not names:
        ap.error("give a program name or --all")
    tc = find_toolchain()
    for n in names:
        build(n, tc)


if __name__ == "__main__":
    main()
