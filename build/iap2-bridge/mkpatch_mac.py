#!/usr/bin/env python3
"""Build the vbtd-51 SPP receive-tap patch and the octal blobs the car script writes.

Usage: python3 -I mkpatch_mac.py <stock vbtd-51> <out patched file> <out blobs.sh> [VAR_PREFIX]

Patches (vbtd-51 .text has VA == file offset, checked below):
  260128 (55e21d07…):
    0x490ec0  VBTSppReceivedDataCfm -> `ret` (it is already a no-op for real events), cave follows
    0x490ec1  cave.s, linked at that address
    0x7864e0  BrcmSpp_uipc_cback: `push r15; push r14; push r13` -> `jmp cave; nop`
    0x7824ee  BrcmSppRxOpenEvt: `call UIPC_Open_Client` -> `call open_kick`
  260820 (36276845…):
    0x490f20  VBTSppReceivedDataCfm -> `ret`, cave at 0x490f21
    0x786540  BrcmSpp_uipc_cback -> `jmp cave; nop`
    0x78254e  BrcmSppRxOpenEvt: `call UIPC_Open_Client` -> `call open_kick`
  260128 vbtd-63 (c56b68fd…): same 260128 rootfs, the EV6's active Bluetooth daemon. Identical
  function shapes to vbtd-51 (VBTSppReceivedDataCfm still 853 bytes, uipc_cback prologue
  `41 57 41 56 41 55`); all addresses resolved from the binary's own dynamic symbol table and
  cross-checked by disassembly:
    0x491c90  VBTSppReceivedDataCfm -> `ret`, cave at 0x491c91
    0x7884f0  BrcmSpp_uipc_cback -> `jmp cave; nop`
    0x7844fe  BrcmSppRxOpenEvt: `call UIPC_Open_Client` -> `call open_kick`
"""
import glob
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile


def find_tool(env_var, name):
    override = os.environ.get(env_var)
    if override:
        return override
    # Prefer Homebrew LLVM over macOS /usr/bin/clang (Apple clang cannot target x86_64-linux-gnu ELF).
    for pattern in (
        f"/opt/homebrew/opt/llvm/bin/{name}",
        f"/opt/homebrew/opt/llvm@*/bin/{name}",
        f"/usr/local/opt/llvm/bin/{name}",
        f"/usr/local/opt/llvm@*/bin/{name}",
    ):
        matches = sorted(glob.glob(pattern), reverse=True)
        if matches:
            return matches[0]
    found = shutil.which(name)
    if found:
        return found
    sys.exit(f"missing tool '{name}' (install llvm or set {env_var})")


CLANG = find_tool("CLANG", "clang")
OBJCOPY = find_tool("OBJCOPY", "llvm-objcopy")
NM = find_tool("NM", "llvm-nm")
ZIG = os.environ.get("ZIG", "zig")


