"""savediff.py - compare two Code Vein saves (UE4 GVAS SaveGame files) property by property.

Usage:
  python -I tools/savediff.py <old .sav> <new .sav> [--all] [--grep TEXT] [--pairs]
  python -I tools/savediff.py <one .sav> --dump [--grep TEXT]
  python -I tools/savediff.py <one .sav> [<more .sav> ...] --where      (where each save puts the character, one line each)

The save is the engine's own tagged property format. Every property is read into a flat list of "path = value" entries;
structs and arrays of structs are opened, maps are opened when their key and value types are simple, anything else is
kept as a short hash of its bytes (so a change still shows). Read-only: the files are never written.
Made 12-13 for the release priority "verify the guest's saving": copy a guest's save before and after a session, then
compare (story flags, items, level, blood codes show up as changed paths).
"""
import struct
import sys
import hashlib


class Reader:
    def __init__(self, data, pos=0, end=None):
        self.d = data
        self.p = pos
        self.end = len(data) if end is None else end

    def u8(self):
        v = self.d[self.p]
        self.p += 1
        return v

    def i32(self):
        v = struct.unpack_from('<i', self.d, self.p)[0]
        self.p += 4
        return v

    def u32(self):
        v = struct.unpack_from('<I', self.d, self.p)[0]
        self.p += 4
        return v

    def i64(self):
        v = struct.unpack_from('<q', self.d, self.p)[0]
        self.p += 8
        return v

    def f32(self):
        v = struct.unpack_from('<f', self.d, self.p)[0]
        self.p += 4
        return v

    def raw(self, n):
        v = self.d[self.p:self.p + n]
        self.p += n
        return v

    def fstr(self):
        n = self.i32()
        if n == 0:
            return ''
        if n < 0:
            s = self.raw(-n * 2).decode('utf-16-le', 'replace')
        else:
            s = self.raw(n).decode('latin-1')
        return s.rstrip('\x00')


def short(b):
    return 'bytes[%d]#%s' % (len(b), hashlib.sha1(b).hexdigest()[:10])


SIMPLE = ('IntProperty', 'UInt32Property', 'Int64Property', 'FloatProperty', 'BoolProperty', 'NameProperty', 'StrProperty',
          'ByteProperty', 'EnumProperty', 'Int8Property', 'Int16Property', 'UInt16Property', 'UInt64Property', 'DoubleProperty')


def read_simple(r, typ, size=None):
    if typ == 'IntProperty':
        return r.i32()
    if typ == 'UInt32Property':
        return r.u32()
    if typ in ('Int64Property', 'UInt64Property'):
        return r.i64()
    if typ == 'FloatProperty':
        return round(r.f32(), 4)
    if typ == 'DoubleProperty':
        return struct.unpack('<d', r.raw(8))[0]
    if typ == 'Int8Property':
        return struct.unpack('<b', r.raw(1))[0]
    if typ in ('Int16Property',):
        return struct.unpack('<h', r.raw(2))[0]
    if typ in ('UInt16Property',):
        return struct.unpack('<H', r.raw(2))[0]
    if typ == 'BoolProperty':
        return bool(r.u8())
    if typ in ('NameProperty', 'StrProperty', 'EnumProperty'):
        return r.fstr()
    if typ == 'ByteProperty':
        if size == 1:
            return r.u8()
        return r.fstr()
    raise ValueError(typ)


