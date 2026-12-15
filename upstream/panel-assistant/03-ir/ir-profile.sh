#!/usr/bin/env bash
# ir-profile.sh — the ZX-SMT156 IR remote keys for the Panel Assistant profile, read from your panel.
#
#   ./ir-profile.sh [--dir CHECKOUT] [--pressed SECONDS] [--dry-run] [--serial SERIAL]
#
# Over adb it reads which keys the IR receiver ("fdd70030.pwm") declares and how Android names them
# (the key layout file Android uses for that device), then writes them into
# app/src/main/assets/device-profiles/zx-smt156.yaml of the Panel Assistant checkout as named Android
# inputs (input.evdev_buttons with device_name), adds the input.android-keys driver, raises the profile
# version, updates the profile hash pin and copies ZxSmt156IrTest.kt into the tests. Keys Android keeps
# for itself (POWER, WAKEUP, SLEEP) are left out: they never reach the accessibility service.
#
#   --pressed N  instead of every declared key, only the keys you press on your remote during N seconds
#                (needed when the receiver declares more than 32 keys, the profile limit)
#   --dry-run    print the YAML and change nothing
# Read only on the panel: nothing is written there.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dir="$HOME/src/panel-assistant-android"
pressed=0 dry=0
adb=(adb)
while (($#)); do
  case "$1" in
    --dir) dir="$2"; shift ;;
    --pressed) pressed="$2"; shift ;;
    --dry-run) dry=1 ;;
    --serial) adb=(adb -s "$2"); shift ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
  shift
done
receiver="fdd70030.pwm"
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }
command -v python3 >/dev/null || die "python3 is needed"
"${adb[@]}" get-state >/dev/null 2>&1 || die "No panel over adb (adb connect <panel-ip>:5555, or --serial)."

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
"${adb[@]}" shell getevent -p > "$tmp/getevent.txt" 2>/dev/null || true
"${adb[@]}" shell dumpsys input > "$tmp/dumpsys.txt" 2>/dev/null || true
node=$(python3 -I - "$tmp/getevent.txt" "$receiver" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read().replace("\r", "")
for block in re.split(r"(?m)^add device \d+: ", text)[1:]:
    if re.search(r'name:\s+"%s"' % re.escape(sys.argv[2]), block):
        print(block.splitlines()[0].strip()); break
PY
)
[[ -n "$node" ]] || die "No input device named \"$receiver\" (getevent -p). Is this a ZX-SMT156?"
layout=$(python3 -I - "$tmp/dumpsys.txt" "$receiver" <<'PY'
import sys
lines = open(sys.argv[1], errors="replace").read().replace("\r", "").splitlines()
seen = False
for line in lines:
    s = line.strip()
    if s.endswith(": " + sys.argv[2]) or s == "Identifier: " + sys.argv[2] or s == "Name: " + sys.argv[2]:
        seen = True
    elif seen and s.startswith("KeyLayoutFile:"):
        print(s.split(":", 1)[1].strip()); break
PY
)
[[ -n "$layout" ]] || die "Android has no key layout for \"$receiver\" (dumpsys input): its keys never reach apps, so the accessibility capture cannot see them."
"${adb[@]}" shell cat "$layout" > "$tmp/layout.kl" 2>/dev/null || die "Cannot read $layout"
echo "Receiver: $node, key layout: $layout"

if ((pressed > 0)); then
  echo "Press each key of your remote once or more within $pressed s…"
  "${adb[@]}" shell timeout "$pressed" getevent "$node" > "$tmp/pressed.txt" 2>/dev/null || true
fi

python3 -I - "$tmp" "$receiver" "$pressed" > "$tmp/keys.yaml" <<'PY' || exit 1
import os, re, sys
tmp, receiver, pressed = sys.argv[1], sys.argv[2], int(sys.argv[3])
text = open(os.path.join(tmp, "getevent.txt"), errors="replace").read().replace("\r", "")
block = next(b for b in re.split(r"(?m)^add device \d+: ", text)[1:] if '"%s"' % receiver in b)
declared, inside = [], False
for line in block.splitlines():
    m = re.match(r"\s*KEY \(0001\):(.*)", line)
    if m:
        inside, rest = True, m.group(1)
    elif inside and re.match(r"\s*[A-Z_]+ \([0-9a-f]{4}\):|\s*input props:", line):
        break
    elif inside:
        rest = line
    else:
        continue
    declared += [int(t, 16) for t in re.findall(r"\b[0-9a-f]{4}\b", rest)]