PROFILES = {
    "55e21d077082e97f56fb113a1d3b216c0f2e63aa02fc4cd754a6593bc6cec9e0": {
        "build": "260128",
        "text_va": 0x325F40,
        "text_off": 0x325F40,
        "rdcfm": 0x490EC0,
        "cave": 0x490EC1,
        "cave_room": 853 - 1,
        "hook": 0x7864E0,
        "hook_orig": bytes.fromhex("415741564155"),
        "rdcfm_orig0": 0x41,  # push r13 (first byte of the stub's prologue)
        "open_call": 0x7824EE,
        "syms": {
            "UIPC_OPEN": 0x922880,
            "UIPC_READ": 0x923020,
            "UIPC_IOCTL": 0x9231B0,
            "SPP_SEND": 0x786D50,
            "CON_OF_UIPC": 0x77E520,
            "PTHREAD_CREATE": 0x324CB0,
            "USLEEP": 0x3259D0,
            "RESUME": 0x7864E6,
        },
    },
    "36276845dce4d3ff0e7236d30b6e011762f57a3333e22708b37ada248b630b16": {
        "build": "260820",
        "text_va": 0x325FA0,
        "text_off": 0x325FA0,
        "rdcfm": 0x490F20,
        "cave": 0x490F21,
        "cave_room": 853 - 1,
        "hook": 0x786540,
        "hook_orig": bytes.fromhex("415741564155"),
        "rdcfm_orig0": 0x41,  # push r13 (first byte of the stub's prologue)
        "open_call": 0x78254E,
        "syms": {
            "UIPC_OPEN": 0x9228D0,
            "UIPC_READ": 0x923070,
            "UIPC_IOCTL": 0x923200,
            "SPP_SEND": 0x786DB0,
            "CON_OF_UIPC": 0x77E580,
            "PTHREAD_CREATE": 0x324D10,
            "USLEEP": 0x325A30,
            "RESUME": 0x786546,
        },
    },
    "c56b68fdd35b16b95688ab54a48ffb9f18034d925c057e86f8b9fe304f8b26b9": {
        "build": "260128-vbtd63",
        "text_va": 0x326BD0,
        "text_off": 0x326BD0,
        "rdcfm": 0x491C90,
        "cave": 0x491C91,
        "cave_room": 853 - 1,
        "hook": 0x7884F0,
        "hook_orig": bytes.fromhex("415741564155"),
        "rdcfm_orig0": 0x41,  # push r13 (first byte of the stub's prologue)
        "open_call": 0x7844FE,
        "syms": {
            "UIPC_OPEN": 0x92DD10,
            "UIPC_READ": 0x92E520,
            "UIPC_IOCTL": 0x92E6E0,
            "SPP_SEND": 0x788D50,
            "CON_OF_UIPC": 0x780550,
            "PTHREAD_CREATE": 0x325940,
            "USLEEP": 0x326660,
            "RESUME": 0x7884F6,
        },
    },
}


def rel32(src, dst):
    return (dst - (src + 5)).to_bytes(4, "little", signed=True)


def build_cave(src, cave_addr, sym_overrides):
    """macOS port: clang assembles, lld links; absolute call/jmp operands become
    5-byte placeholders whose rel32 is patched in afterwards."""
    text = open(src).read()
    sets = dict(re.findall(r'^\s*\.set\s+(\w+)\s*,\s*(0x[0-9a-fA-F]+|\d+)', text, re.M))
    for k, v in sym_overrides.items():
        sets[k] = f"0x{v:x}"
    rels = []
    out = []
    for line in text.splitlines():
        sm = re.match(r'^(\s*\.set\s+)(\w+)(\s*,\s*)(0x[0-9a-fA-F]+|\d+)(.*)$', line)
        if sm and sm.group(2) in sym_overrides:
            out.append(f"{sm.group(1)}{sm.group(2)}{sm.group(3)}0x{sym_overrides[sm.group(2)]:x}{sm.group(5)}")
            continue
        m = re.match(r'^(\s*)(call|jmp)\s+(\w+)\s*(?:#.*)?$', line)
        if m and m.group(3) in sets:
            op = 0xE8 if m.group(2) == "call" else 0xE9
            lab = "cprel%d" % len(rels)
            out.append("%s%s:" % (m.group(1), lab))
            out.append("%s.byte 0x%02X" % (m.group(1), op))
            out.append("%s.zero 4" % m.group(1))
            rels.append((lab, int(sets[m.group(3)], 0)))
        else:
            out.append(line)
    with tempfile.TemporaryDirectory() as d:
        src2 = os.path.join(d, "cave_mac.s")
        with open(src2, "w", encoding="utf-8") as f:
            f.write("\n".join(out) + "\n")
        obj, obj1, elf, binp = (os.path.join(d, n) for n in ("c.o", "c1.o", "c.elf", "c.bin"))
        subprocess.run([CLANG, "-target", "x86_64-linux-gnu", "-c", "-o", obj, src2], check=True)
        subprocess.run([OBJCOPY, "--set-section-alignment", ".text=1", obj, obj1], check=True)
        subprocess.run([ZIG, "ld.lld", "--section-start=.text=0x%x" % cave_addr, "-e", "_start", "-o", elf, obj1], check=True)
        nm = subprocess.run([NM, elf], check=True, capture_output=True, text=True).stdout
        syms = {p[2]: int(p[0], 16) for p in (l.split() for l in nm.splitlines()) if len(p) == 3}
        subprocess.run([OBJCOPY, "-O", "binary", "-j", ".text", elf, binp], check=True)
        cave = bytearray(open(binp, "rb").read())
    for lab, tgt in rels:
        a = syms.pop(lab)
        off = a - cave_addr
        cave[off + 1:off + 5] = ((tgt - (a + 5)) & 0xFFFFFFFF).to_bytes(4, "little")
    return bytes(cave), syms