def read_props(r, path, out, end):
    """Tagged properties until 'None' (or end). Appends (path, value) to out."""
    while r.p < end:
        name = r.fstr()
        if name == 'None' or name == '':
            return
        typ = r.fstr()
        size = r.i64()
        p = path + '.' + name if path else name
        if typ == 'BoolProperty':
            v = bool(r.u8())
            r.u8()  # has guid
            out.append((p, v))
            continue
        if typ == 'StructProperty':
            sname = r.fstr()
            r.raw(16)
            r.u8()
            start = r.p
            read_struct(r, sname, p, out, start + size)
            r.p = start + size
            continue
        if typ == 'ByteProperty' or typ == 'EnumProperty':
            r.fstr()   # enum name
            r.u8()
            start = r.p
            if size == 1:
                out.append((p, r.u8()))
            else:
                out.append((p, r.fstr()))
            r.p = start + size
            continue
        if typ == 'ArrayProperty':
            inner = r.fstr()
            r.u8()
            start = r.p
            try:
                read_array(r, inner, p, out, start + size)
            except Exception:
                r.p = start
                out.append((p, short(r.raw(size))))
            r.p = start + size
            continue
        if typ == 'MapProperty':
            kt = r.fstr()
            vt = r.fstr()
            r.u8()
            start = r.p
            try:
                read_map(r, kt, vt, p, out, start + size)
            except Exception:
                r.p = start
                out.append((p, short(r.raw(size))))
            r.p = start + size
            continue
        if typ == 'SetProperty':
            r.fstr()
            r.u8()
            start = r.p
            out.append((p, short(r.raw(size))))
            r.p = start + size
            continue
        r.u8()  # has guid
        start = r.p
        if typ in SIMPLE:
            try:
                out.append((p, read_simple(r, typ, size)))
            except Exception:
                r.p = start
                out.append((p, short(r.raw(size))))
        else:
            out.append((p, typ + ' ' + short(r.raw(size))))
        r.p = start + size


NATIVE_STRUCTS = {
    'Vector': lambda r: tuple(round(r.f32(), 2) for _ in range(3)),
    'Rotator': lambda r: tuple(round(r.f32(), 2) for _ in range(3)),
    'Vector2D': lambda r: tuple(round(r.f32(), 2) for _ in range(2)),
    'Quat': lambda r: tuple(round(r.f32(), 3) for _ in range(4)),
    'LinearColor': lambda r: tuple(round(r.f32(), 3) for _ in range(4)),
    'Color': lambda r: tuple(r.raw(4)),
    'Guid': lambda r: r.raw(16).hex(),
    'DateTime': lambda r: r.i64(),
    'Timespan': lambda r: r.i64(),
    'IntPoint': lambda r: (r.i32(), r.i32()),
}


def read_struct(r, sname, path, out, end):
    if sname in NATIVE_STRUCTS:
        out.append((path, NATIVE_STRUCTS[sname](r)))
        return
    read_props(r, path, out, end)


def read_array(r, inner, path, out, end):
    n = r.i32()
    if inner == 'StructProperty':
        r.fstr()           # name
        r.fstr()           # 'StructProperty'
        r.i64()            # size
        sname = r.fstr()
        r.raw(16)
        r.u8()
        for i in range(n):
            read_struct(r, sname, '%s[%d]' % (path, i), out, end)
        return
    if inner == 'ByteProperty':
        b = r.raw(n)
        out.append((path, short(b) if n > 32 else list(b)))
        return
    vals = []
    for i in range(n):
        vals.append(read_simple(r, inner, 1))
    if len(vals) <= 64:
        out.append((path, vals))
    else:
        for i, v in enumerate(vals):
            out.append(('%s[%d]' % (path, i), v))


def read_map(r, kt, vt, path, out, end):
    r.i32()   # removed count
    n = r.i32()
    for _ in range(n):
        if kt == 'StructProperty':
            k = short(r.raw(16))
        else:
            k = read_simple(r, kt, 1)
        p = '%s{%s}' % (path, k)
        if vt == 'StructProperty':
            read_props(r, p, out, end)
        else:
            out.append((p, read_simple(r, vt, 1)))


# The game keeps its real data in AppSaveGame.__buffer: one byte array, XOR'd with this repeating 39-byte key (the same for
# every account; found 12-13 from the byte statistics of the buffer, zeros being the most common plain byte). Inside: sections
# ("Radar", ...), each with named collections of key/value strings ("SM_Radar_AssetLayout_PDFixed09_01" = "False") and binary
# values. The reader below lists them as "section/collection/key = value" lines; binary runs are kept as short hex.
KEY = bytes.fromhex('95aa8f8ec8b1c6989ab29aa785bcb1c9b7b5aa9bcacb8f8f968cd4999b9e8e8a88a7b9898e9cb2')