layout = {}
for line in open(os.path.join(tmp, "layout.kl"), errors="replace"):
    m = re.match(r"\s*key\s+(\d+)\s+([A-Z0-9_]+)", line)
    if m:
        layout.setdefault(int(m.group(1)), m.group(2))
codes = declared
if pressed:
    seen = []
    for line in open(os.path.join(tmp, "pressed.txt"), errors="replace"):
        f = line.split()
        if len(f) == 3 and f[0] == "0001" and int(f[2], 16) == 1 and int(f[1], 16) not in seen:
            seen.append(int(f[1], 16))
    codes = seen
    if not codes:
        sys.exit("No key presses were seen.")
# Android's window policy consumes these before the accessibility service sees any key event,
# so a mapping for them would never fire.
SYSTEM_ONLY = {"POWER", "WAKEUP", "SLEEP", "SOFT_SLEEP"}
mapped = [(c, layout[c]) for c in codes if c in layout and layout[c] not in SYSTEM_ONLY and 1 <= c <= 767]
skipped = [c for c in codes if c not in layout]
system = [f"{c} ({layout[c]})" for c in codes if layout.get(c) in SYSTEM_ONLY]
if skipped:
    print("# not in the key layout, Android drops them: " + " ".join(map(str, skipped)), file=sys.stderr)
if system:
    print("# left out, Android keeps them for itself: " + ", ".join(system), file=sys.stderr)
if not mapped:
    sys.exit("No key of the receiver has an Android key name.")
if len(mapped) > 32:
    sys.exit(f"The receiver declares {len(mapped)} named keys; a profile holds at most 32. Run again with --pressed 30 and press only your remote's keys.")
print("input:")
print("  evdev_buttons:")
for code, name in mapped:
    print(f"    - device_name: {receiver}")
    print(f"      code: {code}")
    print("      grab: false")
    print(f"      event_type: KEYCODE_{name}")
PY
echo "Keys: $(grep -c 'device_name' "$tmp/keys.yaml")"
if ((dry)); then cat "$tmp/keys.yaml"; exit 0; fi

profile="$dir/app/src/main/assets/device-profiles/zx-smt156.yaml"
pin="$dir/app/src/test/kotlin/io/panelassistant/android/device/profile/BundledProfileParityTest.kt"
[[ -f "$profile" && -f "$pin" ]] || die "Not a Panel Assistant checkout: $dir"
python3 -I - "$profile" "$tmp/keys.yaml" <<'PY'
import re, sys
path, keys = sys.argv[1], open(sys.argv[2]).read()
s = open(path).read()
if "evdev_buttons: []\n" not in s:
    sys.exit("zx-smt156.yaml already declares input keys; restore it first (git checkout -- " + path + ")")
s = s.replace("input:\n  evdev_buttons: []\n", keys, 1)
if "    - input.android-keys\n" not in s:
    s = s.replace("  drivers:\n", "  drivers:\n    - input.android-keys\n", 1)
m = re.search(r"(?m)^version: (\d+)\.(\d+)\.(\d+)$", s)
s = s[:m.start()] + f"version: {m.group(1)}.{int(m.group(2)) + 1}.0" + s[m.end():]
note = ("    - >-\n      IR remote keys from the fdd70030.pwm receiver are named Android inputs; they reach Home\n"
        "      Assistant only while the Panel Assistant accessibility service is enabled.\n")
anchor = "    - Without the root helper"
if note not in s and anchor in s:
    s = s.replace(anchor, note + anchor, 1)
open(path, "w").write(s)
PY
sha=$(sha256sum "$profile" | cut -d' ' -f1)
sed -i -E "s/(\"zx-smt156.yaml\" to \")[0-9a-f]{64}\"/\1$sha\"/" "$pin"
install -D -m 644 "$here/ZxSmt156IrTest.kt" "$dir/app/src/test/kotlin/io/panelassistant/android/device/profile/ZxSmt156IrTest.kt"
echo "Profile updated: $(grep -m1 '^version:' "$profile"), hash pin $sha"
echo "Check: git -C \"$dir\" diff"
