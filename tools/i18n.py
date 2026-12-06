#!/usr/bin/env python3
"""Line-based translation of smt156.ru.sh (Russian source) -> smt156.sh (English).

The Russian script is the source of truth. Every source line that contains
Cyrillic (or is listed in the catalog) is replaced, keeping its indentation,
by the English line from i18n/smt156.en.tsv  (format: russian<TAB>english,
both stripped of leading whitespace). Code is never changed otherwise.

  python3 tools/i18n.py build    # regenerate smt156.sh, fail on missing lines
  python3 tools/i18n.py check    # list source lines without a translation
  python3 tools/i18n.py extract  # print untranslated lines (to add to the TSV)
"""
import re, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC, DST = ROOT / "smt156.ru.sh", ROOT / "smt156.sh"
CAT = ROOT / "i18n" / "smt156.en.tsv"
CYR = re.compile(r"[А-Яа-яЁё]")

def load():
    cat = {}
    if CAT.exists():
        for n, line in enumerate(CAT.read_text(encoding="utf-8").splitlines(), 1):
            if not line or line.startswith("#!"):
                continue
            if "\t" not in line:
                sys.exit(f"{CAT}:{n}: no TAB")
            ru, en = line.split("\t", 1)
            cat[ru] = en
    return cat

def build(write=True):
    cat, out, missing = load(), [], []
    for n, line in enumerate(SRC.read_text(encoding="utf-8").splitlines(), 1):
        body = line.lstrip(" ")
        ind = line[: len(line) - len(body)]
        if body in cat:
            out.append(ind + cat[body])
        elif CYR.search(line):
            missing.append((n, body)); out.append(line)
        else:
            out.append(line)
    if write and not missing:
        DST.write_text("\n".join(out) + "\n", encoding="utf-8"); DST.chmod(0o755)
    return missing

def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "build"
    if cmd == "build":
        m = build()
        if m:
            for n, b in m: print(f"{SRC.name}:{n}: {b}", file=sys.stderr)
            sys.exit(f"{len(m)} untranslated line(s); smt156.sh not written")
        print(f"ok: {DST.name} generated")
    elif cmd in ("check", "extract"):
        m = build(write=False); seen = set()
        for n, b in m:
            if b in seen: continue
            seen.add(b); print(b if cmd == "extract" else f"{n}: {b}")
        sys.exit(1 if m and cmd == "check" else 0)
    else:
        sys.exit(__doc__)

if __name__ == "__main__":
    main()
