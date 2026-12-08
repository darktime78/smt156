#!/data/data/com.termux/files/usr/bin/bash
# install-termux.sh — installs panel_bridge in Termux on the panel (run inside Termux).
# smt156.sh (menu 7) copies this file, panel_bridge.py and panel_bridge.json to /sdcard/panel_bridge/
# and types «bash /sdcard/panel_bridge/install-termux.sh» into Termux.
# --update: only replace panel_bridge.py (and the json if present) and restart; no pkg/pip.
set -e
SRC=/sdcard/panel_bridge
DST="$HOME/panel_bridge"
if [ "${1:-}" = "--update" ]; then
  echo "== panel_bridge: updating the bridge file only (settings are kept)"
else
  echo "== panel_bridge: installing Python and paho-mqtt"
  yes | pkg update -y >/dev/null 2>&1 || true
  pkg install -y python
  pip install --disable-pip-version-check -q "paho-mqtt>=2"
fi
mkdir -p "$DST" "$HOME/.termux/boot"
cp -f "$SRC/panel_bridge.py" "$DST/"
[ -f "$SRC/panel_bridge.json" ] && cp -f "$SRC/panel_bridge.json" "$DST/" && chmod 600 "$DST/panel_bridge.json"
rm -f "$SRC/panel_bridge.json"            # the MQTT password should not stay on shared storage
[ -f "$SRC/panel_bridge.link.json" ] && mv -f "$SRC/panel_bridge.link.json" "$DST/"   # «show inside the Panel Assistant device»
cat > "$HOME/.termux/boot/panel_bridge.sh" <<'BOOT'
#!/data/data/com.termux/files/usr/bin/bash
# started by Termux:Boot after the panel boots; restarts the bridge if it exits
termux-wake-lock 2>/dev/null || true
pkill -f panel_bridge.py 2>/dev/null || true
sleep 1
cd "$HOME/panel_bridge"
echo "===== $(date '+%F %T') start" >> "$HOME/panel_bridge/panel_bridge.log"
nohup bash -c 'while true; do python -u panel_bridge.py; echo "exit $?, restart in 10 s"; sleep 10; done' \
  >> "$HOME/panel_bridge/panel_bridge.log" 2>&1 &
BOOT
chmod +x "$HOME/.termux/boot/panel_bridge.sh"
bash "$HOME/.termux/boot/panel_bridge.sh"
sleep 3
echo "== panel_bridge started. Log: ~/panel_bridge/panel_bridge.log"
tail -n 5 "$HOME/panel_bridge/panel_bridge.log" 2>/dev/null || true
echo "PANEL_BRIDGE_INSTALL_OK"