def octal(b):
    return "".join(f"\\{x:03o}" for x in b)


def main():
    if len(sys.argv) not in (4, 5):
        sys.exit(f"usage: {sys.argv[0]} <stock vbtd-51> <out patched file> <out blobs.sh> [VAR_PREFIX]")
    stock, out, blobs = sys.argv[1:4]
    prefix = sys.argv[4] if len(sys.argv) == 5 else "VBTD"
    data = bytearray(open(stock, "rb").read())
    sha = hashlib.sha256(data).hexdigest()
    prof = PROFILES.get(sha)
    if prof is None:
        known = ", ".join(f"{v['build']} ({k[:16]}...)" for k, v in PROFILES.items())
        sys.exit(f"stock sha mismatch: {sha} (supported: {known})")

    text_va, text_off = prof["text_va"], prof["text_off"]
    rdcfm, cave_addr, cave_room = prof["rdcfm"], prof["cave"], prof["cave_room"]
    hook, hook_orig = prof["hook"], prof["hook_orig"]
    rdcfm_orig0 = prof["rdcfm_orig0"]
    open_call = prof["open_call"]
    uipc_open = prof["syms"]["UIPC_OPEN"]

    if text_va != text_off:
        sys.exit("text VA != file offset")
    if data[hook:hook + 6] != hook_orig:
        sys.exit(f"hook site not stock: {data[hook:hook + 6].hex()}")
    if data[rdcfm] != rdcfm_orig0:
        sys.exit(f"stub site not stock: {data[rdcfm]:02x}")
    open_orig = b"\xe8" + rel32(open_call, uipc_open)
    if data[open_call:open_call + 5] != open_orig:
        sys.exit(f"open call site not stock: {data[open_call:open_call + 5].hex()}")

    cave, syms = build_cave(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "cave.s"),
        cave_addr,
        prof["syms"],
    )
    if len(cave) > cave_room:
        sys.exit(f"cave {len(cave)} > room {cave_room}")
    if syms.get("_start") != cave_addr:
        sys.exit(f"_start linked at {syms.get('_start')}, expected {cave_addr:#x}")
    kick = syms["open_kick"]

    patches = [
        (rdcfm, b"\xc3" + cave),
        (hook, b"\xe9" + rel32(hook, cave_addr) + b"\x90"),
        (open_call, b"\xe8" + rel32(open_call, kick)),
    ]
    for off, b in patches:
        data[off:off + len(b)] = b
    open(out, "wb").write(data)
    psha = hashlib.sha256(data).hexdigest()

    with open(blobs, "w") as f:
        f.write("# generated by patch/mkpatch.py - do not edit\n")
        f.write(f"{prefix}_STOCK_SHA={sha}\n{prefix}_PATCHED_SHA={psha}\n{prefix}_NPATCH={len(patches)}\n")
        for i, (off, b) in enumerate(patches):
            f.write(f"{prefix}_P{i}_OFF={off}\n{prefix}_P{i}_LEN={len(b)}\n{prefix}_P{i}_HEX='{octal(b)}'\n")
    print(f"[{prof['build']}] cave {len(cave)} bytes at 0x{cave_addr:x}, open_kick at 0x{kick:x}; patched sha {psha}")


main()
