#!/usr/bin/env python3
"""Decode the phone's vehicle-state packages collected by the listen test (collected/vs-0.bin, vs-1.bin).

Each record is one package as the shim got it after decryption:
  [size u32 BE, header included][kind 4][0 x8][type 4][reply token u64 BE][0 x4][body]
The body is OPACK: {pluginID, pluginData: <OPACK bytes>} (LIVI livi-cp vehicle_state.rs); pluginData is
decoded too. OPACK decoding follows LIVI's opack.rs (Based on LIVI by Lasse Heitgres,
https://github.com/f-io/LIVI, GPL-3.0-or-later).

  usage: vs-decode.py collected/vs-0.bin [collected/vs-1.bin ...]
"""
import json
import struct
import sys
import uuid


class Opack:
    def __init__(self, buf):
        self.buf, self.at, self.seen, self.depth = buf, 0, [], 0

    def take(self, n):
        if self.at + n > len(self.buf):
            raise ValueError("truncated")
        b = self.buf[self.at:self.at + n]
        self.at += n
        return b

    def unsigned(self, w):
        return int.from_bytes(self.take(w), "little")

    def remember(self, v):
        self.seen.append(v)
        return v

    def length(self, tag, base):
        n = tag - base
        return n if n <= 0x20 else self.unsigned(n - 0x20)

    def value(self):
        self.depth += 1
        if self.depth > 64:
            raise ValueError("too deep")
        try:
            return self.item()
        finally:
            self.depth -= 1

    def item(self):
        tag = self.take(1)[0]
        if tag == 0x01:
            return True
        if tag == 0x02:
            return False
        if tag == 0x04:
            return None
        if tag == 0x05:
            return self.remember(str(uuid.UUID(bytes=bytes(self.take(16)))))
        if tag in (0x06, 0x36):
            return self.remember(struct.unpack("<d", self.take(8))[0])
        if tag == 0x35:
            return self.remember(struct.unpack("<f", self.take(4))[0])
        if 0x08 <= tag < 0x30:
            return tag - 0x08
        if 0x30 <= tag <= 0x33:
            w = 1 << (tag - 0x30)
            return self.remember(int.from_bytes(self.take(w), "little", signed=True))
        if 0x40 <= tag <= 0x64:
            return self.remember(self.take(self.length(tag, 0x40)).decode("utf-8", "replace"))
        if 0x70 <= tag <= 0x94:
            return self.remember(bytes(self.take(self.length(tag, 0x70))))
        if 0xA0 <= tag <= 0xC0:
            return self.seen[tag - 0xA0]
        if 0xC1 <= tag <= 0xC4:
            return self.seen[self.unsigned(tag - 0xC0)]
        if 0xD0 <= tag <= 0xDF:
            count = None if tag == 0xDF else tag - 0xD0
            items = []
            while count is None or len(items) < count:
                if count is None and self.buf[self.at:self.at + 1] == b"\x03":
                    self.at += 1
                    break
                items.append(self.value())
            return items
        if 0xE0 <= tag <= 0xEF:
            count = None if tag == 0xEF else tag - 0xE0
            out = []
            while count is None or len(out) < count:
                if count is None and self.buf[self.at:self.at + 1] == b"\x03":
                    self.at += 1
                    break
                k = self.value()
                out.append((k, self.value()))
            return out
        raise ValueError(f"tag 0x{tag:02x} at {self.at - 1}")


def opack(buf):
    try:
        return Opack(buf).value()
    except (ValueError, IndexError) as e:
        return {"<not OPACK>": str(e), "hex": buf[:64].hex()}


def show(v):
    """JSON-friendly: dicts as objects when the keys allow it, nested OPACK data decoded"""
    if isinstance(v, list) and v and all(isinstance(e, tuple) for e in v):
        out = {}
        for k, x in v:
            key = k if isinstance(k, str) else repr(k)
            if key == "pluginData" and isinstance(x, (bytes, bytearray)):
                out[key] = show(opack(x))
            else:
                out[key] = show(x)
        return out
    if isinstance(v, list):
        return [show(x) for x in v]
    if isinstance(v, (bytes, bytearray)):
        return {"data": v.hex()} if len(v) <= 64 else {"data": v[:64].hex() + "...", "len": len(v)}
    if isinstance(v, dict):
        return {k: show(x) for k, x in v.items()}
    return v


def main():
    for path in sys.argv[1:]:
        buf = open(path, "rb").read()
        at, n = 0, 0
        print(f"== {path} ({len(buf)} bytes)")
        while at + 32 <= len(buf):
            size = int.from_bytes(buf[at:at + 4], "big")
            if size < 32 or at + size > len(buf):
                print(f"   bad package size {size} at {at}")
                break
            h = buf[at:at + size]
            n += 1
            kind = h[4:8].decode("ascii", "replace")
            typ = h[16:20].decode("ascii", "replace")
            token = int.from_bytes(h[20:28], "big")
            print(f"-- #{n} kind {kind!r} type {typ!r} token {token:016x} body {size - 32} B")
            if size > 32:
                print(json.dumps(show(opack(h[32:])), indent=1, ensure_ascii=False, default=str))
            at += size


if __name__ == "__main__":
    main()
