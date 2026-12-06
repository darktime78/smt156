#!/usr/bin/env python3
"""rkunpack.py — unpack Rockchip firmware: RKFW (firmware.img) and RKAF (update.img).
No external tools. Usage: rkunpack.py <firmware.img> <out_dir> [--md5]"""
import hashlib, os, struct, sys

def u32(b, o): return struct.unpack_from("<I", b, o)[0]
def cstr(b): return b.split(b"\0")[0].decode("ascii", "replace").strip()

def copy(f, off, size, dst):
    os.makedirs(os.path.dirname(dst) or ".", exist_ok=True)
    f.seek(off); left = size
    with open(dst, "wb") as o:
        while left > 0:
            chunk = f.read(min(left, 8 << 20))
            if not chunk: sys.exit(f"error: file is truncated while writing {dst}")
            o.write(chunk); left -= len(chunk)

def unpack_rkaf(f, base, out):
    f.seek(base); h = f.read(2048)
    if h[:4] != b"RKAF": sys.exit(f"error: no RKAF header at offset {base}")
    n = u32(h, 136)
    print(f"RKAF: size={u32(h, 4)} model={cstr(h[8:42])} id={cstr(h[42:72])} manufacturer={cstr(h[72:128])} parts={n}")
    root = os.path.abspath(out); count = 0
    for i in range(n):
        o = 140 + i * 112
        if o + 112 > len(h): break
        name, fname = cstr(h[o:o + 32]), cstr(h[o + 32:o + 92])
        _nsize, pos, _naddr, _padded, size = struct.unpack_from("<5I", h, o + 92)
        if not fname or fname in ("SELF", "RESERVED") or size == 0:
            print(f"  skip  {name:16} {fname}"); continue
        dst = os.path.abspath(os.path.join(root, fname))
        if not dst.startswith(root + os.sep): print(f"  skip  {name:16} unsafe path {fname!r}"); continue
        start = base + pos
        f.seek(start); head = f.read(8)
        if head[:4] == b"PARM":            # parameter: "PARM" + length + text + crc
            start += 8; size = u32(head, 4)
        copy(f, start, size, dst); count += 1
        print(f"  {name:16} {fname:34} {size:>12}")
        if name == "parameter" and os.path.basename(dst) == "parameter.txt" and os.path.dirname(dst) != root:
            copy(open(dst, "rb"), 0, size, os.path.join(root, "parameter.txt"))
    print(f"unpacked: {count} files → {out}")

def main():
    if len(sys.argv) < 3: sys.exit(__doc__)
    src, out = sys.argv[1], sys.argv[2]
    with open(src, "rb") as f:
        h = f.read(0x66); total = os.path.getsize(src)
        if h[:4] == b"RKFW":
            lo, ls, io, isz = u32(h, 0x19), u32(h, 0x1d), u32(h, 0x21), u32(h, 0x25)
            print(f"RKFW: version {h[9]}.{h[8]}.{h[7] << 8 | h[6]}, date {h[0x0f] << 8 | h[0x0e]}-{h[0x10]:02d}-{h[0x11]:02d}, chip 0x{h[0x15]:02x}")
            print(f"  loader @{lo} ({ls} B), update.img @{io} ({isz} B), file {total} B")
            if io + isz > total: sys.exit("error: file is shorter than the header says — incomplete download?")
            if "--md5" in sys.argv and total == io + isz + 32:
                f.seek(io + isz); want = f.read(32).decode("ascii", "replace")
                md5 = hashlib.md5(); f.seek(0); left = io + isz
                while left > 0:
                    chunk = f.read(min(left, 8 << 20)); md5.update(chunk); left -= len(chunk)
                print(f"  md5 {'OK' if md5.hexdigest() == want.lower() else 'MISMATCH'} ({want})")
                if md5.hexdigest() != want.lower(): sys.exit("error: md5 mismatch — the file is damaged")
            copy(f, lo, ls, os.path.join(out, "rkfw-loader.bin"))
            unpack_rkaf(f, io, out)
        elif h[:4] == b"RKAF":
            unpack_rkaf(f, 0, out)
        else:
            sys.exit(f"error: not a Rockchip RKFW/RKAF file (magic {h[:4]!r})")

if __name__ == "__main__":
    main()
