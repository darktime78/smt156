#!/data/data/com.termux/files/usr/bin/bash
# install-termux.sh — installs panel_bridge in Termux on the panel (run inside Termux).
# smt156.sh (menu 7) copies this file, panel_bridge.py, panel_bridge.cpp and panel_bridge.json to
# /sdcard/panel_bridge/ and types «bash /sdcard/panel_bridge/install-termux.sh [options]» into Termux.
#   --python  the Python bridge (default for a new install): Python + paho-mqtt
#   --cpp     the native C++ bridge, built here with clang (no Python needed to run it)
#   --update  replace the bridge (and the json if present) and restart; no pkg/pip unless the variant
#             changes; without --python/--cpp the installed variant is kept
set -e
SRC=${PANEL_BRIDGE_SRC:-/sdcard/panel_bridge}
DST="$HOME/panel_bridge"
UPDATE=0 VARIANT=""
for a in "$@"; do
  case "$a" in
    --update) UPDATE=1 ;;
    --python) VARIANT=python ;;
    --cpp) VARIANT=cpp ;;
  esac
done
mkdir -p "$DST" "$HOME/.termux/boot"
OLD=$(cat "$DST/variant" 2>/dev/null || echo python)
[ -n "$VARIANT" ] || VARIANT=$OLD

if [ "$VARIANT" = cpp ]; then
  [ -f "$SRC/panel_bridge.cpp" ] || { echo "no $SRC/panel_bridge.cpp"; exit 1; }
  if ! command -v clang++ >/dev/null 2>&1; then
    echo "== panel_bridge: installing clang (once, to build the C++ bridge)"
    yes | pkg update -y >/dev/null 2>&1 || true
    pkg install -y clang
  fi
  echo "== panel_bridge: building the C++ bridge"
  cp -f "$SRC/panel_bridge.cpp" "$DST/"
  # libc++ linked in statically when the sysroot has it, so a later Termux update cannot break the binary
  if ! clang++ -O2 -std=c++17 -static-libstdc++ -o "$DST/panel_bridge.new" "$DST/panel_bridge.cpp" 2>/dev/null; then
    clang++ -O2 -std=c++17 -o "$DST/panel_bridge.new" "$DST/panel_bridge.cpp"
  fi
  "$DST/panel_bridge.new" --version
  mv -f "$DST/panel_bridge.new" "$DST/panel_bridge"
  RUN='./panel_bridge'
else
  if [ "$UPDATE" = 1 ] && [ "$OLD" = python ] && command -v python >/dev/null 2>&1; then
    echo "== panel_bridge: updating the bridge file only (settings are kept)"
  else
    echo "== panel_bridge: installing Python and paho-mqtt"
    yes | pkg update -y >/dev/null 2>&1 || true
    pkg install -y python
    pip install --disable-pip-version-check -q "paho-mqtt>=2"
  fi
  cp -f "$SRC/panel_bridge.py" "$DST/"
  RUN='python -u panel_bridge.py'
fi
echo "$VARIANT" > "$DST/variant"

[ -f "$SRC/panel_bridge.json" ] && cp -f "$SRC/panel_bridge.json" "$DST/" && chmod 600 "$DST/panel_bridge.json"
rm -f "$SRC/panel_bridge.json"            # the MQTT password should not stay on shared storage
[ -f "$SRC/panel_bridge.link.json" ] && mv -f "$SRC/panel_bridge.link.json" "$DST/"   # Panel Assistant device, light
cat > "$HOME/.termux/boot/panel_bridge.sh" <<BOOT
#!/data/data/com.termux/files/usr/bin/bash
# started by Termux:Boot after the panel boots; restarts the bridge if it exits ($VARIANT variant)
termux-wake-lock 2>/dev/null || true
pkill -f 'while true; do .*panel_bridge' 2>/dev/null || true   # the restart loop first, then the bridge
pkill -f panel_bridge.py 2>/dev/null || true
pkill -x panel_bridge 2>/dev/null || true
sleep 1
cd "\$HOME/panel_bridge"
echo "===== \$(date '+%F %T') start ($VARIANT)" >> "\$HOME/panel_bridge/panel_bridge.log"
nohup bash -c 'while true; do $RUN; echo "exit \$?, restart in 10 s"; sleep 10; done' \\
  >> "\$HOME/panel_bridge/panel_bridge.log" 2>&1 &
BOOT
chmod +x "$HOME/.termux/boot/panel_bridge.sh"
bash "$HOME/.termux/boot/panel_bridge.sh"
sleep 3
echo "== panel_bridge ($VARIANT) started. Log: ~/panel_bridge/panel_bridge.log"
tail -n 5 "$HOME/panel_bridge/panel_bridge.log" 2>/dev/null || true
echo "PANEL_BRIDGE_INSTALL_OK"