def decode_buffer(d):
    i = d.find(b'__buffer')
    if i < 0:
        return None
    i += 8 + 4 + 14 + 8 + 4 + 13 + 1 + 4
    n = int.from_bytes(d[i - 4:i], 'little')
    return bytes(b ^ KEY[j % 39] for j, b in enumerate(d[i:i + n]))


def str_at(x, p):
    if p + 4 > len(x):
        return None
    L = int.from_bytes(x[p:p + 4], 'little')
    if 1 <= L <= 400 and p + 4 + L <= len(x) and x[p + 4 + L - 1] == 0:
        body = x[p + 4:p + 4 + L - 1]
        if all(32 <= c < 127 for c in body):
            return body.decode('ascii'), p + 4 + L
    return None


def buffer_entries(x):
    """Flat (path, value) list from the decoded buffer."""
    toks = []   # ('S', text) or ('B', bytes)
    p, raw = 0, bytearray()
    while p < len(x):
        t = str_at(x, p)
        if t:
            if raw:
                toks.append(('B', bytes(raw))); raw = bytearray()
            toks.append(('S', t[0])); p = t[1]
        else:
            raw.append(x[p]); p += 1
    if raw:
        toks.append(('B', bytes(raw)))
    out, section, coll = [], '', ''
    k = 0
    seen = {}
    while k < len(toks):
        kind, v = toks[k]
        nxt = toks[k + 1] if k + 1 < len(toks) else (None, None)
        nxt2 = toks[k + 2] if k + 2 < len(toks) else (None, None)
        if kind == 'S' and nxt[0] == 'B' and nxt[1][:4] == b'\x03\x00\x00\x00' and nxt2 == ('S', 'None'):
            section, coll = (v if v != 'None' else section), ''
            k += 3
            continue
        if kind == 'S' and nxt[0] == 'S':
            path = '%s/%s' % (coll, v) if coll else v
            n = seen.get(path, 0); seen[path] = n + 1
            out.append((path + ('#%d' % n if n else ''), nxt[1]))
            k += 2
            continue
        if kind == 'S' and nxt[0] == 'B':
            if len(nxt[1]) >= 4 and nxt2[0] == 'S' and (k + 3 < len(toks) and toks[k + 3][0] == 'S'):
                coll = v     # a collection name, followed by its size and then key/value strings
                k += 2
                continue
            path = '%s/%s' % (coll, v) if coll else v
            n = seen.get(path, 0); seen[path] = n + 1
            b = nxt[1]
            out.append((path + ('#%d' % n if n else ''), b.hex() if len(b) <= 24 else short(b)))
            k += 2
            continue
        k += 1
    return out


def buffer_tokens(x):
    """The decoded buffer as a token list: readable strings and the binary runs between them (as hex)."""
    toks, p, raw = [], 0, bytearray()
    while p < len(x):
        t = str_at(x, p)
        if t:
            if raw:
                toks.append('<' + (raw.hex() if len(raw) <= 40 else short(bytes(raw))) + '>'); raw = bytearray()
            toks.append(t[0]); p = t[1]
        else:
            raw.append(x[p]); p += 1
    if raw:
        toks.append('<' + (raw.hex() if len(raw) <= 40 else short(bytes(raw))) + '>')
    return toks


def token_diff(xa, xb, grep=None, limit=300):
    """What changed between two decoded buffers, each change with the last readable name before it (its key)."""
    import difflib
    ta, tb = buffer_tokens(xa), buffer_tokens(xb)
    sm = difflib.SequenceMatcher(None, ta, tb, autojunk=False)
    shown = 0
    print('tokens: old %d, new %d' % (len(ta), len(tb)))
    for op, a0, a1, b0, b1 in sm.get_opcodes():
        if op == 'equal':
            continue
        key = ''
        for j in range(a0 - 1, max(-1, a0 - 6), -1):
            if not ta[j].startswith('<'):
                key = ta[j]; break
        old_t, new_t = ' '.join(ta[a0:a1])[:300], ' '.join(tb[b0:b1])[:300]
        line = '%s: %s -> %s' % (key or '(start)', old_t or '(nothing)', new_t or '(nothing)')
        if grep and grep not in line.lower():
            continue
        print('  ' + line)
        shown += 1
        if limit and shown >= limit:
            print('  ... more (--all)')
            break


