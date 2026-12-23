"""Prepare a locally rebuilt USB Wi-Fi module for the EV6 kernel loader."""
import hashlib
from pathlib import Path
import struct
import sys


def layout(data):
    """Check observable struct module size and callback positions."""
    off = struct.unpack_from('<Q', data, 40)[0]
    size, n, strings = struct.unpack_from('<HHH', data, 58)
    sections = [struct.unpack_from('<IIQQQQIIQQ', data, off + i * size) for i in range(n)]
    start = sections[strings][4]
    length, fields = None, []
    for s in sections:
        pos = start + s[0]
        name = data[pos:data.index(0, pos)]
        if name == b'.gnu.linkonce.this_module':
            length = s[5]
        if name == b'.rela.gnu.linkonce.this_module':
            fields = sorted(r[0] for r in struct.iter_unpack('<QQq', data[s[4]:s[4]+s[5]]))
    return length, fields


def compat(data):
    # Before upstream Linux b21ebf2fb4cd, x86-64 didn't recognize the
    # newer PLT32 label for a PC-relative branch. Kernel modules have no PLT.
    if data[:6] != b'\x7fELF\x02\x01' or struct.unpack_from('<HH', data, 16) != (1,62):
        raise ValueError('Expected little-endian x86-64 relocatable object')
    if b'vermagic=4.1.27-abl SMP mod_unload \0' not in data:
        raise ValueError('Unexpected kernel release or build options')
    buf=bytearray(data)
    offset=struct.unpack_from('<Q',data,40)[0]
    size,n=struct.unpack_from('<HH',data,58)
    count=0
    for i in range(n):
        s=struct.unpack_from('<IIQQQQIIQQ',data,offset+i*size)
        if s[1] == 2 and any(sym[3] == 0xfff2 for sym in struct.iter_unpack('<IBBHQQ',data[s[4]:s[4]+s[5]])):
            raise ValueError('Unallocated COMMON symbols')
        if s[1]!=4: # SHT_RELA
            continue
        if s[9]!=24 or s[5]%24:
            raise ValueError('Bad relocation table')
        for r in range(s[4],s[4]+s[5],24):
            kind=struct.unpack_from('<I',data,r+8)[0]
            if kind==4:
                struct.pack_into('<I',buf,r+8,2)
                count+=1
            elif kind not in (0,1,2,10,11):
                raise ValueError(f'Unsupported relocation {kind}')
    return buf,count


if __name__ == "__main__":
    src, dest = map(Path, sys.argv[1:])
    data, count = compat(src.read_bytes())
    # Library modules have no module_init or module_exit callback.
    libraries = {"crc-ccitt", "rt2x00lib", "rt2x00usb", "rt2800lib"}
    offsets = [] if src.name.split(".")[0] in libraries else [304, 488]
    if layout(data) != (504, offsets):
        raise ValueError("Unexpected module layout")
    dest.write_bytes(data)
    print(f"{count} PLT32 branches converted, SHA-256 {hashlib.sha256(data).hexdigest()}")
