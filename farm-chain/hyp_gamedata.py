#!/usr/bin/env python3
"""Show or change the game install paths HoYoPlay keeps in its gamedata.dat (an MMKV file).

  hyp_gamedata.py <gamedata.dat> show
  hyp_gamedata.py <gamedata.dat> move <old-prefix> <new-prefix>    e.g. 'Z:\\home\\me\\Games\\' 'G:\\'

Why: under Wine, free space asked for a drive root (Z:\\ = /) comes back as the size of /dev/shm
(~8 GB), and HoYoPlay checks the root of the game's drive before an update ("磁盘空间不足"). A drive
letter whose root is the Games folder reports the real free space, so the games are moved to it here.
HoYoPlay must not be running (it keeps the file mapped). Backups: <file>.bak and <file>.crc.bak.

MMKV layout: <file> = uint32 used size, then varint item-count placeholder, then (varint key length,
key, varint value length, value) records, appended on each write (the last one of a key wins); a string
value is itself varint length + UTF-8. <file>.crc = uint32 CRC32 of the used bytes, version, sequence,
16-byte IV, uint32 used size, then the "last confirmed" size and CRC32.
"""
import json
import shutil
import struct
import sys
import zlib


def varint(b: bytes, i: int) -> tuple[int, int]:
    r = s = 0
    while True:
        x = b[i]; i += 1; r |= (x & 0x7f) << s; s += 7
        if x < 0x80:
            return r, i


def enc(n: int) -> bytes:
    out = bytearray()
    while True:
        out.append((n & 0x7f) | (0x80 if n > 0x7f else 0)); n >>= 7
        if not n:
            return bytes(out)


def load(path: str):
    data, meta = open(path, 'rb').read(), open(path + '.crc', 'rb').read()
    size = struct.unpack('<I', data[:4])[0]
    body = data[4:4 + size]
    if zlib.crc32(body) != struct.unpack('<I', meta[:4])[0]:
        sys.exit(f'{path}: CRC mismatch, not touching it (is HoYoPlay running?)')
    _, i = varint(body, 0)
    head, items = body[:i], {}
    while i < len(body):
        kl, i = varint(body, i); k = body[i:i + kl].decode(); i += kl
        vl, i = varint(body, i); v = body[i:i + vl]; i += vl
        items.pop(k, None); items[k] = v   # last write wins, keep its order
    return data, meta, head, items


def text(v: bytes) -> str:
    n, j = varint(v, 0)
    return v[j:j + n].decode()


path, cmd = sys.argv[1], sys.argv[2]
data, meta, head, items = load(path)
keys = ('installPath', 'persistentInstallPath')

if cmd == 'show':
    for k, v in items.items():
        try:
            d = json.loads(text(v))
        except ValueError:
            continue
        if any(d.get(f) for f in keys):
            print(k, *(f'{f}={d.get(f)}' for f in keys))
    sys.exit(0)

if cmd != 'move' or len(sys.argv) != 5:
    sys.exit(__doc__)
old, new = sys.argv[3], sys.argv[4]
changed = []
for k, v in list(items.items()):
    try:
        d = json.loads(text(v))
    except ValueError:
        continue
    s = text(v)
    for f in keys:
        p = d.get(f)
        if isinstance(p, str) and p.lower().startswith(old.lower()):
            # edit the JSON text itself, so everything else stays byte-for-byte the same
            s = s.replace(json.dumps({f: p}, separators=(',', ':'))[1:-1],
                          json.dumps({f: new + p[len(old):]}, separators=(',', ':'))[1:-1], 1)
            changed.append(f'{k}.{f}: {p} -> {new + p[len(old):]}')
    raw = s.encode()
    items[k] = enc(len(raw)) + raw
if not changed:
    print('nothing to change'); sys.exit(0)

body = head + b''.join(enc(len(k.encode())) + k.encode() + enc(len(v)) + v for k, v in items.items())
size = len(body)
file_size = max(len(data), -(-(4 + size) // 4096) * 4096)
crc = zlib.crc32(body)
shutil.copy2(path, path + '.bak'); shutil.copy2(path + '.crc', path + '.crc.bak')
m = bytearray(meta)
struct.pack_into('<I', m, 0, crc)
struct.pack_into('<I', m, 28, size)
struct.pack_into('<II', m, 32, size, crc)   # last confirmed size + CRC
open(path, 'wb').write((struct.pack('<I', size) + body).ljust(file_size, b'\0'))
open(path + '.crc', 'wb').write(bytes(m))
load(path)  # re-read: checks the CRC we wrote
print('\n'.join(changed))