def load(path):
    d = open(path, 'rb').read()
    x = decode_buffer(d)
    if x is not None:
        return 'AppSaveGame buffer', buffer_entries(x)
    r = Reader(d)
    if r.raw(4) != b'GVAS':
        raise SystemExit('%s: not a GVAS save' % path)
    r.i32(); r.i32()                        # save game version, package version
    r.raw(2 * 3); r.u32(); r.fstr()         # engine version + branch
    r.i32()                                  # custom version format
    for _ in range(r.i32()):
        r.raw(16); r.i32()
    cls = r.fstr()
    out = []
    read_props(r, '', out, len(d))
    return cls, out


def where(x):
    """(12-31) Where a save puts the character: LastPosition (the spot at the save: location x,y,z and rotation pitch,yaw,roll),
    the last Mistle (LastCheckPointCharaPositionTag) and the free respawn tag. Each vector is a 13-byte run: a type byte, 3 floats."""
    toks = buffer_tokens(x)
    out = []
    for i, t in enumerate(toks):
        if t in ('LastPosition.Location', 'LastPosition.Rotation') and i + 1 < len(toks) and toks[i + 1].startswith('<'):
            h = toks[i + 1][1:-1]
            try:
                b = bytes.fromhex(h)
            except ValueError:
                b = b''
            if len(b) == 13:
                out.append('%s %.0f,%.0f,%.0f' % ((t.split('.')[1].lower(),) + struct.unpack('<3f', b[1:])))
        elif t in ('LastCheckPointCharaPositionTag', 'FreeRespawnCharaPositionTag') and i + 2 < len(toks):
            out.append('%s %s' % ('last Mistle' if t.startswith('LastCheck') else 'free respawn', toks[i + 2]))
    return ' | '.join(out) or '(no position entries found)'


def main():
    a = [x for x in sys.argv[1:] if not x.startswith('--')]
    if '--where' in sys.argv:
        for p in a:
            x = decode_buffer(open(p, 'rb').read())
            print(where(x) if x is not None else '(no __buffer in %s)' % p)
        return
    grep = None
    if '--grep' in sys.argv:
        grep = sys.argv[sys.argv.index('--grep') + 1].lower()
        a = [x for x in a if x.lower() != grep]
    if '--dump' in sys.argv:
        cls, props = load(a[0])
        print('class', cls, '|', len(props), 'values')
        for p, v in props:
            if grep and grep not in p.lower() and grep not in str(v).lower():
                continue
            print(p, '=', v)
        return
    xa = decode_buffer(open(a[0], 'rb').read())
    xb = decode_buffer(open(a[1], 'rb').read())
    if xa is not None and xb is not None and '--pairs' not in sys.argv:
        token_diff(xa, xb, grep, None if '--all' in sys.argv else 300)
        return
    ca, pa = load(a[0])
    cb, pb = load(a[1])
    da, db = dict(pa), dict(pb)
    print('old: %s (%d values) | new: %s (%d values)' % (ca, len(pa), cb, len(pb)))
    changed = [k for k in db if k in da and da[k] != db[k]]
    added = [k for k in db if k not in da]
    removed = [k for k in da if k not in db]
    for title, keys, fmt in (('CHANGED', changed, lambda k: '%s: %s -> %s' % (k, da[k], db[k])),
                             ('NEW', added, lambda k: '%s = %s' % (k, db[k])),
                             ('GONE', removed, lambda k: '%s (was %s)' % (k, da[k]))):
        keys = [k for k in keys if not grep or grep in k.lower() or grep in fmt(k).lower()]
        print('\n%s: %d' % (title, len(keys)))
        limit = None if '--all' in sys.argv else 200
        for k in keys[:limit]:
            print('  ' + fmt(k))
        if limit and len(keys) > limit:
            print('  ... %d more (--all)' % (len(keys) - limit))


if __name__ == '__main__':
    main()
