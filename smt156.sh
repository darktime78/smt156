#!/usr/bin/env bash
# =============================================================================
#  smt156.sh — service script for the ELC SMT156 wall panel (RK3566, rk3566_t)
#  Arch Linux. Panel connection: Ethernet / Wi-Fi (ADB over network) or USB.
#
#   1) Backup              — over network or USB (ADB + root), or USB in Loader mode
#   2) Panel Assistant rollback — remove PA, restore stock launcher, restore partitions
#   3) Firmware flashing + Panel Assistant install
#   4) SMT156 diagnostics   — collect everything needed for further setup (./smt156.sh zigbee — Zigbee gateway)
#   5) Device README
#   6) Zigbee → Home Assistant — EFR32 bridge for ZHA (EZSP over TCP), MQTT mode, module firmware
#   7) Relay/IO/IR bridge → Home Assistant — panel_bridge in Termux on the panel (MQTT)
#   8) APK installation — files from the PC (.apk/.apks/.xapk/.apkm, folder), F-Droid; removal  (./smt156.sh apk file.apk …)
#   9) HAOS configuration (SSH, no passwords) and Panel Assistant (panel settings): download / upload / roll back
#  10) Home Assistant dashboards: download, upload, install a new one, the panel's home dashboard
#  11) Dahua doorbell: melodies to the panel (system sounds) and to HA, a Linphone config and loading it onto the panel
#
#  Dependencies: sudo pacman -S --needed android-tools android-udev gptfdisk zstd pv mosquitto curl python-pipx
#                pipx install universal-silabs-flasher  (Zigbee module firmware, menu 6)
#                yay -S rkdeveloptool-git           (backup/flashing in Loader mode)
#                sudo pacman -S --needed openssh git python-yaml  (menus 9 and 10)
#  Work folder: $SMT156_DIR (default ~/smt156)
#  Language: ./smt156.sh --lang ru  or  SMT156_LANG=ru — Russian version (smt156.ru.sh)
# =============================================================================
set -uo pipefail

VERSION="3.11"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# --- UI language: --lang ru|en, SMT156_LANG or system locale ($LANG)
THIS_LANG=en
if [[ "${1:-}" == --lang ]]; then SMT156_LANG="${2:-}"; shift 2 || shift
elif [[ "${1:-}" == --lang=* ]]; then SMT156_LANG="${1#--lang=}"; shift; fi
if [[ -z "${SMT156_LANG:-}" ]]; then
  case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in ru*|uk*|be*|kk*) SMT156_LANG=ru ;; *) SMT156_LANG=en ;; esac
fi
export SMT156_LANG
if [[ "$SMT156_LANG" != "$THIS_LANG" ]]; then
  case "$SMT156_LANG" in en) _other="$SCRIPT_DIR/smt156.sh" ;; ru) _other="$SCRIPT_DIR/smt156.ru.sh" ;; *) _other="" ;; esac
  [[ -n "$_other" && -f "$_other" ]] && exec bash "$_other" "$@"
fi
WORKDIR="${SMT156_DIR:-$HOME/smt156}"
CONF="$WORKDIR/smt156.conf"
ADB_PORT=5555
SERIAL=""          # adb serial (USB) or ip:port (network)
LINK=""            # usb | net
ROOT=""            # adbroot | su0 | suc | none
PANEL_IP=""
HA_URL="http://homeassistant.local:8123"
HA_SSH_HOST=""; HA_SSH_PORT=22; HA_SSH_USER=root; HA_SSH_KEY="$HOME/.ssh/haos_ed25519"   # Home Assistant SSH (menu 9)
HA_GIT_DIR=""      # git repository with the HA configuration (menu 9)
DAHUA_DIR=""; SIP_SERVER=""   # doorbell project and the Asterisk SIP server (menu 11)
PA_PATTERN='paneld|panelassistant|panel_assistant|panel\.assistant'
REMOVED=" "        # packages removed in this session (do not offer reinstall)
mkdir -p "$WORKDIR"

# ---------------------------------------------------------------- styling
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
say()  { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
ok()   { printf '%s[OK]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[!]%s  %s\n' "$Y" "$N" "$*"; }
err()  { printf '%s[x]%s  %s\n' "$R" "$N" "$*" >&2; }
pause(){ read -r -p "Press Enter to continue… " _; }
ask()  { local p="$1" d="${2:-}" a; read -r -p "$p${d:+ [$d]}: " a; printf '%s' "${a:-$d}"; }
yes_no(){ local a; read -r -p "$1 [y/N] " a; [[ "${a,,}" == y* || "${a,,}" == д* ]]; }
confirm_word(){ local a; warn "$1"; read -r -p "To confirm, type ${B}YES${N}: " a; [[ "$a" == "YES" ]]; }
have() { command -v "$1" >/dev/null 2>&1; }
stamp(){ date +%Y%m%d-%H%M%S; }

need() { # need <command> <package/hint>
  have "$1" && return 0
  err "Not found: $1. Install: $2"; return 1
}

load_conf() { [[ -f "$CONF" ]] && source "$CONF"; return 0; }
save_conf() {
  cat > "$CONF" <<EOF
PANEL_IP="${PANEL_IP}"
HA_URL="${HA_URL}"
HA_SSH_HOST="${HA_SSH_HOST}"
HA_SSH_PORT="${HA_SSH_PORT}"
HA_SSH_USER="${HA_SSH_USER}"
HA_SSH_KEY="${HA_SSH_KEY}"
HA_GIT_DIR="${HA_GIT_DIR}"
DAHUA_DIR="${DAHUA_DIR}"
SIP_SERVER="${SIP_SERVER}"
EOF
}

# ------------------------------------------------------------- ADB connection
a()   { adb -s "$SERIAL" "$@"; }
ash() { adb -s "$SERIAL" shell "$@" 2>/dev/null | tr -d '\r'; }

adb_alive() { [[ -n "$SERIAL" ]] && [[ "$(timeout 10 adb -s "$SERIAL" get-state 2>/dev/null)" == "device" ]]; }

connect_usb() {
  local wait=90
  if rk_present; then   # panel in Loader/MaskROM: ADB does not work there, no need for the debugging instructions
    warn "The panel is in Loader/MaskROM mode now (${B}$(rk_usb | sed 's/.*ID //')${N}) — ADB does not work in this mode."
    if yes_no "Reboot the panel into Android (rkdeveloptool rd) to connect over ADB?"; then
      rk rd >/dev/null 2>&1 || sudo rkdeveloptool rd >/dev/null 2>&1
      say "Waiting for Android to boot and ADB over USB (up to 3 minutes)"; wait=180
    else
      echo "  Backup in this mode: menu 1 → 2. Return the panel to Android: sudo rkdeveloptool rd or power it off."
      return 1
    fi
  else
    say "USB connection"
    echo "On the panel: Settings → About tablet → tap «Build number» 7× → Developer options → «USB debugging»."
    echo "Connect a USB-C data cable and accept the key prompt on the panel screen."
  fi
  adb start-server >/dev/null 2>&1
  if ! timeout "$wait" adb wait-for-usb-device 2>/dev/null; then
    err "Panel did not appear on USB within $wait s (check the cable, USB mode «Device», debugging)."; return 1
  fi
  SERIAL=$(adb devices | awk 'NR>1 && $2=="device" && $1 !~ /:/ {print $1; exit}')
  [[ -n "$SERIAL" ]] || { err "Device not authorized — accept debugging on the panel screen."; return 1; }
  LINK=usb; ok "USB: $SERIAL"
  local ip; ip=$(panel_ip)
  if [[ -n "$ip" ]]; then
    PANEL_IP="$ip"; save_conf
    if yes_no "Enable ADB over network ($ip:$ADB_PORT) to work without the cable from now on?"; then
      enable_net_adb
    fi
  fi
  return 0
}

connect_net() {
  local ip; ip=$(ask "Panel IP address" "$PANEL_IP")
  [[ -n "$ip" ]] || { err "No IP given"; return 1; }
  if ! ping -c1 -W2 "$ip" >/dev/null 2>&1; then warn "$ip does not answer ping (may be normal) — trying ADB…"; fi
  adb start-server >/dev/null 2>&1
  if adb connect "$ip:$ADB_PORT" 2>&1 | grep -qE "connected to|already connected"; then
    sleep 1; SERIAL="$ip:$ADB_PORT"
    if adb_alive; then LINK=net; PANEL_IP="$ip"; save_conf; ok "Network: $SERIAL"; return 0; fi
    warn "Connected, but the device is not authorized — accept debugging on the panel screen."
    sleep 8; adb_alive && { LINK=net; PANEL_IP="$ip"; save_conf; ok "Network: $SERIAL"; return 0; }
  fi
  err "ADB over network at $ip:$ADB_PORT is unavailable."
  rk_present && warn "The panel is on USB in Loader/MaskROM mode — that is why ADB is unavailable. Backup in this mode: menu 1 → 2."
  echo "    Network ADB is turned off after a panel reboot. Enable it once over USB."
  return 1
}

connect_panel() { # connect_panel [usb]  — ensures a live ADB connection
  adb_alive && [[ "${1:-}" != usb || "$LINK" == usb ]] && return 0
  need adb "sudo pacman -S android-tools android-udev" || return 1
  if [[ "${1:-}" == usb ]]; then connect_usb; return; fi
  echo "How is the panel connected?"
  echo "  1) Network — Ethernet/PoE or Wi-Fi (network ADB must be enabled)"
  echo "  2) USB"
  local c; c=$(ask "Choice" "$([[ -n "$PANEL_IP" ]] && echo 1 || echo 2)")
  case "$c" in
    1) connect_net || { yes_no "Connect over USB instead of network?" && connect_usb; } ;;
    *) connect_usb ;;
  esac
}

panel_ip() {
  ash ip -4 -o addr show | awk '$2 ~ /^(eth|wlan)/ {split($4,x,"/"); print x[1]; exit}'
}

enable_net_adb() {
  local ip; ip=$(panel_ip)
  [[ -n "$ip" ]] || { err "The panel has no IP address (connect Ethernet or Wi-Fi)."; return 1; }
  a tcpip "$ADB_PORT" >/dev/null 2>&1; sleep 3
  if adb connect "$ip:$ADB_PORT" 2>&1 | grep -qE "connected"; then
    PANEL_IP="$ip"; save_conf; ok "ADB over network: $ip:$ADB_PORT (turns off after a panel reboot)"
  else warn "Could not connect to $ip:$ADB_PORT"; fi
}

# ------------------------------------------------------------------- root
detect_root() {
  [[ -n "$ROOT" ]] && return 0
  if [[ "$(ash id -u)" == "0" ]]; then ROOT=adbroot
  elif [[ "$(ash 'echo id -u | su 0 sh' 2>/dev/null)" == "0" ]]; then ROOT=su0
  elif [[ "$(ash "su -c 'id -u'" 2>/dev/null)" == "0" ]]; then ROOT=suc
  elif [[ "$(ash getprop ro.debuggable)" == "1" ]]; then
    a root >/dev/null 2>&1; sleep 4
    if [[ "$LINK" == net ]]; then adb connect "$SERIAL" >/dev/null 2>&1; sleep 2; fi
    timeout 30 adb -s "$SERIAL" wait-for-device 2>/dev/null
    [[ "$(ash id -u)" == "0" ]] && ROOT=adbroot || ROOT=none
  else ROOT=none; fi
  case "$ROOT" in
    none) warn "Root unavailable: full network backup is impossible (use Loader mode over USB)." ;;
    *)    ok "Root: $ROOT" ;;
  esac
}
# run a command as root and return text
rsh() {
  local b; b=$(printf '%s' "$1" | base64 -w0)
  case "$ROOT" in
    adbroot) ash "$1" ;;
    su0)     ash "echo $b | base64 -d | su 0 sh" ;;
    suc)     ash "echo $b | base64 -d | su -c sh" ;;
    *)       return 1 ;;
  esac
}
# run a command as root and return raw bytes (for dd)
rexec_out() {
  local b; b=$(printf '%s' "$1" | base64 -w0)
  case "$ROOT" in
    adbroot) adb -s "$SERIAL" exec-out "$1" ;;
    su0)     adb -s "$SERIAL" exec-out "echo $b | base64 -d | su 0 sh" ;;
    suc)     adb -s "$SERIAL" exec-out "echo $b | base64 -d | su -c sh" ;;
    *)       return 1 ;;
  esac
}

# ---------------------------------------------------------- rkdeveloptool / Loader
RK_SUDO=""          # "sudo" if there are no permissions on the Rockchip USB device
rk() { if [[ -n "$RK_SUDO" ]]; then sudo rkdeveloptool "$@"; else rkdeveloptool "$@"; fi; }
rk_check() {
  need rkdeveloptool "yay -S rkdeveloptool-git" || return 1
  if ! grep -q "ReadLBA" <<<"$(rkdeveloptool -h 2>&1)"; then
    err "rkdeveloptool with long commands (pine64) is installed. rkdeveloptool-git (AUR) is required."; return 1
  fi
}
rk_usb() { # lsusb line of a Rockchip device in Loader/MaskROM mode (rockusb) or empty
  # rockusb PIDs end with a letter: 350a (RK3566/RK3568), 350b (RK3588), 330c (RK3399)…
  # Android on the same panel shows up as 2207:0006/0010/0017 (ADB/MTP) — that is NOT Loader.
  have lsusb && lsusb -d 2207: 2>/dev/null | grep -iE 'ID 2207:[23][0-9a-f]{2}[a-f]([^0-9a-f]|$)' | head -1
}
rk_usb_any() { have lsusb && lsusb -d 2207: 2>/dev/null | head -1; } # any Rockchip device, Android included
rk_usb_node() { # /dev/bus/usb/BBB/DDD of the Rockchip device
  local l; l=$(rk_usb)
  [[ "$l" =~ Bus\ ([0-9]+)\ Device\ ([0-9]+) ]] && echo "/dev/bus/usb/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
}
rk_udev_rule() { # udev rule: access to Rockchip devices without sudo
  local f=/etc/udev/rules.d/99-rk-rockusb.rules
  printf '%s\n' '# Rockchip Loader/MaskROM (rkdeveloptool) — added by smt156.sh' \
    'SUBSYSTEM=="usb", ATTR{idVendor}=="2207", MODE="0666", GROUP="users", TAG+="uaccess"' | sudo tee "$f" >/dev/null || return 1
  sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=2207
  ok "udev rule: $f"
}
rk_access() { # make sure rkdeveloptool sees the panel and can read; udev or sudo if needed
  RK_SUDO=""
  local n need=0; n=$(rk_usb_node)
  if [[ -z "$(rk_mode)" ]]; then
    [[ -n "$(rk_usb)" ]] || { err "No Rockchip device found on USB."; rk_help; return 1; }
    warn "lsusb sees the panel ($(rk_usb)) but «rkdeveloptool ld» does not: $(rkdeveloptool ld 2>&1 | head -1)"
    need=1
  elif [[ -n "$n" && ! -w "$n" ]] || rk_noaccess; then
    warn "No permissions on the Rockchip USB device${n:+ ($n)}: without them rkdeveloptool sees the panel but cannot read the memory."
    need=1
  fi
  (( need )) || return 0
  echo "  1) Install a udev rule (recommended, once; needs sudo)"
  echo "  2) Run rkdeveloptool through sudo in this session"
  if [[ "$(ask "Choice" 1)" == 1 ]] && rk_udev_rule; then
    sleep 2; n=$(rk_usb_node)
    if [[ -n "$(rk_mode)" ]] && ! rk_noaccess; then ok "Access to the panel is OK"; return 0; fi
    warn "The rule is installed but did not apply to the already connected device — using sudo."
    echo "  (next time reconnect the USB cable — sudo will not be needed)"
  fi
  RK_SUDO=sudo
  sudo -v || return 1
  if [[ -z "$(rk_mode)" ]]; then
    err "Even with sudo rkdeveloptool does not see the device: $(rk ld 2>&1 | head -1)"
    echo "  rkdeveloptool: $(rkdeveloptool -v 2>&1 | head -1 | grep . || echo 'version unknown'). Reconnect the cable to another PC port (USB 2.0, no hub)"
    echo "  and update rkdeveloptool: yay -S rkdeveloptool-git --rebuild"
    return 1
  fi
  rk_noaccess && { err "Even with sudo rkdeveloptool cannot open the device."; return 1; }
  ok "Access via sudo: $(rk ld 2>/dev/null | head -1)"
}
rk_noaccess() { grep -qiE 'Comm Object failed|LIBUSB_ERROR_ACCESS|open.*fail' <<<"$(rk rfi 2>&1)"; }
rk_mode() { # Loader | Maskrom | empty. rkdeveloptool prints «… LocationID=303 Loader», upgrade_tool — «Mode=Loader»
  local m; m=$(rk ld 2>/dev/null | grep -m1 -oiE '(Mode=)?\b(loader|maskrom)\b' | sed 's/^Mode=//I')
  case "${m,,}" in loader) echo Loader ;; maskrom) echo Maskrom ;; esac
}
rk_present() { [[ -n "$(rk_mode)" || -n "$(rk_usb)" ]]; } # the panel is on USB as a Rockchip device
rk_help() { # why the PC does not see the panel in Loader and what to do
  say "USB check"
  local l; l=$(rk_usb)
  if [[ -n "$l" ]]; then ok "The PC sees a Rockchip device: $l"
    echo "  rkdeveloptool ld: $(rk ld 2>&1 | head -1)"
  elif [[ -n "$(rk_usb_any)" ]]; then warn "The panel is on USB, but in Android mode, not Loader: $(rk_usb_any)"
  elif have lsusb; then warn "The PC does not see a Rockchip device (VID 2207) on USB."
  else warn "No lsusb (sudo pacman -S usbutils) — USB check skipped."; fi
  adb devices 2>/dev/null | grep -qw device && echo "  ADB sees a device: the panel seems to have booted Android, not Loader."
  cat <<EOF

${B}What the screen means:${N} in Loader mode the boot logo stays on the panel — this is normal.
A black screen with USB connected is most likely MaskROM.

${B}If the PC does not see the panel:${N}
  • a USB-C data cable, directly into a PC port (no hub), into the panel's USB-C port
    (USB-A ports on the panel are host-only, Loader does not work through them);
  • after plugging the cable wait 5 s and check: lsusb | grep 2207  (2207:350a — RK3566);
  • if «reboot loader» did not work: power off (PoE/12 V), hold the Recovery/Update
    button (if the panel has a hidden one), apply power, hold for 5 s.

${B}Return the panel to Android:${N} sudo rkdeveloptool rd  or power it off and on.
${B}If Loader still does not work:${N} menu 1 → 1 (network/USB via ADB with root) also reads the whole eMMC
and is fine for a firmware rollback; only the userdata data differs (see menu 1 → 4).
EOF
}
wait_loader() {
  local i
  while :; do
    for i in $(seq 1 90); do
      if rk_present; then ok "Rockchip on USB: $(rk ld 2>/dev/null | head -1 || true) $(rk_usb)"; return 0; fi
      if (( i > 40 )) && adb devices 2>/dev/null | grep -qw device; then
        warn "The panel booted Android instead of Loader — the firmware does not support «reboot loader»."; break
      fi
      (( i % 15 == 0 )) && echo "  …waiting for a Rockchip device on USB ($i s)"
      sleep 1
    done
    err "The PC does not see the panel in Loader mode."
    rk_help
    yes_no "Check again (after fixing the cable/button)?" || return 1
  done
}
to_loader() {
  rk_check || return 1
  if rk_present; then ok "Panel is already in Loader/MaskROM mode: $(rk_usb)"
  else
    say "Switching the panel to Loader mode (USB cable must be connected to the PC)"
    adb_alive || connect_panel || { rk_help; return 1; }
    [[ "$LINK" == net ]] && echo "  The panel is connected over the network: Loader also needs a USB cable from the panel to the PC."
    # over the network adb reboot sometimes never returns — limit the time, the command is already sent
    timeout 15 adb -s "$SERIAL" reboot loader >/dev/null 2>&1
    echo "  Reboot-to-Loader command sent, waiting for a Rockchip device on USB…"
    SERIAL=""; LINK=""; ROOT=""
    wait_loader || return 1
  fi
  rk_access || return 1
  if [[ "$(rk_mode)" == Maskrom ]]; then
    warn "The panel is in MaskROM mode: first the MiniLoaderAll.bin loader (from the RK3566 firmware file) must be loaded into RAM."
    local ml; ml=$(find "$WORKDIR" -maxdepth 5 -iname 'MiniLoaderAll*.bin' 2>/dev/null | head -1)
    ml=$(ask "Path to MiniLoaderAll.bin" "$ml"); ml="${ml/#\~/$HOME}"
    [[ -f "$ml" ]] || { err "File not found. Unpack the firmware (menu 3 → 1) or take the RK3566 loader from rkbin."; return 1; }
    rk db "$ml" || { err "Loader not accepted"; return 1; }
    sleep 2; ok "Mode: $(rk_mode)"
  fi
}

byname() { # ls -l /dev/block/by-name (as root if unreadable without it)
  local o; o=$(ash 'ls -l /dev/block/by-name/')
  if ! grep -q -- '->' <<<"$o" && [[ -n "$ROOT" && "$ROOT" != none ]]; then o=$(rsh 'ls -l /dev/block/by-name/'); fi
  printf '%s\n' "$o" | grep -vE ' mmcblk[0-9]+(boot[0-9]+|rpmb)? -> '   # skip whole-disk links
}
latest_backup() { ls -1dt "$WORKDIR"/backup-* 2>/dev/null | head -1; }
pick_backup() {
  local list i=1 d sel
  mapfile -t list < <(ls -1dt "$WORKDIR"/backup-* 2>/dev/null)
  ((${#list[@]})) || { err "No backups in $WORKDIR."; return 1; }
  echo "Backups:" >&2
  for d in "${list[@]}"; do printf '  %d) %s  %s  [%s]\n' "$i" "$(basename "$d")" "$(du -sh "$d" 2>/dev/null | cut -f1)" "$(backup_method "$d" || true)" >&2; ((i++)); done
  sel=$(ask "Number" 1)
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#list[@]} )) || { err "Invalid choice"; return 1; }
  printf '%s' "${list[sel-1]}"
}

# =============================================================================
#  1. BACKUP
# =============================================================================
backup_compare() {
  cat <<EOF
${B}Backup over network (ADB + root) vs USB (Loader mode) — the difference${N}

                         Network / USB via ADB          USB in Loader mode
  What is read           whole eMMC, sector 0 → end     whole eMMC, sector 0 → end
  Bootloader, GPT,       yes                            yes
   serial number, MAC
  mmcblk*boot0/boot1     yes (separate files)           no
  Android during         running                        powered off
   reading
  System partitions      exact copy (read-only)         exact copy
   boot, super, vbmeta,
   dtbo, recovery, uboot
  userdata, metadata,    live snapshot: unfinished      exact copy
   cache, misc           writes possible
  Root                   required (su is in firmware)   not required
  Speed (~29 GiB)        Wi-Fi: an hour or more;        USB 2.0: ~30–60 min
                         Ethernet is faster
  Verification           size + SHA-256 of small        image size
                         partitions

Bottom line: for a firmware rollback the network backup is complete — everything needed to boot is
copied exactly. Only data differs (userdata etc.): when restoring from a "live" snapshot the
file system may need a check and the latest changes may be lost
(a rollback usually wipes userdata with a factory reset anyway).

Recommendation: once — a reference backup over USB in Loader mode (before any changes);
after that — over the network before each step. Before a network backup close apps on the panel
and use Ethernet: if Wi-Fi drops the image will be incomplete (the script checks this).
EOF
}

mark_backup() { # mark_backup <dir> <adb-live|loader|light>
  local d="$1" m="$2"
  {
    echo "method=$m"
    echo "date=$(date '+%F %T')"
    echo "link=${LINK:-?}"
    echo "root=${ROOT:-?}"
    case "$m" in
      adb-live) echo "note=Taken on running Android: system partitions exact, userdata/metadata/cache/misc — live snapshot" ;;
      loader)   echo "note=Taken in Loader mode: Android off, fully consistent copy" ;;
      light)    echo "note=Light backup: properties, APKs, settings only — no memory image" ;;
    esac
  } > "$d/backup-method.txt"
}
backup_method() { sed -n 's/^method=//p' "$1/backup-method.txt" 2>/dev/null; }

backup_light() { # backup_light <dir>  — no root: properties, packages, APKs, settings
  local d="$1"; mkdir -p "$d/apk"
  say "Light backup (no root): properties, packages, stock APKs, settings"
  ash getprop > "$d/getprop.txt"
  ash pm list packages -f > "$d/packages.txt"
  ash pm list packages -3 > "$d/packages-3rd.txt"
  byname > "$d/by-name.txt"
  ash cat /proc/partitions > "$d/partitions.txt"
  ash cmd package resolve-activity -c android.intent.category.HOME -a android.intent.action.MAIN > "$d/home-launcher.txt"
  for ns in global secure system; do ash settings list "$ns" > "$d/settings-$ns.txt"; done
  local p f
  while read -r p; do
    p=${p#package:}; [[ -z "$p" ]] && continue
    [[ "$p" =~ $PA_PATTERN ]] && continue
    for f in $(ash pm path "$p" | cut -d: -f2); do
      a pull "$f" "$d/apk/${p}__$(basename "$f")" >/dev/null 2>&1 && printf '.'
    done
  done < "$d/packages-3rd.txt"
  echo; ok "Third-party/stock APKs: $(ls "$d/apk" | wc -l) files"
  echo "Don't forget to back up Panel Assistant settings (.hpb): http://${PANEL_IP:-IP}:8888/ → Install → Backup"
}

# ------------------------------------------------------- download progress indicator
ms_now() { local t=${EPOCHREALTIME/[.,]/}; echo $(( t / 1000 )); }
hbytes() { # hbytes <bytes> → «12.34 GiB» / «512.0 MiB»
  local b=${1:-0}
  if (( b >= 1073741824 )); then printf '%d.%02d GiB' $((b/1073741824)) $(( b%1073741824*100/1073741824 ))
  elif (( b >= 1048576 )); then printf '%d.%d MiB' $((b/1048576)) $(( b%1048576*10/1048576 ))
  elif (( b >= 1024 )); then printf '%d KiB' $((b/1024))
  else printf '%d B' "$b"; fi
}
hrate() { printf '%s/s' "$(hbytes "${1:-0}")"; }
htime() { local s=${1:-0}; (( s < 0 )) && { printf -- '--:--'; return; }; (( s >= 3600 )) && printf '%d:%02d:%02d' $((s/3600)) $((s%3600/60)) $((s%60)) || printf '%d:%02d' $((s/60)) $((s%60)); }

progress_watch() { # progress_watch <file> <total bytes> <label> <pid> — percent, speed, time left
  local f="$1" total="${2:-0}" label="$3" pid="$4"
  local start now cur=0 prev=0 tprev rate=0 inst avg pct=0 eta=0 fill bar el last_log=0 tty=0 w=24
  [[ -t 2 ]] && tty=1
  start=$(ms_now); tprev=$start
  while :; do
    local alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    now=$(ms_now); cur=$(stat -c %s "$f" 2>/dev/null || echo 0)
    if (( now > tprev )); then
      inst=$(( (cur - prev) * 1000 / (now - tprev) ))
      (( rate == 0 )) && rate=$inst || rate=$(( (rate * 2 + inst) / 3 ))   # smoothing
    fi
    prev=$cur; tprev=$now; el=$(( (now - start) / 1000 ))
    avg=$(( now > start ? cur * 1000 / (now - start) : 0 ))
    if (( total > 0 )); then
      pct=$(( cur * 1000 / total )); (( pct > 1000 )) && pct=1000
      fill=$(( pct * w / 1000 )); printf -v bar '%*s' "$fill" ''; bar=${bar// /#}; printf -v bar '%-*s' "$w" "$bar"; bar=${bar// /.}
      eta=$(( avg > 0 && cur < total ? (total - cur) / avg : (cur >= total ? 0 : -1) ))
    fi
    if (( ! alive )); then
      (( tty )) && printf '\r\033[K' >&2
      if (( total > 0 )); then
        printf '  %-14s %3d.%d%%  %s  in %s, average %s' "$label" $((pct/10)) $((pct%10)) "$(hbytes "$cur")" "$(htime "$el")" "$(hrate "$avg")" >&2
      else printf '  %-14s %s  in %s, average %s' "$label" "$(hbytes "$cur")" "$(htime "$el")" "$(hrate "$avg")" >&2; fi
      return 0
    fi
    if (( tty )); then
      if (( total > 0 )); then
        printf '\r\033[K  %-14s [%s] %3d.%d%%  %s / %s  %s  left %s' "$label" "$bar" $((pct/10)) $((pct%10)) \
          "$(hbytes "$cur")" "$(hbytes "$total")" "$(hrate "$rate")" "$(htime "$eta")" >&2
      else printf '\r\033[K  %-14s %s  %s' "$label" "$(hbytes "$cur")" "$(hrate "$rate")" >&2; fi
    elif (( el - last_log >= 30 )); then   # not a terminal (log): one line every 30 s
      last_log=$el; printf '  %s: %d.%d%%, %s, %s\n' "$label" $((pct/10)) $((pct%10)) "$(hbytes "$cur")" "$(hrate "$rate")" >&2
    fi
    sleep 0.5
  done
}

fetch_to() { # fetch_to <file> <total bytes> <label> <command…> — command stdout → file, with progress
  local f="$1" total="$2" label="$3"; shift 3
  : > "$f"
  "$@" > "$f" &
  local pid=$! rc
  trap 'kill '"$pid"' 2>/dev/null' INT TERM
  progress_watch "$f" "$total" "$label" "$pid"
  wait "$pid"; rc=$?
  trap - INT TERM
  return $rc
}

run_watch() { # run_watch <file> <total bytes> <label> <log> <command…> — the command writes the file itself
  local f="$1" total="$2" label="$3" log="$4"; shift 4
  "$@" > "$log" 2>&1 &
  local pid=$! rc
  trap 'kill '"$pid"' 2>/dev/null' INT TERM
  progress_watch "$f" "$total" "$label" "$pid"
  wait "$pid"; rc=$?
  trap - INT TERM
  return $rc
}

backup_adb_full() { # over network or USB, root required
  local d="$1"
  detect_root
  [[ "$ROOT" == none ]] && { err "Root is required (su or adb root). Use «Loader over USB»."; return 1; }
  local first disk disk_name size
  first=$(byname | awk '/->/ {print $NF; exit}')
  disk=${first%p[0-9]*}; disk_name=$(basename "$disk")
  size=$(( $(num "$(ash cat "/sys/block/$disk_name/size")") * 512 ))
  (( size > 0 )) || { err "Could not determine eMMC size"; return 1; }
  ok "eMMC: $disk ($((size/1024/1024)) MiB)"
  echo "What to save?"
  echo "  1) Whole eMMC as one image (as in Loader mode; ~$((size/1024/1024/1024)) GiB)"
  echo "  2) Partitions separately (except userdata)"
  echo "  3) Both"
  local c; c=$(ask "Choice" 3)
  [[ "$LINK" == net ]] && warn "Over Wi-Fi a full image takes an hour or more; over Ethernet/USB it is faster."
  echo "The backup is taken on running Android: system partitions will be exact, userdata/metadata —"
  echo "a live snapshot. A fully consistent copy is only possible in Loader mode (menu 1 → 2)."
  if yes_no "Stop third-party apps during the backup (cleaner data snapshot)?"; then
    local p3
    for p3 in $(ash pm list packages -3 | cut -d: -f2); do
      [[ "$p3" =~ $PA_PATTERN ]] && continue
      ash am force-stop "$p3"
    done
    ok "Third-party apps stopped"
  fi
  rsh sync >/dev/null 2>&1 && ok "Write buffers flushed to disk (sync)"
  mark_backup "$d" adb-live
  mkdir -p "$d/parts"
  if [[ "$c" == 1 || "$c" == 3 ]]; then
    say "Reading the whole eMMC → smt156-full.img"
    fetch_to "$d/smt156-full.img" "$size" "eMMC" rexec_out "dd if=$disk bs=4194304 2>/dev/null"; echo >&2
    local got; got=$(stat -c %s "$d/smt156-full.img")
    [[ "$got" -eq "$size" ]] && ok "Full image: $got bytes" || err "Size mismatch: $got of $size — repeat."
    rsh "ls -l /dev/block/${disk_name}boot0 /dev/block/${disk_name}boot1 2>/dev/null" | grep -q boot0 && {
      local bsz
      for bp in boot0 boot1; do
        bsz=$(num "$(rsh "blockdev --getsize64 /dev/block/${disk_name}$bp")")
        fetch_to "$d/emmc-$bp.img" "$bsz" "emmc-$bp" rexec_out "dd if=/dev/block/${disk_name}$bp bs=1048576 2>/dev/null"; echo >&2
      done
      ok "eMMC hardware boot areas: emmc-boot0/1.img"; }
  fi
  if [[ "$c" == 2 || "$c" == 3 ]]; then
    say "Reading partitions"
    local name target psize rsum lsum
    while read -r name target; do
      [[ "$name" == userdata ]] && continue
      psize=$(num "$(rsh "blockdev --getsize64 $target")")
      fetch_to "$d/parts/$name.img" "$psize" "$name" rexec_out "dd if=$target bs=4194304 2>/dev/null"; printf '  ' >&2
      [[ "$(stat -c %s "$d/parts/$name.img")" -eq "$psize" ]] || printf '%s' "${Y}size mismatch ${N}"
      if (( psize < 600*1024*1024 )); then
        rsum=$(rsh "sha256sum $target" | cut -d' ' -f1); lsum=$(sha256sum "$d/parts/$name.img" | cut -d' ' -f1)
        [[ "$rsum" == "$lsum" ]] && echo "${G}ok${N}" || echo "${R}hash mismatch${N}"
      else echo "(no hash check)"; fi
    done < <(byname | awk '/->/ {print $(NF-2), $NF}')
  fi
  echo "Note: userdata and metadata are read live (mounted). For an exact copy use a Loader-mode backup."
}

backup_loader() { # USB, Loader mode, no root needed
  local d="$1"
  to_loader || return 1
  rk rfi 2>&1 | tee "$d/flash-info.txt"
  rk ppt 2>&1 | tee "$d/partition-table.txt"
  local sectors mb; sectors=$(grep -oE '[0-9]+ Sectors' "$d/flash-info.txt" | head -1 | cut -d' ' -f1)
  if [[ -z "$sectors" ]]; then
    mb=$(grep -oE 'Flash Size: *[0-9]+ *MB' "$d/flash-info.txt" | grep -oE '[0-9]+' | head -1)
    [[ -n "$mb" ]] && { sectors=$(( mb * 2048 )); warn "Sector count derived from the size: $mb MB → $sectors sectors."; }
  fi
  if [[ -z "$sectors" ]]; then
    warn "rkdeveloptool rfi did not return the memory size (output above)."
    sectors=$(ask "Could not read the sector count. Enter it manually (Flash Size in sectors)")
  fi
  [[ "$sectors" =~ ^[0-9]+$ ]] || { err "No sector count"; return 1; }
  say "Reading the whole eMMC: $sectors sectors (~$((sectors/2048)) MiB). Do not touch the cable."
  run_watch "$d/smt156-full.img" $((sectors*512)) "eMMC" "$d/rkdeveloptool-rl.log" rk rl 0 "$sectors" "$d/smt156-full.img" \
    || { echo >&2; err "Read error (log: $d/rkdeveloptool-rl.log)"; return 1; }
  echo >&2
  [[ -n "$RK_SUDO" ]] && sudo chown "$(id -un):" "$d/smt156-full.img" "$d/rkdeveloptool-rl.log" 2>/dev/null
  local got; got=$(stat -c %s "$d/smt156-full.img")
  [[ "$got" -eq $((sectors*512)) ]] && ok "Full image: $got bytes" || err "Size $got ≠ $((sectors*512))"
  mark_backup "$d" loader
  rk rd >/dev/null 2>&1; ok "Panel is rebooting into Android"
}

split_image() { # split the full image into partitions using GPT
  local d="$1" img="$1/smt156-full.img"
  [[ -f "$img" ]] || return 0
  need sgdisk "sudo pacman -S gptfdisk" || return 0
  sgdisk -p "$img" > "$d/gpt.txt" 2>&1 && ok "GPT table is readable" || { err "GPT unreadable — incomplete image?"; return 1; }
  yes_no "Split the full image into separate partitions (needs sudo and as much free space again)?" || return 0
  local loop dev name
  loop=$(sudo losetup -Pf --show -r "$img") || return 1
  mkdir -p "$d/parts"
  for dev in "${loop}"p*; do
    name=$(lsblk -no PARTLABEL "$dev"); [[ -z "$name" ]] && continue
    [[ -f "$d/parts/$name.img" ]] && continue
    sudo dd if="$dev" of="$d/parts/$name.img" bs=4M status=none && printf '  %s\n' "$name"
  done
  sudo chown -R "$(id -un)": "$d/parts"; sudo losetup -d "$loop"
}

finish_backup() {
  local d="$1"
  say "Checksums"
  ( cd "$d" && find . -type f ! -name SHA256SUMS.txt -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS.txt )
  [[ -f "$d/backup-method.txt" ]] || mark_backup "$d" light
  ok "Backup: $d ($(du -sh "$d" | cut -f1)), method: $(backup_method "$d")"
  sed -n 's/^note=/    /p' "$d/backup-method.txt"
  echo "Keep 2 copies on different media. The image holds personal data and Wi-Fi passwords: do not publish it."
}

menu_backup() {
  local d; d="$WORKDIR/backup-$(stamp)"
  echo "${B}1. Backup${N}"
  echo "  1) Over network or USB via ADB (root required) — whole eMMC; data read live"
  echo "  2) USB in Loader mode (no root) — whole eMMC, fully consistent copy"
  echo "  3) Light backup only (no root): properties, APKs, settings"
  echo "  4) How methods 1 and 2 differ"
  echo "  5) Panel stuck on the logo / PC does not see it in Loader — USB check and hints"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) connect_panel || return; mkdir -p "$d"; backup_light "$d"; backup_adb_full "$d"; split_image "$d"; finish_backup "$d" ;;
    2) rk_check || return
       if rk_present; then
         ok "Panel is already in Loader/MaskROM mode — skipping the light ADB backup"; mkdir -p "$d"
       else
         connect_panel || { rk_help; return; }
         mkdir -p "$d"; backup_light "$d"
         echo "For Loader mode the panel must be connected to the PC with a USB-C cable (the panel's USB-C port)."
       fi
       backup_loader "$d" && split_image "$d"; finish_backup "$d" ;;
    3) connect_panel || return; mkdir -p "$d"; backup_light "$d"; finish_backup "$d" ;;
    4) backup_compare; pause; menu_backup ;;
    5) rk_check && rk_help; pause; menu_backup ;;
    *) return ;;
  esac
}

# =============================================================================
#  2. PANEL ASSISTANT ROLLBACK
# =============================================================================
restore_launcher() {
  local b; b=$(latest_backup)
  local f="$b/home-launcher.txt" pkg act
  if [[ -f "$f" ]]; then
    pkg=$(grep -m1 -oE 'packageName=[^ ]+' "$f" | cut -d= -f2)
    act=$(grep -m1 -oE ' name=[^ ]+' "$f" | cut -d= -f2)
  fi
  [[ "${pkg:-}" =~ $PA_PATTERN ]] && { warn "Panel Assistant was already the launcher in the backup"; pkg=""; }
  if [[ -z "${pkg:-}" || -z "${act:-}" ]]; then
    warn "Stock launcher not found in the backup. Options:"
    ash 'cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME' | grep / | sed 's/^/    /'
    local comp; comp=$(ask "Enter the launcher component (package/activity) or leave empty to skip")
    [[ -z "$comp" ]] && return 0
    pkg=${comp%%/*}; act=${comp#*/}
  fi
  [[ "$act" == .* ]] && act="$pkg$act"
  if ash pm list packages | grep -q "package:$pkg\$"; then
    ash cmd package set-home-activity "$pkg/$act" && ok "Home screen: $pkg/$act"
  else
    local apk; apk=$(ls "$b"/apk/"${pkg}"__*.apk 2>/dev/null)
    if [[ -n "$apk" ]]; then a install-multiple -r $apk && ash cmd package set-home-activity "$pkg/$act" && ok "Launcher reinstalled"
    else warn "Package $pkg is neither on the panel nor in the backup."; fi
  fi
}

reinstall_vendor_apks() {
  local b; b=$(latest_backup); [[ -d "$b/apk" ]] || return 0
  local p apks
  while read -r p; do
    p=${p#package:}; [[ -z "$p" || "$REMOVED" == *" $p "* || "$p" =~ $PA_PATTERN ]] && continue
    ash pm list packages | grep -q "package:$p\$" && continue
    apks=$(ls "$b"/apk/"${p}"__*.apk 2>/dev/null); [[ -z "$apks" ]] && continue
    yes_no "Package $p is missing — install from the backup?" && a install-multiple -r $apks
  done < "$b/packages-3rd.txt"
}

rollback_pa() {
  connect_panel || return
  say "Removing Panel Assistant"
  local pkgs p
  pkgs=$(ash pm list packages | grep -iE "$PA_PATTERN" | cut -d: -f2)
  if [[ -z "$pkgs" ]]; then ok "No Panel Assistant packages found"
  else
    echo "$pkgs" | sed 's/^/    /'
    if yes_no "Remove these packages?"; then
      for p in $pkgs; do
        REMOVED+="$p "
        a uninstall "$p" 2>&1 | grep -q Success && ok "Removed $p" || {
          warn "$p cannot be removed normally (system app?) — disabling for user 0"
          ash pm uninstall --user 0 "$p"; }
      done
    fi
  fi
  local extra; extra=$(ash pm list packages | grep -iE 'wallpanelcontrol|com\.termux|\.ava|knoop7' | cut -d: -f2)
  if [[ -n "$extra" ]]; then
    echo "Additional apps from the guide were found:"; echo "$extra" | sed 's/^/    /'
    if yes_no "Remove them too?"; then for p in $extra; do REMOVED+="$p "; a uninstall "$p" >/dev/null 2>&1 && ok "Removed $p"; done; fi
  fi
  restore_launcher
  reinstall_vendor_apks
  echo
  echo "Left to do in Home Assistant: Settings → Devices & services → Panel Assistant → panel → ⋮ → Delete."
  echo "If you installed the bridge/WallPanelControl, delete their MQTT/integration devices there as well."
}

restore_partitions() {
  local b; b=$(pick_backup) || return
  local parts="$b/parts"
  [[ -d "$parts" ]] || { err "The backup has no parts/ folder (split the image: menu 1 → split)."; split_image "$b"; [[ -d "$parts" ]] || return; }
  ( cd "$b" && sha256sum -c --quiet SHA256SUMS.txt ) && ok "Backup checksums are OK" || { err "Backup is corrupted!"; return 1; }
  local default="boot dtbo vbmeta recovery misc super" list=() n
  for n in $default; do [[ -f "$parts/$n.img" ]] && list+=("$n"); done
  echo "Partitions to be written: ${list[*]}"
  echo "Optionally you can restore data «as at backup time»: metadata + userdata (only to THIS same panel)."
  local withdata=no; yes_no "Restore metadata and userdata as well?" && withdata=yes
  if [[ $withdata == yes && "$(backup_method "$b")" == adb-live ]]; then
    warn "metadata and userdata in this backup were taken on a running panel (live)."
    warn "A file system check at boot and loss of the latest changes are possible."
    yes_no "Restore the data from this backup anyway?" || withdata=no
  fi
  [[ $withdata == yes ]] && for n in metadata userdata; do [[ -f "$parts/$n.img" ]] && list+=("$n"); done
  confirm_word "Writing partitions ${list[*]} to the panel. Bootloader and partition table are not touched." || return
  to_loader || return
  for n in "${list[@]}"; do
    printf '  %-10s ' "$n"; rk wlx "$n" "$parts/$n.img" >/dev/null 2>&1 && echo "${G}ok${N}" || echo "${R}ERROR${N}"
  done
  rk rd >/dev/null 2>&1; ok "Rebooting. If it hangs on the logo — recovery → Wipe data."
}

restore_full_image() {
  local b; b=$(pick_backup) || return
  local img="$b/smt156-full.img"
  [[ -f "$img" ]] || { err "The backup has no smt156-full.img"; return 1; }
  warn "Last resort: writing the whole eMMC from sector 0 in Loader mode."
  warn "Use only if the partition table changed and per-partition restore is impossible."
  [[ "$(backup_method "$b")" == adb-live ]] && warn "The image was taken over the network on a running panel: the system part is exact, userdata is a live snapshot (a data reset may be needed after writing)."
  confirm_word "Overwrite ALL panel memory with $(basename "$b")/smt156-full.img?" || return
  to_loader || return
  rk wl 0 "$img" && ok "Written" || err "Write error"
  rk rd >/dev/null 2>&1
}

factory_reset() {
  connect_panel || return
  warn "An Android reset wipes userdata: apps, Wi-Fi, settings."
  yes_no "Reboot the panel into recovery for a reset?" || return
  a reboot recovery
  echo "In the recovery menu: use the buttons/touch to choose «Wipe data/factory reset» → Yes → «Reboot system now»."
}

menu_rollback() {
  echo "${B}2. Panel Assistant rollback${N}"
  echo "  1) Remove Panel Assistant and restore the stock launcher (no reflashing)"
  echo "  2) Factory reset Android (recovery)"
  echo "  3) Restore system partitions from a backup (USB, Loader mode)"
  echo "  4) Write the full eMMC image from a backup (last resort)"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) rollback_pa ;; 2) factory_reset ;; 3) restore_partitions ;; 4) restore_full_image ;; *) return ;;
  esac
}

# =============================================================================
#  3. FIRMWARE + PANEL ASSISTANT INSTALL
# =============================================================================
FW_FILE=""; FW_OUT=""
rk_tools() { # Rockchip firmware unpacker (RKFW/RKAF) in Python — no external programs
  RKUNPACK="$WORKDIR/tools/rkunpack.py"
  need python3 "sudo pacman -S python" || return 1
  mkdir -p "$WORKDIR/tools"
  cat > "$RKUNPACK" <<'RKPY'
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
RKPY
}

fw_check() {
  FW_FILE=$(ask "Path to the firmware file" "${FW_FILE:-$HOME/firmware.img}")
  FW_FILE="${FW_FILE/#\~/$HOME}"
  [[ -f "$FW_FILE" ]] || { err "File not found: $FW_FILE"; return 1; }
  FW_FILE=$(realpath "$FW_FILE")
  FW_OUT="$WORKDIR/fw-$(basename "${FW_FILE%.*}")"; mkdir -p "$FW_OUT"
  say "Checking $(basename "$FW_FILE") ($(du -h "$FW_FILE" | cut -f1))"
  sha256sum "$FW_FILE" | tee "$FW_OUT/firmware.sha256"
  local magic; magic=$(head -c 4 "$FW_FILE")
  case "$magic" in
    RKFW|RKAF)
      ok "Format: Rockchip package ($magic)"
      rk_tools || return 1
      local md5=(); [[ "$magic" == RKFW ]] && yes_no "Verify the firmware file MD5 (one more read of the file, ~1 min)?" && md5=(--md5)
      rm -rf "$FW_OUT/out"
      python3 -I "$RKUNPACK" "$FW_FILE" "$FW_OUT/out" "${md5[@]}" | tee "$FW_OUT/unpack.txt"
      (( PIPESTATUS[0] == 0 )) || { err "Unpacking failed (see $FW_OUT/unpack.txt)"; return 1; }
      ;;
    *)
      if [[ "$(dd if="$FW_FILE" bs=1 skip=512 count=8 2>/dev/null)" == "EFI PART" ]]; then
        ok "Format: raw eMMC image (GPT)"; need sgdisk "sudo pacman -S gptfdisk" || return 1
        sgdisk -p "$FW_FILE" | tee "$FW_OUT/gpt.txt"
        local loop dev name; loop=$(sudo losetup -Pf --show -r "$FW_FILE") || return 1
        mkdir -p "$FW_OUT/out/Image"
        for dev in "${loop}"p*; do name=$(lsblk -no PARTLABEL "$dev"); [[ -n "$name" ]] && sudo dd if="$dev" of="$FW_OUT/out/Image/$name.img" bs=4M status=none; done
        sudo chown -R "$(id -un)": "$FW_OUT"; sudo losetup -d "$loop"
      else err "Unknown format (first bytes: $(head -c 8 "$FW_FILE" | od -An -tx1 | tr -d ' \n'))"; return 1; fi
      ;;
  esac
  [[ -d "$FW_OUT/out" ]] || { err "Unpacking failed"; return 1; }
  ls -lh "$FW_OUT/out/Image" 2>/dev/null | sed 's/^/    /'
  echo "Next — checking that the firmware is for SMT156: searching for the model string in all images (with super.img — a few minutes)."
  if yes_no "Skip the model check? Only if you are sure the file is for SMT156 of your revision"; then
    warn "Model check skipped at your choice. Firmware for another model may fail to boot."
  else
    say "Checking that it matches SMT156"
    local ids; ids=$(grep -a -o -h 'ZX-SMT[A-Za-z0-9._-]*' "$FW_OUT"/out/Image/*.img 2>/dev/null | sort -u | head -5)
    echo "Build strings in the firmware: ${ids:-not found (compressed partition?)}"
    local cur=""
    for f in "$(latest_backup)/getprop.txt" "$WORKDIR/diag-latest/getprop.txt"; do
      [[ -f "$f" ]] && cur=$(grep -m1 'ro.build.display.id' "$f") && break
    done
    echo "Current panel firmware (from the backup): ${cur:-no data}"
    local cur_rev fw_rev
    cur_rev=$(grep -oE 'ZX-SMT156-R[0-9]+V[0-9.]+[A-Z]?' <<<"$cur" | head -1)
    fw_rev=$(grep -oE 'ZX-SMT156-R[0-9]+V[0-9.]+[A-Z]?' <<<"$ids" | sort -u | head -1)
    if [[ -n "$cur_rev" && -n "$fw_rev" && "$cur_rev" != "$fw_rev" ]]; then
      warn "Board revision differs: panel $cur_rev, firmware $fw_rev. Check compatibility with the seller!"
      yes_no "Continue anyway?" || return 1
    fi
    if grep -q 'ZX-SMT156' <<<"$ids"; then ok "Firmware for SMT156${fw_rev:+ ($fw_rev)}"
    elif grep -q 'ZX-SMT' <<<"$ids"; then err "Firmware for a DIFFERENT model: $ids — do NOT flash!"; return 1
    else warn "Model not detected — make sure with the seller that the file is for SMT156 of your revision."; fi
  fi
  [[ -f "$FW_OUT/out/parameter.txt" ]] || { [[ -f "$FW_OUT/out/Image/parameter.txt" ]] && cp "$FW_OUT/out/Image/parameter.txt" "$FW_OUT/out/parameter.txt"; }
  [[ -f "$FW_OUT/out/parameter.txt" ]] && {
    grep -oE '\([^)]+\)' "$FW_OUT/out/parameter.txt" | tr -d '()' | cut -d: -f1 > "$FW_OUT/fw-partitions.txt"
    echo "Firmware partitions: $(tr '\n' ' ' < "$FW_OUT/fw-partitions.txt")"
    local bk; bk=$(latest_backup)
    if [[ -f "$bk/by-name.txt" ]]; then
      awk '/->/ && $(NF-2) !~ /^mmcblk/ {print $(NF-2)}' "$bk/by-name.txt" | sort > "$FW_OUT/cur-partitions.txt"
      if diff <(sort "$FW_OUT/fw-partitions.txt") "$FW_OUT/cur-partitions.txt" >/dev/null; then ok "Partition table matches the panel"
      else warn "Partition table DIFFERS — per-partition flashing will not work, rollback will be harder:"
        diff <(sort "$FW_OUT/fw-partitions.txt") "$FW_OUT/cur-partitions.txt" | sed 's/^/    /'; fi
    fi
  }
  return 0
}

fw_flash_parts() {
  [[ -d "$FW_OUT/out/Image" ]] || { fw_check || return; }
  local img="$FW_OUT/out/Image" list=() n f
  for f in "$img"/*.img; do
    n=$(basename "$f" .img)
    case "$n" in uboot|trust|MiniLoaderAll|parameter|update-script|recover-script) continue ;; esac
    list+=("$n")
  done
  echo "Partitions to write: ${list[*]}"
  echo "Bootloader (uboot, MiniLoader) and partition table are NOT touched."
  local with_uboot=no; [[ -f "$img/uboot.img" ]] && yes_no "Also write uboot.img (only if it does not boot without it)?" && with_uboot=yes
  [[ $with_uboot == yes ]] && list+=("uboot")
  confirm_word "A full reflash erases apps and Panel Assistant. Is the backup done?" || return
  to_loader || return
  for n in "${list[@]}"; do
    printf '  %-12s ' "$n"
    if rk wlx "$n" "$img/$n.img" >/dev/null 2>&1; then echo "${G}ok${N}"
    else echo "${Y}skipped (no such partition on the panel?)${N}"; fi
  done
  rk rd >/dev/null 2>&1
  ok "Done. The first boot takes up to 10 minutes. Stuck on the logo > 10 min → recovery → Wipe data."
}

fw_flash_full() {
  [[ -n "$FW_FILE" && -d "$FW_OUT/out/Image" ]] || { fw_check || return; }
  local ut; ut=$(command -v upgrade_tool || true)
  [[ -z "$ut" && -x "$WORKDIR/tools/upgrade_tool" ]] && ut="$WORKDIR/tools/upgrade_tool"
  if [[ -z "$ut" ]]; then
    echo "upgrade_tool (Rockchip's closed-source program) not found. Options:"
    echo "  1) Flash the whole firmware via rkdeveloptool — same as «upgrade_tool uf»: loader, partition table, all images"
    echo "  2) Give the path to upgrade_tool (file or Linux_Upgrade_Tool folder)"
    echo "  3) Download upgrade_tool (a copy from GitHub vicharak-in/Linux_Upgrade_Tool, not from Rockchip)"
    echo "  0) Back"
    case "$(ask "Choice" 1)" in
      1) fw_flash_full_rk; return ;;
      3) ut_download || return 1; ut="$WORKDIR/tools/upgrade_tool" ;;
      2) ut=$(ask "Path to upgrade_tool"); ut="${ut/#\~/$HOME}"; [[ -d "$ut" ]] && ut="$ut/upgrade_tool" ;;
      *) return ;;
    esac
  fi
  [[ -f "$ut" && ! -x "$ut" ]] && chmod +x "$ut" 2>/dev/null   # unzipping often loses the exec bit
  [[ -x "$ut" ]] || { err "upgrade_tool not found: $ut"; return 1; }
  warn "upgrade_tool uf will update the bootloader and partition table. The lf/ef commands are NOT used."
  confirm_word "Flash the whole $(basename "$FW_FILE")?" || return
  to_loader || return
  sudo "$ut" uf "$FW_FILE" && ok "Flashing finished" || err "upgrade_tool returned an error"
}

ut_download() { # upgrade_tool from a third-party GitHub mirror
  local dst="$WORKDIR/tools/upgrade_tool" url="https://raw.githubusercontent.com/vicharak-in/Linux_Upgrade_Tool/HEAD/upgrade_tool"
  warn "upgrade_tool is Rockchip's closed-source program. This is a copy from the vicharak-in/Linux_Upgrade_Tool repository"
  warn "(board maker Vicharak), not from Rockchip: authenticity cannot be verified, and it runs through sudo."
  yes_no "Download it to $dst?" || return 1
  need curl "sudo pacman -S curl" || return 1
  mkdir -p "$WORKDIR/tools"
  curl -fL --retry 2 "$url" -o "$dst.part" || { rm -f "$dst.part"; err "Download failed: $url"; return 1; }
  [[ "$(head -c 4 "$dst.part" | od -An -tx1 | tr -d ' ')" == 7f454c46 ]] || { rm -f "$dst.part"; err "The downloaded file is not a Linux program (ELF)."; return 1; }
  mv -f "$dst.part" "$dst"; chmod +x "$dst"
  ok "upgrade_tool: $dst"
  echo "  SHA-256: $(sha256sum "$dst" | cut -d' ' -f1)"
  have ldd && ldd "$dst" 2>/dev/null | grep -q 'not found' && warn "Missing libraries: $(ldd "$dst" | grep 'not found' | awk '{print $1}' | tr '\n' ' ')(sudo pacman -S libusb)"
  echo "  $("$dst" -v 2>&1 | grep -m1 -iE 'version|ver' || echo 'the program did not report its version')"
}

fw_flash_full_rk() { # full flash without upgrade_tool: ul (loader) → gpt (table) → wlx of all images
  local out="$FW_OUT/out" img="$FW_OUT/out/Image" ldr par n f list=() files=()
  ldr=$(ls "$img"/MiniLoaderAll*.bin "$out"/MiniLoaderAll*.bin 2>/dev/null | head -1)
  par="$out/parameter.txt"; [[ -f "$par" ]] || par="$img/parameter.txt"
  [[ -f "$ldr" ]] || { err "The firmware has no MiniLoaderAll.bin — full flashing this way is impossible."; return 1; }
  [[ -f "$par" ]] || { err "The firmware has no parameter.txt — full flashing this way is impossible."; return 1; }
  rk_check || return 1
  local rkh; rkh=$(rkdeveloptool -h 2>&1)
  if ! grep -q 'UpgradeLoader' <<<"$rkh" || ! grep -q 'WriteGPT' <<<"$rkh"; then
    err "Your rkdeveloptool does not support ul/gpt — update it: yay -S rkdeveloptool-git --rebuild"; return 1
  fi
  for n in $(grep -oE '\([^)]+\)' "$par" | tr -d '()' | cut -d: -f1); do   # partitions from parameter.txt
    f=""
    [[ -f "$out/package-file" ]] && f=$(awk -v n="$n" '$1==n {print $2; exit}' "$out/package-file")
    [[ -n "$f" && -f "$out/$f" ]] && f="$out/$f" || f="$img/$n.img"
    [[ -f "$f" ]] && { list+=("$n"); files+=("$f"); }
  done
  ((${#list[@]})) || { err "No images found for the partitions in parameter.txt"; return 1; }
  echo "Loader:          $(basename "$ldr")"
  echo "Partition table: $(basename "$par") → GPT"
  echo "Images:          ${list[*]}"
  warn "This is a full reflash: the loader and partition table are updated, data and Panel Assistant are erased."
  warn "Whole-memory erase commands (ef/lf) are not used: serial number and MAC are not touched."
  confirm_word "Flash the whole $(basename "$FW_FILE") via rkdeveloptool? Is the backup done?" || return
  to_loader || return
  printf '  %-14s ' "loader"; if rk ul "$ldr" >/dev/null 2>&1; then echo "${G}ok${N}"; else echo "${R}ERROR${N}"; err "Loader not written — stopping here (partition table and images untouched)."; return 1; fi
  printf '  %-14s ' "gpt"; if rk gpt "$par" >/dev/null 2>&1; then echo "${G}ok${N}"; else echo "${R}ERROR${N}"; err "Partition table not written — not writing images. Retry or restore a backup (menu 2 → 4)."; return 1; fi
  local i bad=0
  for i in "${!list[@]}"; do
    printf '  %-14s %8s MiB\n' "${list[$i]}" "$(( $(stat -c %s "${files[$i]}") / 1048576 ))"
    if rk wlx "${list[$i]}" "${files[$i]}"; then echo "  ${G}ok${N}"; else echo "  ${R}ERROR${N}"; bad=1; fi   # rkdeveloptool prints its own progress
  done
  (( bad )) && { err "Some images were not written — not rebooting. Retry the item or restore a backup (menu 2 → 4)."; return 1; }
  rk rd >/dev/null 2>&1
  ok "Done. The first boot takes up to 10 minutes. Stuck on the logo > 10 min → recovery → Wipe data."
}

# ------------------------------------------------- Panel Assistant integration in HA
PA_REPO="panel-assistant/ha-integration"
PA_MY_HACS="https://my.home-assistant.io/redirect/hacs_repository/?owner=panel-assistant&repository=ha-integration&category=integration"
PA_MY_FLOW="https://my.home-assistant.io/redirect/config_flow_start/?domain=panel_assistant"
HA_TOKEN=""          # HA long-lived token — kept in memory only, never written to disk

ha_api() { # ha_api <path> — GET to the Home Assistant REST API
  [[ -n "$HA_TOKEN" ]] || return 1
  curl -fsS -m 10 -H "Authorization: Bearer $HA_TOKEN" "${HA_URL%/}/api/$1"
}
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }   # ver_ge A B → A ≥ B
open_url() { echo "  $1"; have xdg-open && xdg-open "$1" >/dev/null 2>&1 & }

pa_integration_check() { # HA version, whether HACS and Panel Assistant are present (via API if a token is given)
  HA_URL=$(ask "Home Assistant address" "$HA_URL"); save_conf
  HA_HAS_HACS=""; HA_HAS_PA=""
  if [[ -z "$HA_TOKEN" ]] && yes_no "Check Home Assistant over the API (needs a long-lived token: profile → Security → Long-lived access tokens)?"; then
    read -r -s -p "Token (not saved to disk): " HA_TOKEN; echo
  fi
  local cfg; cfg=$(ha_api config 2>/dev/null) || { [[ -n "$HA_TOKEN" ]] && warn "The API did not answer: check the address $HA_URL and the token."; HA_VER=""; return 0; }
  HA_VER=$(grep -oE '"version": *"[^"]+"' <<<"$cfg" | head -1 | cut -d'"' -f4)
  HA_HAS_HACS=no; HA_HAS_PA=no
  grep -q '"hacs"' <<<"$cfg" && HA_HAS_HACS=yes
  grep -q '"panel_assistant"' <<<"$cfg" && HA_HAS_PA=yes
  ok "Home Assistant $HA_VER; HACS: $HA_HAS_HACS; Panel Assistant set up: $HA_HAS_PA"
  ver_ge "$HA_VER" 2026.8.3 || warn "Panel Assistant needs Home Assistant 2026.8.3 or newer — update HA first."
}

pa_integration() { # install the Panel Assistant integration into Home Assistant
  say "Panel Assistant integration in Home Assistant"
  echo "Panel Assistant is not a built-in integration: it shows up in «Add integration» only after"
  echo "downloading it from a catalog ($PA_REPO on GitHub). Home Assistant 2026.8.3 or newer is required."
  HA_VER=""; pa_integration_check
  [[ "${HA_HAS_PA:-no}" == yes ]] && { ok "The integration is already added — go on to installing on the panel (menu 3 → 4)."; return 0; }
  echo
  echo "  1) Through the HA catalog: Marketplace (HA 2026.11 and newer) or HACS — recommended, updates arrive by themselves"
  echo "  2) Without a catalog — download the latest release over SSH into /config/custom_components (needs the «Terminal & SSH» add-on)"
  echo "  3) Install HACS over SSH (if there is no HACS and HA is older than 2026.11)"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) pa_integration_catalog ;;
    2) pa_integration_ssh ;;
    3) hacs_install_ssh ;;
    *) return ;;
  esac
}

pa_integration_catalog() {
  if [[ -n "${HA_VER:-}" ]] && ver_ge "$HA_VER" 2026.11; then
    echo "Home Assistant $HA_VER: find «Panel Assistant» in the Marketplace and download it, then restart HA."
  else
    [[ -z "${HA_VER:-}" ]] && echo "Home Assistant 2026.11 and newer: find «Panel Assistant» in the Marketplace and download it. Older versions — through HACS:"
    [[ "${HA_HAS_HACS:-}" == no ]] && warn "HACS was not found in this Home Assistant — install it (item 3) or choose item 2."
    cat <<EOF
HACS → ⋮ (top right) → «Custom repositories»:
    Repository: https://github.com/$PA_REPO
    Type:       Integration
→ find «Panel Assistant» → «Download» → restart Home Assistant.
A link that opens this repository in your HA's HACS:
EOF
    open_url "$PA_MY_HACS"
  fi
  pause
  echo "After HA restarts — add the integration:"; open_url "$PA_MY_FLOW"
}

ha_ssh_target() { # ask for the Home Assistant SSH address → HA_SSH (ssh argument array)
  local host port user
  host=$(ask "Home Assistant SSH: address" "$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")")
  port=$(ask "SSH: port (Terminal & SSH add-on — 22)" 22)
  user=$(ask "SSH: user" root)
  HA_SSH=(-p "$port" -o ConnectTimeout=10 "$user@$host")
  ssh "${HA_SSH[@]}" 'ls -d /config /homeassistant 2>/dev/null' >/dev/null || { err "SSH did not connect. In HA: Settings → Add-ons → «Terminal & SSH» → key or password, port 22, start it."; return 1; }
}

pa_integration_ssh() {
  need ssh "sudo pacman -S openssh" || return 1
  warn "Install without a catalog: the integration will have to be updated the same way, with this item."
  ha_ssh_target || return 1
  ssh "${HA_SSH[@]}" 'set -e
    cd /config 2>/dev/null || cd /homeassistant
    mkdir -p custom_components; t=$(mktemp -d)
    url=$(wget -qO- https://api.github.com/repos/panel-assistant/ha-integration/releases/latest 2>/dev/null | sed -n "s/.*\"tarball_url\": *\"\([^\"]*\)\".*/\1/p" | head -1)
    [ -n "$url" ] || url=https://github.com/panel-assistant/ha-integration/archive/refs/heads/main.tar.gz
    echo "download: $url"
    wget -qO "$t/pa.tgz" "$url"; tar xzf "$t/pa.tgz" -C "$t"
    src=$(find "$t" -type d -path "*custom_components/panel_assistant" | head -1); [ -n "$src" ]
    rm -rf custom_components/panel_assistant; cp -r "$src" custom_components/; rm -rf "$t"
    grep -o "\"version\": *\"[^\"]*\"" custom_components/panel_assistant/manifest.json' \
    && ok "Integration copied to custom_components/panel_assistant" || { err "Failed (HA has no internet, or no wget/tar in SSH)"; return 1; }
  if yes_no "Restart Home Assistant now (ha core restart)?"; then ssh "${HA_SSH[@]}" 'ha core restart' && ok "HA is restarting (1–2 min)"; fi
  echo "After the restart — add the integration:"; open_url "$PA_MY_FLOW"
}

hacs_install_ssh() {
  need ssh "sudo pacman -S openssh" || return 1
  echo "HACS is installed by the official get.hacs.xyz script into /config/custom_components/hacs."
  ha_ssh_target || return 1
  ssh "${HA_SSH[@]}" 'cd /config 2>/dev/null || cd /homeassistant; wget -O - https://get.hacs.xyz | bash -' \
    && ok "HACS copied" || { err "HACS installation failed"; return 1; }
  if yes_no "Restart Home Assistant now (ha core restart)?"; then ssh "${HA_SSH[@]}" 'ha core restart'; fi
  echo "After the restart: Settings → Devices & services → Add integration → HACS (sign in with GitHub),"
  echo "then menu 3 → 6 → 1 again."
}

install_pa() {
  say "Installing Panel Assistant"
  connect_panel || return
  local model build
  model=$(ash getprop ro.product.model); build=$(ash getprop ro.build.display.id)
  echo "Model: $model | Firmware: $build | Android $(ash getprop ro.build.version.release)"
  [[ "$model" == rk3566_t ]] || warn "Model is not rk3566_t"
  [[ "$build" == ZX-SMT156* ]] || warn "Firmware string is not ZX-SMT156…"
  if [[ -z "$(panel_ip)" ]] && yes_no "The panel has no network. Connect Wi-Fi?"; then
    local ssid pass; ssid=$(ask "SSID"); read -r -s -p "Password: " pass; echo
    ash cmd wifi set-wifi-enabled enabled; ash cmd wifi connect-network "$ssid" wpa2 "$pass" || warn "Connect Wi-Fi manually"
    sleep 10
  fi
  ash settings put global stay_on_while_plugged_in 7
  ash settings put system screen_off_timeout 2147483647
  ash settings put global wifi_sleep_policy 2
  echo "WebView: $(ash dumpsys webviewupdate | grep -m1 -i 'Current WebView package' | sed -E 's/.*\): *//')"
  [[ "$LINK" == usb ]] && enable_net_adb
  local ip; ip=$(panel_ip)
  HA_URL=$(ask "Home Assistant address" "$HA_URL"); save_conf
  if ! yes_no "Is the Panel Assistant integration already in Home Assistant (visible in «Add integration»)?"; then
    pa_integration || return
  fi
  echo "  1) Install from Home Assistant (recommended)"
  echo "  2) Project console installer"
  if [[ "$(ask "Method" 1)" == 2 ]]; then
    local tmp; tmp=$(mktemp -d)
    curl -fsSL https://raw.githubusercontent.com/panel-assistant/android/main/scripts/install.sh -o "$tmp/install.sh" \
      || curl -fsSL https://raw.githubusercontent.com/maxlyth/ha-paneld/main/scripts/install.sh -o "$tmp/install.sh" \
      || { err "Could not download the installer"; return 1; }
    yes_no "Review the installer before running it?" && ${PAGER:-less} "$tmp/install.sh"
    echo "Panel address for the installer: $ip:$ADB_PORT"
    bash "$tmp/install.sh"
  else
    cat <<EOF

  1. Open $HA_URL/config/integrations/dashboard
  2. «Add integration» → Panel Assistant → «Add a panel on your network»
  3. Panel address: $ip
  4. On the panel tap «Allow» (tick «Always allow from this computer»)
  5. «Open the panel's setup page» → name, sign in as the panel user, dashboard, area
     Sign in as a separate HA user without administrator rights, local login only
     (Settings → People → «Add person»; details — README, section 3.1).
EOF
    have xdg-open && xdg-open "$HA_URL/config/integrations/dashboard" >/dev/null 2>&1 &
    pause
  fi
  local pk; pk=$(ash pm list packages | grep -iE "$PA_PATTERN" | cut -d: -f2)
  [[ -n "$pk" ]] && ok "Installed: $pk  → web UI: http://$ip:8888/" \
                 || warn "Panel Assistant not found — check Repairs in HA"
}

menu_flash() {
  echo "${B}3. Flash a new version and install Panel Assistant${N}"
  echo "  1) Check and unpack the firmware file (model, partitions)"
  echo "  2) Flash per partition (rkdeveloptool, bootloader untouched) — recommended"
  echo "  3) Flash the whole firmware (loader + partition table + all images: upgrade_tool uf or rkdeveloptool)"
  echo "  4) Install Panel Assistant"
  echo "  5) Full process: check → backup → per-partition flash → PA install"
  echo "  6) Panel Assistant integration in Home Assistant (Marketplace / HACS / SSH), if it is not in the list"
  echo "  0) Back"
  case "$(ask "Choice" 5)" in
    1) fw_check ;;
    2) fw_flash_parts ;;
    3) fw_flash_full ;;
    4) install_pa ;;
    6) pa_integration ;;
    5) fw_check || return
       yes_no "Make a fresh backup before flashing (recommended)?" && menu_backup
       fw_flash_parts || return
       say "Waiting for Android to boot…"; sleep 30
       connect_panel usb && install_pa ;;
    *) return ;;
  esac
}

# =============================================================================
#  4. DIAGNOSTICS
# =============================================================================
abs_value() { # abs_value <getevent -p output> <axis code hex, 4 digits>  → current value
  grep -E "(^|[^0-9a-f])$2 +: +value" <<<"$1" | head -1 | sed -E 's/.*value (-?[0-9]+).*/\1/'
}
num() { [[ "${1:-}" =~ ^[0-9]+$ ]] && echo "$1" || echo 0; }

diagnostics() {
  connect_panel || return
  detect_root
  local d="$WORKDIR/diag-$(stamp)"; mkdir -p "$d"
  local S="$d/summary.md"
  say "Diagnostics → $d"
  ash getprop > "$d/getprop.txt"
  prop() { grep -m1 "^\[$1\]" "$d/getprop.txt" | sed 's/.*: \[\(.*\)\]/\1/'; }
  {
    echo "# SMT156 diagnostics — $(date '+%F %T')"
    echo
    echo "| Parameter | Value |"
    echo "| --- | --- |"
    echo "| Model | $(prop ro.product.model) |"
    echo "| Firmware | $(prop ro.build.display.id) |"
    echo "| Android / SDK | $(prop ro.build.version.release) / $(prop ro.build.version.sdk) |"
    echo "| Security patch | $(prop ro.build.version.security_patch) |"
    echo "| Build type | $(prop ro.build.type) (debuggable=$(prop ro.debuggable)) |"
    echo "| Serial number | $(prop ro.serialno) |"
    echo "| Root | $ROOT |"
    echo "| SELinux | $(ash getenforce) |"
    echo "| Kernel | $(ash uname -r) |"
    echo "| Screen | $(ash wm size | tail -1 | awk '{print $NF}'), $(ash wm density | tail -1 | awk '{print $NF}') dpi |"
  } > "$S"
  echo "• Network"
  ash ip addr > "$d/ip-addr.txt"; ash ip route > "$d/ip-route.txt"; ash cmd wifi status > "$d/wifi-status.txt"
  local ip mac_e mac_w ssid
  ip=$(panel_ip); mac_e=$(ash cat /sys/class/net/eth0/address); mac_w=$(ash cat /sys/class/net/wlan0/address)
  ssid=$(grep -m1 -oE 'SSID: "[^"]+"' "$d/wifi-status.txt" | cut -d'"' -f2)
  {
    echo "| IP | ${ip:-none} |"
    echo "| Ethernet MAC | ${mac_e:-none} |"
    echo "| Wi-Fi MAC | ${mac_w:-none} (differs if random MAC is set in the network settings) |"
    echo "| Wi-Fi network | ${ssid:-not connected} |"
  } >> "$S"
  echo "• Storage and partitions"
  byname > "$d/by-name.txt"; ash df -h > "$d/df.txt"
  local first disk; first=$(awk '/->/ {print $NF; exit}' "$d/by-name.txt"); disk=$(basename "${first%p[0-9]*}")
  echo "| eMMC | /dev/block/$disk, $(( $(num "$(ash cat /sys/block/$disk/size)") / 2048 / 1024 )) GiB |" >> "$S"
  echo "| Partitions | $(awk '/->/ {printf "%s ", $(NF-2)}' "$d/by-name.txt") |" >> "$S"
  echo "• Apps"
  ash pm list packages > "$d/packages.txt"; ash pm list packages -3 > "$d/packages-3rd.txt"
  ash cmd package resolve-activity -c android.intent.category.HOME -a android.intent.action.MAIN > "$d/home-launcher.txt"
  local pa wpc ava tmx wv launcher
  pa=$(grep -iE "$PA_PATTERN" "$d/packages.txt" | cut -d: -f2 | tr '\n' ' ')
  wpc=$(grep -i wallpanelcontrol "$d/packages.txt" | cut -d: -f2); ava=$(grep -iE '\.ava|knoop7' "$d/packages.txt" | cut -d: -f2 | tr '\n' ' ')
  tmx=$(grep -c 'com.termux' "$d/packages.txt")
  launcher=$(grep -m1 -oE 'packageName=[^ ]+' "$d/home-launcher.txt" | cut -d= -f2)
  wv=$(ash dumpsys webviewupdate | grep -m1 -i 'Current WebView package' | sed -E 's/.*\): *//')
  {
    echo "| Panel Assistant | ${pa:-not installed} |"
    echo "| WallPanelControl / Ava / Termux | ${wpc:-no} / ${ava:-no} / $([[ $tmx -gt 0 ]] && echo yes || echo no) |"
    echo "| Home screen | ${launcher:-?} |"
    echo "| WebView | ${wv:-?} |"
    echo "| Third-party apps | $(sed 's/package://' "$d/packages-3rd.txt" | tr '\n' ' ') |"
  } >> "$S"
  echo "• Hardware"
  ash 'ls -l /dev/gpio_control /dev/ledjni /dev/ttyS* /dev/input/ /dev/snd/ 2>&1' > "$d/dev-nodes.txt"
  ash cat /proc/bus/input/devices > "$d/input-devices.txt"
  local gpio_perm led_perm ths hum irdev tdev hdev traw hraw tval hval
  gpio_perm=$(grep -m1 'gpio_control' "$d/dev-nodes.txt" | awk '{print $1}')
  led_perm=$(grep -m1 'ledjni' "$d/dev-nodes.txt" | awk '{print $1}')
  inputdev() { awk -v n="$1" '/^N: Name=/ {name=tolower($0)} /^H: Handlers=/ { if (index(name, n) && match($0, /event[0-9]+/)) {print "/dev/input/" substr($0, RSTART, RLENGTH); exit} }' "$d/input-devices.txt"; }
  tdev=$(inputdev sun-ths); hdev=$(inputdev sun-hum); irdev=$(inputdev pwm)
  if [[ -n "$tdev" ]]; then traw=$(ash getevent -p "$tdev"); tval=$(abs_value "$traw" 0006); fi
  if [[ -n "$hdev" ]]; then hraw=$(ash getevent -p "$hdev"); hval=$(abs_value "$hraw" 001d); fi
  printf '%s\n---\n%s\n' "${traw:-}" "${hraw:-}" > "$d/climate-getevent.txt"
  scale() { [[ -z "$1" ]] && { echo "—"; return; }; (( $1 > 200 )) && awk -v v="$1" 'BEGIN{printf "%.1f (raw %d, hundredths)", v/100, v}' || echo "$1 (whole units)"; }
  {
    echo "| /dev/gpio_control (relays, IO) | ${gpio_perm:-none} |"
    echo "| /dev/ledjni (RGB light) | ${led_perm:-none} |"
    echo "| Temperature sun-ths | ${tdev:-none} → $(scale "${tval:-}") °C |"
    echo "| Humidity sun-hum | ${hdev:-none} → $(scale "${hval:-}") % |"
    echo "| IR receiver fdd70030.pwm | ${irdev:-none} |"
    echo "| Serial ports | $(grep -oE '/dev/ttyS[0-9]+' "$d/dev-nodes.txt" | tr '\n' ' ') (RS485: ttyS5, ttyS9 per the documentation) |"
    echo "| ttyS5 / ttyS9 permissions | $(grep -E 'ttyS5$' "$d/dev-nodes.txt" | awk '{print $1}') / $(grep -E 'ttyS9$' "$d/dev-nodes.txt" | awk '{print $1}') |"
  } >> "$S"
  echo "• Zigbee / Thread / Matter"
  ash 'ps -A -o PID,NAME,ARGS 2>/dev/null || ps -A' > "$d/ps.txt"
  grep -iE 'efr32|lmiot|z3|zigbee|mqtt|mosquit|ember|ezsp|ncp|otbr|ot-daemon|ot-ctl|openthread|matter|chip-tool' "$d/ps.txt" | grep -v gatekeeper > "$d/radio-procs.txt"
  if [[ "$ROOT" != none && -s "$d/radio-procs.txt" ]]; then
    local pid
    for pid in $(awk '{print $1}' "$d/radio-procs.txt"); do
      { echo "== PID $pid: $(rsh "tr '\\0' ' ' < /proc/$pid/cmdline")"; rsh "ls -l /proc/$pid/fd 2>/dev/null | grep -E 'tty|socket'"; } >> "$d/radio-procs-detail.txt"
    done
  fi
  # open TCP ports
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; [[ "$ROOT" != none ]] && rsh 'cat /proc/net/tcp /proc/net/tcp6'; } \
    | awk '$4=="0A" {split($2,x,":"); print x[2]}' | sort -u \
    | while read -r h; do printf '%d ' "0x$h"; done > "$d/listen-ports.txt"
  local ports eui=""; ports=$(cat "$d/listen-ports.txt")
  if [[ " $ports " == *" 1883 "* ]] && have mosquitto_sub && [[ -n "$ip" ]]; then
    echo "  Listening to the panel MQTT for 15 s (gw/#)…"
    timeout 15 mosquitto_sub -h "$ip" -p 1883 -t 'gw/#' -v > "$d/zigbee-mqtt.txt" 2>&1
    eui=$(grep -m1 -oE '^gw/[0-9A-Fa-f]{16}' "$d/zigbee-mqtt.txt" | cut -d/ -f2)
  fi
  local otbr; otbr=$(curl -s -m 3 "http://$ip:8081/node/state" 2>/dev/null)
  {
    echo "| Radio processes | $(awk '{print $2}' "$d/radio-procs.txt" | sort -u | tr '\n' ' ') |"
    echo "| Zigbee module (EFR32) | $(grep -m1 -E 'lmiot|efr32|Z3Gateway' "$d/radio-procs.txt" | awk '{$1=$2=""; sub(/^ +/,""); print}') |"
    echo "| Open TCP ports | $ports |"
    echo "| MQTT 1883 on the panel | $([[ " $ports " == *" 1883 "* ]] && echo open || echo closed) |"
    echo "| Zigbee gateway EUI64 (gw/…) | ${eui:-not found (needs mosquitto_sub and an active gateway)} |"
    echo "| OpenThread REST :8081 | ${otbr:-no response} |"
  } >> "$S"
  # conclusions
  {
    echo
    echo "## Conclusions"
    [[ -n "$gpio_perm" ]] && echo "- Relays/IO: /dev/gpio_control present ($gpio_perm). Map: IO-1=GPIO0, IO-2=GPIO1, relays=GPIO2 and GPIO3."
    [[ "$ROOT" != none ]] && echo "- Root available ($ROOT): full network backup and RS485/Zigbee bridges are possible." \
                          || echo "- No root: full backup only in Loader mode over USB."
    [[ -n "$tval" ]] && echo "- Climate sensor responds. Scale: $( (( ${tval:-0} > 200 )) && echo 'hundredths (÷100)' || echo 'whole units')."
    [[ -n "$irdev" ]] && echo "- IR receiver present ($irdev): remote buttons arrive as Android keys (DPAD 19–22, OK 66)."
    grep -qE 'lmiot|efr32|Z3Gateway' "$d/radio-procs.txt" && echo "- Zigbee: EFR32 module on $(grep -m1 -oE '/dev/tty[A-Za-z0-9]+' "$d/radio-procs.txt") ($(grep -m1 -oE -- '-b +[0-9]+' "$d/radio-procs.txt" | awk '{print $2}') baud), service «zigbee». Details: menu 4 → 4."
    [[ -n "$eui" ]] && echo "- The built-in Silicon Labs Zigbee gateway answers over MQTT: topics gw/$eui/…"
    [[ -z "$pa" ]] && echo "- Panel Assistant is not installed: menu 3 → 4."
  } >> "$S"
  tar -C "$WORKDIR" -czf "$d.tar.gz" "$(basename "$d")"
  ln -sfn "$d" "$WORKDIR/diag-latest"
  echo; cat "$S"; echo
  ok "Report: $S"; ok "Support archive: $d.tar.gz (no firmware files)"
}

zigbee_info() { # zigbee_info [dir] — details about the built-in Zigbee gateway (EFR32, zigbee service)
  connect_panel || return
  detect_root
  local d="${1:-$WORKDIR/zigbee-$(stamp)}"; mkdir -p "$d"
  local Z="$d/zigbee.md" cmd pid tty baud exe svc rcs f conn
  say "Zigbee gateway → $d"
  cmd=$(ash 'ps -A -o PID,ARGS' | grep -E 'lmiot|efr32|Z3Gateway' | grep -v grep | head -1)
  pid=$(awk '{print $1}' <<<"$cmd"); cmd=$(sed -E 's/^ *[0-9]+ +//' <<<"$cmd")
  tty=$(grep -oE '/dev/tty[A-Za-z0-9]+' <<<"$cmd" | head -1)
  baud=$(grep -oE -- '-b +[0-9]+' <<<"$cmd" | awk '{print $2}')
  svc=$(ash getprop init.svc.zigbee)
  ash cat /system/bin/zigbee.sh > "$d/zigbee.sh.txt" 2>/dev/null
  rcs=$(ash 'grep -rlE "zigbee|lmiot" /system/etc/init /vendor/etc/init /odm/etc/init /system_ext/etc/init 2>/dev/null')
  : > "$d/init-rc.txt"; for f in $rcs; do { echo "### $f"; ash cat "$f"; } >> "$d/init-rc.txt"; done
  exe=$(awk '{print $1}' <<<"$cmd"); [[ "$exe" == /* ]] || exe=$(ash "command -v $exe")
  if [[ -n "$exe" ]] && a pull "$exe" "$d/gateway.bin" >/dev/null 2>&1; then
    strings -n 4 "$d/gateway.bin" | grep -iE 'mqtt|tcp://|ssl://|1883|localhost|127\.0\.0\.1|gw/|emberznet|ezsp|version|lmiot|http|/dev/tty|\.json|/data/' \
      | sort -u > "$d/gateway-strings.txt"
  fi
  [[ "$ROOT" != none && -n "$pid" ]] && rsh "ls -l /proc/$pid/fd 2>/dev/null" > "$d/gateway-fds.txt"
  [[ "$ROOT" != none ]] && rsh "find /system /vendor /odm /data -maxdepth 4 \( -iname '*lmiot*' -o -iname '*zigbee*' -o -iname '*efr32*' \) 2>/dev/null | head -80" > "$d/files.txt"
  # gateway TCP connections to MQTT port 1883 (0x075B), any state
  conn=$({ ash 'cat /proc/net/tcp /proc/net/tcp6'; [[ "$ROOT" != none ]] && rsh 'cat /proc/net/tcp /proc/net/tcp6'; } \
         | awk '$3 ~ /:075B$/ || $2 ~ /:075B$/ {print $2, $3, $4}' | sort -u)
  {
    echo "# SMT156 Zigbee gateway — $(date '+%F %T')"
    echo
    echo "| Parameter | Value |"
    echo "| --- | --- |"
    echo "| init service «zigbee» | ${svc:-none} |"
    echo "| Process | ${cmd:-not found} (PID ${pid:-—}) |"
    echo "| Module UART | ${tty:-?}, ${baud:-?} baud |"
    echo "| UART permissions | $(ash ls -l "${tty:-/dev/null}" | awk '{print $1, $3":"$4}') |"
    echo "| Connections to :1883 | ${conn:-none (no broker on the panel or the gateway is not connecting)} |"
    echo
    echo "## zigbee.sh"; echo '```sh'; cat "$d/zigbee.sh.txt"; echo '```'
    echo "## init .rc"; echo '```'; cat "$d/init-rc.txt"; echo '```'
    echo "## Strings from the gateway binary (MQTT, versions, paths)"; echo '```'; head -120 "$d/gateway-strings.txt" 2>/dev/null; echo '```'
    [[ -s "$d/gateway-fds.txt" ]] && { echo "## Gateway open files"; echo '```'; cat "$d/gateway-fds.txt"; echo '```'; }
    [[ -s "$d/files.txt" ]] && { echo "## Files"; echo '```'; cat "$d/files.txt"; echo '```'; }
  } > "$Z"
  ok "UART: ${tty:-?} @ ${baud:-?}, zigbee service: ${svc:-?}"
  if yes_no "Listen on 127.0.0.1:1883 on the panel for 25 s to catch the gateway's MQTT connection (changes nothing)?"; then
    ash 'rm -f /data/local/tmp/mqtt-connect.bin; timeout 25 toybox nc -s 127.0.0.1 -p 1883 -l > /data/local/tmp/mqtt-connect.bin 2>/dev/null; ls -l /data/local/tmp/mqtt-connect.bin'
    a pull /data/local/tmp/mqtt-connect.bin "$d/mqtt-connect.bin" >/dev/null 2>&1
    if [[ -s "$d/mqtt-connect.bin" ]]; then
      { echo "## MQTT CONNECT packet from the gateway"; echo '```'; od -A x -t x1z -v "$d/mqtt-connect.bin" | head -20; echo '```'; } >> "$Z"
      ok "The gateway connects to an MQTT broker at 127.0.0.1:1883 (packet saved)"
    else warn "No connections to 127.0.0.1:1883 within 25 s"; fi
  fi
  echo; cat "$Z" | head -40; echo "…"
  ok "Report: $Z"
}

install_vendor_test_app() {
  connect_panel || return
  local apk; apk=$(ask "Path to smt-demo.apk (from the vendor archive: smt-demo/app/release/smt-demo.apk)")
  apk="${apk/#\~/$HOME}"; [[ -f "$apk" ]] || { err "File not found"; return 1; }
  a install -r "$apk" && ok "Installed the «smt-test» app. On the panel: External interface — relays, IO, IR, RS-485; LED; Temperature and humidity."
  echo "To remove it after testing: adb uninstall com.elc.smt_test"
}

menu_diag() {
  echo "${B}4. SMT156 diagnostics${N}"
  echo "  1) Full diagnostics (summary.md report + archive)"
  echo "  2) Install the vendor test app smt-demo.apk (test relays/IO/IR/RS485/LED)"
  echo "  3) Show input events live (IR remote, sensors) — Ctrl+C to exit"
  echo "  4) Zigbee: details about the built-in gateway (UART, service, MQTT)"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) diagnostics ;;
    2) install_vendor_test_app ;;
    3) connect_panel && adb -s "$SERIAL" shell getevent -lt ;;
    4) zigbee_info ;;
    *) return ;;
  esac
}

# =============================================================================
#  6. ZIGBEE → HOME ASSISTANT
#  Built-in EFR32 module (/dev/ttyS6, 115200, ASH with XON/XOFF). The init service «zigbee»
#  starts /system/bin/zigbee.sh → /data/vensi/lmiot-efr32 (a copy of /system/xbin/lmiot-efr32).
#  ZHA mode: the copy in /data/vensi is replaced by a TTY↔TCP 6638 bridge script (toybox nc),
#  /system is not changed. Rollback — put the original back and restart the service.
# =============================================================================
ZB_DIR=/data/vensi
ZB_BIN=$ZB_DIR/lmiot-efr32
ZB_TTY=/dev/ttyS6
ZB_PORT=6638
ZB_MARK="SMT156-ZIGBEE-BRIDGE"

zb_need_root() {
  connect_panel || return 1
  detect_root
  [[ "$ROOT" != none ]] || { err "Root (su) is required. This firmware has it — check the connection."; return 1; }
}

zb_mode() { # bridge | vendor | none
  local head; head=$(rsh "head -c 300 $ZB_BIN 2>/dev/null" | tr -d '\0')
  if grep -q "$ZB_MARK" <<<"$head"; then echo bridge
  elif [[ -n "$head" ]]; then echo vendor
  else echo none; fi
}

zb_listening() { # port 6638 (0x19EE) in LISTEN?
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; rsh 'cat /proc/net/tcp /proc/net/tcp6'; } 2>/dev/null \
    | awk '$4=="0A" && $2 ~ /:19EE$/ {f=1} END {exit !f}'
}

zb_status() {
  zb_need_root || return
  say "Zigbee status"
  local ip; ip=$(panel_ip)
  echo "zigbee service:    $(ash getprop init.svc.zigbee)"
  echo "Mode:              $(case $(zb_mode) in bridge) echo 'bridge for ZHA (vendor gateway disabled)';; vendor) echo 'vendor gateway (lmiot-efr32)';; *) echo 'no gateway file';; esac)"
  echo "Processes:         $(ash 'ps -A -o PID,ARGS' | grep -E 'lmiot|nc -L|zigbee' | grep -v grep | sed 's/^ *//' | tr '\n' ';')"
  if zb_listening; then ok "Port $ZB_PORT is listening on the panel"
    if timeout 3 bash -c "</dev/tcp/$ip/$ZB_PORT" 2>/dev/null; then ok "Port $ip:$ZB_PORT is reachable from this PC"
    else warn "Port $ip:$ZB_PORT cannot be opened from the PC (network/firewall?)"; fi
  else echo "Port $ZB_PORT: not listening"; fi
  [[ -n "$(rsh "ls $ZB_BIN.orig 2>/dev/null")" ]] && echo "Gateway backup copy: $ZB_BIN.orig"
  echo "Bridge speed:      $(rsh "cat $ZB_DIR/bridge.conf 2>/dev/null" | sed -n 's/^BAUD=//p' | grep . || echo 115200)"
  echo "Clients on port:   $(zb_clients)"
}

zb_enable_bridge() {
  zb_need_root || return
  say "Zigbee bridge for ZHA: EFR32 $ZB_TTY ↔ TCP $ZB_PORT"
  if ! ash 'toybox nc --help 2>&1' | grep -q -- '-L'; then
    err "toybox on the panel has no nc with -L — the bridge cannot be started this way."; return 1; fi
  cat <<EOF
What will happen:
  • the vendor gateway lmiot-efr32 will be stopped and will not start again;
    its copy is kept as $ZB_BIN.orig, the original in /system/xbin is not touched;
  • on every boot the zigbee service will start the bridge $ZB_TTY ↔ TCP port $ZB_PORT;
  • devices paired with the vendor app will most likely need to be paired again in ZHA;
  • port $ZB_PORT is open on the LAN without a password — keep the panel on a trusted network/VLAN.
Rollback: menu 6 → 3.
EOF
  yes_no "Continue?" || return
  local bridge conn b1 b2
  bridge=$(cat <<EOF
#!/system/bin/sh
# $ZB_MARK — installed by smt156.sh $(date +%F)
# Zigbee bridge EFR32 ($ZB_TTY, 115200, ASH/XON-XOFF) ↔ TCP $ZB_PORT for ZHA (socket://IP:$ZB_PORT).
# Started by the init service «zigbee» instead of lmiot-efr32. Rollback: restore $ZB_BIN.orig.
rm -f $ZB_DIR/bridge-conn.pid
while :; do
  BAUD=115200; [ -f $ZB_DIR/bridge.conf ] && . $ZB_DIR/bridge.conf   # speed is changed by smt156.sh (menu 6 → 8)
  stty -F $ZB_TTY \$BAUD raw -echo -ixon -ixoff -crtscts 2>/dev/null
  echo "\$(date) bridge start baud=\$BAUD" >> $ZB_DIR/bridge.log
  toybox nc -L -p $ZB_PORT $ZB_DIR/zigbee-bridge-conn.sh >> $ZB_DIR/bridge.log 2>&1
  sleep 3
done
EOF
)
  conn=$(cat <<EOF
#!/system/bin/sh
# $ZB_MARK: handler for one TCP connection (stdin/stdout = socket)
PF=$ZB_DIR/bridge-conn.pid
if [ -f \$PF ]; then                          # close a stale previous connection,
  P=\$(cat \$PF)                                # only if it is our cat $ZB_TTY
  grep -q $(basename $ZB_TTY) /proc/\$P/cmdline 2>/dev/null && kill \$P 2>/dev/null
fi
cat $ZB_TTY &
R=\$!
echo \$R > \$PF
cat > $ZB_TTY
kill \$R 2>/dev/null
EOF
)
  b1=$(printf '%s\n' "$bridge" | base64 -w0); b2=$(printf '%s\n' "$conn" | base64 -w0)
  rsh "
    mkdir -p $ZB_DIR
    [ -f $ZB_BIN.orig ] || { head -c 300 $ZB_BIN 2>/dev/null | grep -q $ZB_MARK || cp -p $ZB_BIN $ZB_BIN.orig 2>/dev/null; }
    setprop ctl.stop zigbee; sleep 1; pkill -f lmiot-efr32; sleep 1
    echo $b1 | base64 -d > $ZB_BIN.new && chmod 0755 $ZB_BIN.new && mv -f $ZB_BIN.new $ZB_BIN
    echo $b2 | base64 -d > $ZB_DIR/zigbee-bridge-conn.sh && chmod 0755 $ZB_DIR/zigbee-bridge-conn.sh
    setprop ctl.start zigbee
  " >/dev/null
  sleep 4
  if zb_listening; then ok "Bridge is running: port $ZB_PORT"
  else err "Port $ZB_PORT is not listening. Log: adb shell su 0 cat $ZB_DIR/bridge.log"; return 1; fi
  local ip; ip=$(panel_ip)
  cat <<EOF

${B}Connecting in Home Assistant (ZHA):${N}
  Settings → Devices & services → Add integration → Zigbee Home Automation
  → «Enter manually»
     Radio type:           EZSP (Silicon Labs)
     Serial port path:     socket://$ip:$ZB_PORT
     Port speed:           115200
     Flow control:         software
  If ZHA finds a network on the module, you can keep it or form a new one.
  Devices from the vendor app will most likely need to be paired again.
  Tip: reserve IP $ip for the panel in your router and use Ethernet.
EOF
}

zb_restore_vendor() {
  zb_need_root || return
  local mode; mode=$(zb_mode)
  [[ "$mode" == vendor ]] && { ok "The vendor gateway is already in place"; return 0; }
  confirm_word "Restore the stock Zigbee gateway lmiot-efr32 (ZHA will lose the module)?" || return
  rsh "
    setprop ctl.stop zigbee; sleep 1; pkill -f 'nc -L -p $ZB_PORT'; pkill -f zigbee-bridge-conn; pkill -f 'cat $ZB_TTY'
    if [ -f $ZB_BIN.orig ]; then mv -f $ZB_BIN.orig $ZB_BIN; else rm -f $ZB_BIN; fi
    rm -f $ZB_DIR/zigbee-bridge-conn.sh $ZB_DIR/bridge-conn.pid $ZB_DIR/bridge.conf
    setprop ctl.start zigbee
  " >/dev/null
  sleep 5
  if ash 'ps -A -o ARGS' | grep -q '[l]miot-efr32'; then ok "The vendor gateway is running again"
  else warn "lmiot-efr32 is not visible yet — wait 10 s or reboot the panel."; fi
  echo "Remove the ZHA integration in Home Assistant if you no longer need it."
}

zb_mqtt_help() { # MQTT mode: keep the vendor gateway
  local eui="" f
  f=$(ls -1t "$WORKDIR"/zigbee-*/mqtt-connect.bin "$WORKDIR"/diag-latest/zigbee/mqtt-connect.bin 2>/dev/null | head -1)
  [[ -n "$f" ]] && eui=$(strings -n 6 "$f" | grep -m1 -oE 'gw[0-9A-F]{16}' | cut -c3-)
  eui=${eui:-"<EUI64>"}
  cat <<EOF
${B}MQTT mode (the vendor gateway stays):${N}
The lmiot-efr32 gateway is an MQTT client: tcp://localhost:1883, login lmiot / password lmiot-os3124,
client-id gw$eui, topics gw/$eui/… (commands, devices, devicejoined, deviceleft,
devicestatechange, zclresponse, heartbeat). There is no broker on the panel — you need to run one:

  1) On the panel: Termux (F-Droid) → pkg install mosquitto
  2) ~/mosquitto.conf:
       listener 1883 127.0.0.1
       allow_anonymous true
       connection ha
       address <IP Home Assistant>:1883
       remote_username <HA MQTT user>
       remote_password <password>
       topic gw/# both 0
  3) mosquitto -c ~/mosquitto.conf  (autostart — Termux:Boot)
  4) In HA: Developer tools → MQTT → subscribe to gw/#; commands — mqtt.publish to
     gw/$eui/commands, for example {"commands":[{"command":"plugin network-creator-security open-network"}]}

This is low-level control without ready-made entities. For normal Zigbee use in HA
the ZHA mode is recommended (item 2).
EOF
}

# ---------------------------------------------------------- EFR32 module firmware
ZB_FW_DIR="$WORKDIR/zigbee-fw"

zb_set_baud() { # zb_set_baud <speed> — bridge UART speed (restarts the bridge)
  local baud="$1"
  rsh "echo BAUD=$baud > $ZB_DIR/bridge.conf; pkill -f 'nc -L -p $ZB_PORT'; [ -f $ZB_DIR/bridge-conn.pid ] && kill \$(cat $ZB_DIR/bridge-conn.pid) 2>/dev/null; true" >/dev/null
  local i; for i in 1 2 3 4 5 6 7 8; do sleep 1; zb_listening && { ok "Bridge: $ZB_TTY at $baud baud"; return 0; }; done
  err "The bridge did not come up after the speed change"; return 1
}

zb_clients() { # number of established TCP connections to port 6638 (e.g. ZHA)
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; rsh 'cat /proc/net/tcp /proc/net/tcp6'; } 2>/dev/null \
    | awk '$4=="01" && $2 ~ /:19EE$/ {print $3}' | sort -u | wc -l
}

usf_ensure() { # universal-silabs-flasher in an isolated pipx environment
  [[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || PATH="$HOME/.local/bin:$PATH"   # pipx puts commands here
  have universal-silabs-flasher && return 0
  warn "universal-silabs-flasher is not installed."
  echo "  It will be installed with pipx — into a separate Python virtual environment"
  echo "  (~/.local/share/pipx/venvs/universal-silabs-flasher), without sudo and without touching the system Python."
  if ! have pipx; then
    yes_no "pipx not found. Install it (sudo pacman -S python-pipx)?" || return 1
    sudo pacman -S --needed python-pipx || return 1
  fi
  yes_no "Install universal-silabs-flasher with pipx?" || return 1
  pipx install universal-silabs-flasher || { err "Installation failed"; return 1; }
  hash -r
  have universal-silabs-flasher && ok "Installed: $(command -v universal-silabs-flasher)" \
    || { err "Command not found after installation — run «pipx ensurepath» and restart the terminal."; return 1; }
}

usf_has() { # usf_has <subcommand|-> <option> — does the installed version support the option
  local sub="$1"; [[ "$sub" == - ]] && sub=""
  universal-silabs-flasher $sub --help 2>&1 | grep -q -- "$2"
}
usf_global() { # global options for the installed version
  usf_has - --bootloader-baudrate && printf '%s\n' --bootloader-baudrate 115200
  return 0
}

zb_flash_ready() { # common checks before probe/flash
  zb_need_root || return 1
  [[ "$(zb_mode)" == bridge ]] || { err "Enable the bridge first (menu 6 → 2): flashing goes through it."; return 1; }
  usf_ensure || return 1
  if (( $(zb_clients) > 0 )); then
    warn "A client is already connected to port $ZB_PORT (most likely ZHA)."
    echo "  Disable ZHA: Settings → Devices & services → Zigbee Home Automation → ⋮ → Disable."
    echo "  Otherwise ZHA will reconnect in the middle of flashing and break it."
    yes_no "ZHA is disabled, continue?" || return 1
  fi
  mkdir -p "$ZB_FW_DIR"
}

zb_probe() {
  zb_flash_ready || return
  local ip out; ip=$(panel_ip); out="$ZB_FW_DIR/probe-$(stamp).txt"
  zb_set_baud 115200 || return
  say "Detecting the module and firmware (universal-silabs-flasher probe)"
  mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" probe 2>&1 | tee "$out"
  say "Looking for stock module firmware images on the panel (.gbl/.ebl)"
  local files f
  files=$(rsh "find /system /vendor /odm /product /system_ext /data -maxdepth 6 -type f \( -iname '*.gbl' -o -iname '*.ebl' -o -iname '*efr32*.s37' -o -iname '*ncp*.hex' \) 2>/dev/null | head -40")
  if [[ -n "$files" ]]; then
    mkdir -p "$ZB_FW_DIR/vendor"
    for f in $files; do
      rexec_out "cat '$f'" > "$ZB_FW_DIR/vendor/$(basename "$f")" && ok "Saved stock image: $f"
    done
  else
    warn "No stock module firmware image found on the panel."
    echo "    Firmware cannot be read from the chip through the bootloader — without the stock .gbl"
    echo "    the original firmware can only come from the vendor (ELC/lmiot) or an SWD programmer."
  fi
  echo
  echo "Detected:"; grep -iE 'detected|application|version|bootloader|ezsp|spinel|cpc' "$out" | sed 's/^/    /' | tail -8
  echo
  echo "The exact chip and module are best identified by the marking: remove the back cover and"
  echo "photograph the radio module (EFR32MG21/MG24/MG13…, module maker)."
  ok "Report: $out"
}

zb_fw_meta() { # zb_fw_meta <file> → «type speed»
  local f="$1" meta type baud
  meta=$(universal-silabs-flasher dump-gbl-metadata --firmware "$f" 2>/dev/null)
  type=$(grep -oE 'ncp-uart-(hw|sw)|rcp-uart-802154|ot-rcp|zigbee-router|router|ncp-spi|rcp-spi' <<<"$meta $(basename "$f")" | head -1)
  baud=$(grep -oE "baudrate['\"]?[=:] *[0-9]+" <<<"$meta" | grep -oE '[0-9]+$' | head -1)
  [[ -z "$baud" ]] && baud=$(grep -oE '(57600|115200|230400|460800|921600)' <<<"$(basename "$f")" | head -1)
  echo "${type:-unknown} ${baud:-115200}"
  printf '%s\n' "$meta" > "$f.meta.txt"
}

zb_flash_file() { # zb_flash_file [.gbl file]
  zb_flash_ready || return
  local f="${1:-}"; [[ -z "$f" ]] && f=$(ask "Path to the .gbl firmware file")
  f="${f/#\~/$HOME}"; [[ -f "$f" ]] || { err "File not found: $f"; return 1; }
  [[ "$f" == *.gbl ]] || { err "A .gbl file is required (Gecko bootloader image)"; return 1; }
  local meta type baud flow extra=()
  meta=$(zb_fw_meta "$f"); type=${meta% *}; baud=${meta#* }
  say "Firmware: $(basename "$f")"
  echo "Type: $type, application UART speed: $baud"
  sed 's/^/    /' "$f.meta.txt" | head -12

  # --- checks and warnings
  local risky=0
  case "$type" in
    ncp-uart-sw) flow=software; ok "Zigbee NCP with software flow control — same as the stock firmware" ;;
    ncp-uart-hw) flow=hardware; risky=1
      warn "Zigbee NCP with HARDWARE flow control (RTS/CTS). The stock module firmware uses XON/XOFF:"
      warn "RTS/CTS lines between the module and the CPU are probably not wired. Then the module goes silent"
      warn "and can only be recovered with an SWD programmer." ;;
    ot-rcp|rcp-uart-802154) flow=hardware; risky=1
      warn "Thread/Multi-PAN RCP firmware: ZHA will not work with it."
      warn "HA needs OpenThread Border Router with network_device = IP:$ZB_PORT — RCP over TCP"
      warn "is an officially unsupported, unstable setup (network latency breaks the Spinel protocol)."
      warn "RCP builds usually require RTS/CTS — the same risks as above." ;;
    *) risky=1; warn "Firmware type not detected — make sure the image is for this exact module." ;;
  esac
  local cross=0; [[ "$type" == ot-rcp || "$type" == rcp-uart-802154 ]] && cross=1
  if grep -qiE 'zbdongle|sonoff|skyconnect|yellow|slzb|zb-gw|ihost|mgm24|smlight|tubes' <<<"$(basename "$f")"; then
    risky=1; cross=1
    warn "The file is built for a DIFFERENT device ($(grep -oiE 'zbdongle[a-z]*|sonoff[a-z0-9]*|skyconnect|yellow|slzb-[0-9a-z]+|zb-gw[0-9]+|ihost|mgm24[a-z0-9]*|smlight|tubes' <<<"$(basename "$f")" | head -1))."
    warn "A matching chip (EFR32MG21/MG24…) is not enough: UART wiring (TX/RX, RTS/CTS), crystal and"
    warn "amplifier matter. On a mismatch the module stops responding — recovery only via SWD."
  fi
  if (( cross )); then
    if usf_has flash --allow-cross-flashing; then extra+=(--allow-cross-flashing)
    else warn "Your universal-silabs-flasher version does not know --allow-cross-flashing — a firmware type change may be rejected."; fi
  fi
  if ! ls "$ZB_FW_DIR"/vendor/*.gbl >/dev/null 2>&1; then
    warn "No stock module image (menu 6 → 5 looks for it): there will be nothing to restore the original firmware from."
    [[ -n "$(zb_latest_profile)" ]] || warn "Module profile not taken — run menu 6 → 5 first."
  fi
  echo "If writing is interrupted (network drop), the Gecko bootloader stays — flashing can be repeated."
  echo "The danger is not an interrupted write but a WRONG firmware written completely."
  (( risky )) && { yes_no "I understand the risk and know the firmware fits the panel's module. Continue?" || return; }
  if usf_has flash --allow-downgrades; then
    yes_no "Allow downgrades (if the firmware is older than the current one)?" && extra+=(--allow-downgrades)
  fi
  confirm_word "Write $(basename "$f") to the panel's Zigbee module?" || return

  local ip log; ip=$(panel_ip); log="$ZB_FW_DIR/flash-$(stamp).log"
  zb_set_baud 115200 || return
  say "Flashing via socket://$ip:$ZB_PORT (do not power off the panel or the network)"
  local g; mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" \
    flash --firmware "$f" "${extra[@]}" 2>&1 | tee "$log"
  local rc=${PIPESTATUS[0]}
  zb_set_baud "$baud"
  if (( rc == 0 )); then ok "Firmware written. Bridge switched to $baud baud."
  else
    err "universal-silabs-flasher failed (log: $log)."
    echo "  If the module stayed in the bootloader — repeat the flashing (menu 6 → 6)."
    return 1
  fi
  case "$type" in
    ncp-uart-*) cat <<EOF

ZHA: Zigbee Home Automation → reconfigure / «Reconfigure radio»:
  EZSP, socket://$ip:$ZB_PORT, speed $baud, flow control: $flow
Then re-enable the ZHA integration.
EOF
    ;;
    ot-rcp|rcp-uart-802154) cat <<EOF

Thread: in HAOS, the OpenThread Border Router app → Configuration:
  network_device: $ip:$ZB_PORT, device: /dev/ttyS3 (placeholder), baudrate: $baud, flow_control per firmware.
Experimental mode; if it is unstable, use a separate Thread module on the HAOS host.
EOF
    ;;
  esac
}

zb_fw_catalog() { # download firmware from darkxst/silabs-firmware-builder releases
  need curl "sudo pacman -S curl" || return
  need python3 "sudo pacman -S python" || return
  local repo="darkxst/silabs-firmware-builder" kw list n sel url name
  kw=$(ask "Device (part of the file name: zbdonglee — Sonoff ZBDongle-E MG21, mg24, skyconnect…)" "zbdonglee")
  say "Latest release of $repo"
  list=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" | python3 -c '
import json,sys
d=json.load(sys.stdin); kw=sys.argv[1].lower()
print("#", d.get("tag_name",""))
for a in d.get("assets",[]):
    n=a["name"]
    if n.endswith(".gbl") and kw in n.lower(): print(n, a["browser_download_url"])' "$kw") \
    || { err "Could not get the release list (no network or GitHub API limit)"; return 1; }
  echo "Release: $(head -1 <<<"$list" | cut -c3-)"
  mapfile -t rows < <(tail -n +2 <<<"$list")
  ((${#rows[@]})) || { err "No files with «$kw». List: https://github.com/$repo/releases"; return 1; }
  n=1; for r in "${rows[@]}"; do printf '  %2d) %s\n' "$n" "${r%% *}"; ((n++)); done
  echo "  ncp-uart-hw/sw — Zigbee (ZHA); ot-rcp — Thread; rcp-uart-802154 — Multi-PAN (not recommended)"
  sel=$(ask "File number")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#rows[@]} )) || { err "Invalid choice"; return 1; }
  name=${rows[sel-1]%% *}; url=${rows[sel-1]#* }
  mkdir -p "$ZB_FW_DIR"
  curl -fL "$url" -o "$ZB_FW_DIR/$name" || { err "Download failed"; return 1; }
  sha256sum "$ZB_FW_DIR/$name" | tee "$ZB_FW_DIR/$name.sha256"
  ok "Downloaded: $ZB_FW_DIR/$name"
  warn "This build is for the device «$kw», not for the panel's module — it is only saved, not written."
  zb_fw_compare "$ZB_FW_DIR/$name"
  echo "A verified image can be written in menu 6 → 6 (own .gbl file)."
}

# ------------------------------------------- EFR32 module firmware/parameter backup
pyloop_cli() { # pyloop_cli <pipx command> <args> — run with a Python 3.14 workaround (get_event_loop() without a loop fails)
  local bin py; bin=$(command -v "$1") || return 127; shift
  py="$(dirname "$(readlink -f "$bin")")/python"                     # python of the pipx environment
  [[ -x "$py" ]] || py=$(head -1 "$bin" | sed -n 's/^#! *\([^ ]*python[^ ]*\).*/\1/p')
  [[ -n "$py" && -x "$py" ]] || { "$bin" "$@"; return; }
  "$py" -c 'import asyncio, runpy, sys
asyncio.set_event_loop(asyncio.new_event_loop())   # Python 3.14+: no implicit event loop
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$bin" "$@"
}
bellows_cli() { pyloop_cli bellows "$@"; }

bellows_failed() { # bellows_failed <log> — explain common bellows errors
  grep -q 'no current event loop' "$1" && {
    warn "bellows does not start on Python $("$(dirname "$(readlink -f "$(command -v bellows)")")/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null) even with the workaround."
    echo "  Install it on Python 3.13: pipx reinstall --python python3.13 bellows  (python313 from AUR)"; return; }
  grep -qiE 'timeout|timed out|connection refused|no route' "$1" && warn "No link to the module: check the bridge (menu 6 → 1) and that ZHA is disabled."
}

zb_latest_profile() { ls -1dt "$ZB_FW_DIR"/module-* 2>/dev/null | head -1; }

zb_find_vendor_fw() { # zb_find_vendor_fw <report folder> — look for a stock .gbl/.ebl on the panel
  local d="$1" files f tmp found=0
  mkdir -p "$ZB_FW_DIR/vendor"
  echo "  a) by file name"
  files=$(rsh "find /system /vendor /odm /product /system_ext /data /sdcard -maxdepth 8 -type f \( -iname '*.gbl' -o -iname '*.ebl' -o -iname '*efr32*.s37' -o -iname '*efr32*.hex' -o -iname '*ncp*.hex' -o -iname '*ncp*.bin' \) 2>/dev/null | head -40")
  echo "  b) by the signature at the start of a file (GBL eb17a603, EBL 0000008c) — up to a minute"
  files+=$'\n'$(rsh 'for f in $(find /system /vendor /odm /product /system_ext /data/vensi /data/local /sdcard -xdev -type f -size +20k -size -3000k 2>/dev/null); do h=$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d " \n"); case "$h" in eb17a603|0000008c) echo "$f";; esac; done | head -20')
  for f in $(sort -u <<<"$files"); do
    rexec_out "cat '$f'" > "$ZB_FW_DIR/vendor/$(basename "$f")" && { ok "Found and saved: $f"; found=1; }
  done
  echo "  c) inside the vendor's app APKs"
  need unzip "sudo pacman -S unzip" || return
  tmp=$(mktemp -d)
  local line pkg apk
  while read -r line; do
    apk=${line#package:}; apk=${apk%=*}; pkg=${line##*=}
    [[ "$pkg" =~ vensi|lmiot|elc|zig|gateway|smart|home|panel ]] || ash pm list packages -3 | grep -qx "package:$pkg" || continue
    rexec_out "cat '$apk'" > "$tmp/a.apk" 2>/dev/null || continue
    unzip -l "$tmp/a.apk" 2>/dev/null | awk '{print $NF}' | grep -iE '\.(gbl|ebl|s37)$|(efr32|ncp|zigbee).*\.(bin|hex)$' | while read -r f; do
      unzip -p "$tmp/a.apk" "$f" > "$ZB_FW_DIR/vendor/${pkg}__$(basename "$f")" && echo "  ${G}found${N} $f in $pkg"
    done && ls "$ZB_FW_DIR/vendor/${pkg}__"* >/dev/null 2>&1 && found=1
  done < <(ash pm list packages -f)
  rm -rf "$tmp"
  if (( found )); then ok "Images saved to $ZB_FW_DIR/vendor/ — they can be written back (menu 6 → 6)."
  else
    warn "No stock module firmware image on the panel (not by name, not by signature, not inside APKs)."
    echo "  Remaining ways to get the firmware «as is»: an SWD programmer (see module-profile.md)"
    echo "  or ask the vendor for the .gbl file (ELC / the developer of the lmiot gateway)."
  fi
}

zb_fw_backup() { # everything that can be read from the module without opening the panel
  zb_flash_ready || return
  local ip d; ip=$(panel_ip); d="$ZB_FW_DIR/module-$(stamp)"; mkdir -p "$d"
  zb_set_baud 115200 || return
  say "1/4 Firmware and stack configuration (universal-silabs-flasher probe)"
  local g; mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" probe 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | tee "$d/probe.txt"

  say "2/4 Zigbee network: info (bellows) and network backup (zigpy-cli)"
  if ! have bellows; then
    echo "  bellows shows network info: role, channel, PAN ID, coordinator EUI64."
    yes_no "Install bellows with pipx (separate environment, no sudo)?" && { have pipx || sudo pacman -S --needed python-pipx; pipx install bellows; hash -r; }
  fi
  if have bellows; then
    local bo=(-d "socket://$ip:$ZB_PORT" -b 115200)
    bellows_cli --help 2>&1 | grep -q -- '--flow-control' && bo+=(--flow-control software)
    if bellows_cli "${bo[@]}" info > "$d/bellows-info.txt" 2>&1; then ok "bellows info → bellows-info.txt"
    else warn "bellows info: see bellows-info.txt"; bellows_failed "$d/bellows-info.txt"; fi
  else warn "bellows is not installed — skipping the network info."; fi

  # network backup: newer bellows removed the backup command — zigpy-cli does it
  if ! have zigpy; then
    echo "  The Zigbee network backup (PAN ID, keys, counters) is made by zigpy-cli — with it the network moves to ZHA"
    echo "  or to new firmware without re-pairing devices."
    yes_no "Install zigpy-cli with pipx (separate environment, no sudo)?" && { have pipx || sudo pacman -S --needed python-pipx; pipx install zigpy-cli; hash -r; }
  fi
  if have zigpy; then
    local zo=(radio --baudrate 115200) nb="$d/zigbee-network-backup.json"
    pyloop_cli zigpy radio --help 2>&1 | grep -q -- '--flow-control' && zo+=(--flow-control software)
    pyloop_cli zigpy "${zo[@]}" ezsp "socket://$ip:$ZB_PORT" backup "$nb" > "$d/zigpy-backup.log" 2>&1
    if python3 -I -c 'import json,sys; j=json.load(open(sys.argv[1])); sys.exit(0 if "network_key" in j else 1)' "$nb" 2>/dev/null; then
      chmod 600 "$nb"; ok "Zigbee network backup → zigbee-network-backup.json (secret: the network key! do not send it to anyone)"
      rm -f "$d/zigpy-backup.log"
    else
      rm -f "$nb"; warn "Network backup failed — see zigpy-backup.log"; bellows_failed "$d/zigpy-backup.log"
    fi
  else warn "zigpy-cli is not installed — network backup skipped."; fi

  say "3/4 Stock module firmware image on the panel: by name, by GBL/EBL signature and inside APKs"
  zb_find_vendor_fw "$d"

  say "4/4 Module profile"
  local ver ctune txp eui
  ver=$(grep -oE "version '[^']+'" "$d/probe.txt" | head -1 | cut -d"'" -f2)
  ctune=$(sed -n 's/^CONFIG_CTUNE_VALUE=//p' "$d/probe.txt")
  txp=$(sed -n 's/^CONFIG_TX_POWER_MODE=//p' "$d/probe.txt")
  eui=$(grep -oiE '([0-9a-f]{2}:){7}[0-9a-f]{2}' "$d/bellows-info.txt" 2>/dev/null | head -1)
  [[ -z "$eui" ]] && eui=$(strings -n 6 "$WORKDIR"/zigbee-*/mqtt-connect.bin 2>/dev/null | grep -m1 -oE 'gw[0-9A-F]{16}' | cut -c3-)
  {
    echo "# SMT156 Zigbee module profile — $(date '+%F %T')"
    echo
    echo "| Parameter | Value | Source |"
    echo "| --- | --- | --- |"
    echo "| Firmware | EZSP NCP, EmberZNet ${ver:-?} | probe |"
    echo "| UART | $ZB_TTY, 115200 baud, software flow control (XON/XOFF) | lmiot-efr32 -n 1 -b 115200 |"
    echo "| CTUNE (crystal tuning) | ${ctune:-?} | probe (CONFIG_CTUNE_VALUE) |"
    echo "| TX power mode | ${txp:-?} | probe |"
    echo "| EUI64 | ${eui:-?} | bellows / gateway MQTT packet |"
    echo "| Gecko bootloader | $(grep -q 'GECKO_BOOTLOADER' "$d/probe.txt" && grep -qi 'Detected ApplicationType.GECKO' "$d/probe.txt" && echo 'responds' || echo 'not probed (the application is running — this is normal)') | probe |"
    echo "| Chip and module | ? — from the module marking | photo |"
    echo "| UART TX/RX, RTS/CTS, PTI, LNA/PA pins | ? — needs an SWD dump or module documentation | — |"
    echo
    echo "## EmberZNet stack configuration"
    echo '```'; grep -E '^CONFIG_' "$d/probe.txt"; echo '```'
    cat <<'EOT'

## What is missing to build a «Sonoff-like» firmware for this module

The firmware cannot be read from the EFR32 over UART (the Gecko bootloader has no read command).
To carry the parameters into a silabs-firmware-builder build, besides the data above you need:
1. Chip: the marking on the module (EFR32MG21A020F768IM32 etc.).
2. UART pins (TX/RX), presence of RTS/CTS, PTI, LNA/PA control — from the module documentation or a flash dump.
3. A full flash dump («as is» backup, with tokens and bootloader) — only via SWD:
   a J-Link / ST-Link / CMSIS-DAP programmer on the module's SWCLK, SWDIO, GND, 3V3 (and RESET) pads, then
     commander readmem --device <chip> --region @mainflash --outfile efr32-full.bin   (Series 2; plus @userdata — tokens)
   or OpenOCD:  openocd -f interface/cmsis-dap.cfg -f target/efm32s2.cfg -c "init; dump_image efr32-full.bin 0x0 0x100000; exit"
   (size — per the chip's flash size; if debug lock is enabled, reading is impossible).
With such a dump the firmware can be restored one-to-one and the pin setup can be worked out.
EOT
  } > "$d/module-profile.md"
  ok "Profile: $d/module-profile.md"
  sed -n '3,12p' "$d/module-profile.md"
}

zb_fw_compare() { # zb_fw_compare <.gbl file> — compare an image with the module profile
  local f="$1" p meta type baud mver fver target
  p=$(zb_latest_profile)
  [[ -n "$p" ]] || { warn "No module profile yet — run menu 6 → 5 first."; return 1; }
  usf_ensure || return 1
  meta=$(zb_fw_meta "$f"); type=${meta% *}; baud=${meta#* }
  fver=$(grep -oE '"(ezsp_version|sdk_version)": *"[^"]*"' "$f.meta.txt" | head -1 | cut -d'"' -f4)
  [[ -z "$fver" ]] && fver=$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' <<<"$(basename "$f")" | head -1)
  mver=$(grep -oE 'EmberZNet [0-9.]+' "$p/module-profile.md" | head -1)
  target=$(grep -oiE 'zbdonglee|zbdonglem|mg24|skyconnect|zbt-?[12]|yellow|slzb-[0-9a-z]+' <<<"$(basename "$f")" | head -1)
  say "Comparison: $(basename "$f") ↔ panel module"
  local ft="unknown"
  case "$type" in ncp-uart-sw) ft="software (XON/XOFF)";; ncp-uart-hw|ot-rcp|rcp-uart-802154) ft="hardware (RTS/CTS)";; esac
  {
    echo "# Comparison of $(basename "$f") with the SMT156 module — $(date '+%F %T')"
    echo
    echo "| Parameter | Panel module | Image | Compatible? |"
    echo "| --- | --- | --- | --- |"
    echo "| Type | EZSP NCP (Zigbee) | $type | $([[ $type == ncp-uart-* ]] && echo yes || echo 'no — different protocol (Thread/RCP)') |"
    echo "| Flow control | software | $ft | $([[ $type == ncp-uart-sw ]] && echo yes || echo 'no — needs RTS/CTS') |"
    echo "| Speed | 115200 | $baud | $([[ $baud == 115200 ]] && echo yes || echo 'different — the bridge is reconfigured') |"
    local vnote="newer — supported by ZHA/bellows, the network moves over via the backup (menu 6 → 5)"
    [[ -z "$fver" ]] && vnote="image version not detected"
    [[ -n "$fver" && "${mver#EmberZNet }" == "${fver%.*}"* ]] && vnote="same stack version"
    echo "| Version | ${mver:-?} | ${fver:-?} | $vnote |"
    echo "| Target board | panel module (chip per marking) | ${target:-not specified} | not confirmed — UART/RF pins unknown |"
    echo "| CTUNE | $(sed -n 's/^CONFIG_CTUNE_VALUE=//p' "$p/probe.txt") | set by the build or a token | use this value when building for the module |"
    echo
    echo "Conclusion: the image $( [[ $type == ncp-uart-sw && $baud == 115200 ]] && echo 'matches the module in protocol, speed and flow control' || echo 'does NOT match the module in protocol/flow control' ). "
    echo "Write it only after confirming the chip and UART pins (marking, documentation or SWD dump)."
    echo "The reliable way is to build a recent ncp-uart-sw in silabs-firmware-builder with a manifest for this module:"
    echo "chip per marking, USART on the module pins, 115200, no RTS/CTS, CTUNE from the profile."
  } | tee "$f.compare.md"
  ok "Comparison saved: $f.compare.md"
}

zb_baud_menu() {
  zb_need_root || return
  [[ "$(zb_mode)" == bridge ]] || { err "The bridge is not enabled (menu 6 → 2)"; return 1; }
  local cur; cur=$(rsh "cat $ZB_DIR/bridge.conf 2>/dev/null" | sed -n 's/^BAUD=//p')
  echo "Current bridge speed: ${cur:-115200}"
  local b; b=$(ask "New speed (115200 — stock NCP/bootloader, 460800/230400 — RCP)" "${cur:-115200}")
  [[ "$b" =~ ^(57600|115200|230400|460800|921600)$ ]] || { err "Invalid speed"; return 1; }
  zb_set_baud "$b"
}

menu_zigbee() {
  echo "${B}6. Zigbee → Home Assistant${N}  (EFR32 module on $ZB_TTY)"
  echo "  1) Status"
  echo "  2) Enable the bridge for ZHA (EZSP over TCP $ZB_PORT) — recommended"
  echo "  3) Restore the stock lmiot-efr32 gateway"
  echo "  4) MQTT mode (keep the vendor gateway) — instructions"
  echo "  ── EFR32 module firmware (through the bridge; needs universal-silabs-flasher) ──"
  echo "  5) Back up module firmware and parameters (version, configuration, CTUNE, Zigbee network) → profile"
  echo "  6) Flash your own .gbl file"
  echo "  7) Download firmware (darkxst: Sonoff ZBDongle-E etc.) and compare with the module profile — no writing"
  echo "  8) Bridge speed (115200 / 230400 / 460800)"
  echo "  9) Compare any .gbl with the module profile"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) zb_status ;; 2) zb_enable_bridge ;; 3) zb_restore_vendor ;; 4) zb_mqtt_help ;;
    5) zb_fw_backup ;; 6) zb_flash_file ;; 7) zb_fw_catalog ;; 8) zb_baud_menu ;;
    9) local gf; gf=$(ask "Path to .gbl"); zb_fw_compare "${gf/#\~/$HOME}" ;;
    *) return ;;
  esac
}

# =============================================================================
#  5. README
# =============================================================================
menu_readme() {
  local src="$SCRIPT_DIR/README.md" out="$WORKDIR/README.md" dev="$WORKDIR/README-device.md"
  if [[ -f "$src" ]]; then cp -f "$src" "$out"; else warn "README.md not found next to the script ($SCRIPT_DIR)."; fi
  {
    echo "# My SMT156 panel — latest diagnostics data"
    echo
    if [[ -f "$WORKDIR/diag-latest/summary.md" ]]; then sed '1d' "$WORKDIR/diag-latest/summary.md"
    else echo "Diagnostics have not been run yet: menu 4 → 1."; fi
    echo
    echo "## Backups"
    ls -1dt "$WORKDIR"/backup-* 2>/dev/null | while read -r b; do echo "- $(basename "$b") — $(du -sh "$b" | cut -f1)"; done
    echo
    echo "Configuration: PANEL_IP=${PANEL_IP:-?}, HA_URL=$HA_URL"
  } > "$dev"
  ok "General README: $out"; ok "README for your panel: $dev"
  yes_no "Open the README now?" && ${PAGER:-less} "$out" "$dev"
}

# =============================================================================
# =============================================================================
#  7. RELAY / IO / IR BRIDGE → HOME ASSISTANT (panel_bridge in Termux, MQTT)
# =============================================================================
TERMUX_HOME=/data/data/com.termux/files/home

BRIDGE_MIN="3.7"     # the bridge version this script version expects

bridge_src() { # find the bridge files next to the script and check their version
  local d v
  for d in "$SCRIPT_DIR/bridge" "$SCRIPT_DIR" "$WORKDIR/bridge"; do
    [[ -f "$d/panel_bridge.py" && -f "$d/install-termux.sh" && -f "$d/cpp/panel_bridge.cpp" ]] || continue
    v=$(grep -m1 -oE '^VERSION = "[0-9.]+' "$d/panel_bridge.py" | grep -oE '[0-9.]+$')
    if [[ -z "$v" ]] || ! ver_ge "$v" "$BRIDGE_MIN"; then
      warn "$d has an old bridge version (${v:-before 3.2}), $BRIDGE_MIN is needed — update the whole repository (git pull or a new archive)," >&2
      warn "otherwise the bridge will not understand the new settings (Panel Assistant device)." >&2
      yes_no "Continue with the old version anyway?" >&2 || return 1
    fi
    echo "$d"; return 0
  done
  return 1
}

bridge_input_devs() { # eventN of the IR receiver and the climate sensor
  ash cat /proc/bus/input/devices | awk '/^N: Name=/{n=tolower($0)} /^H: Handlers=/{ if (n ~ /pwm|sun-ths|sun-hum/ && match($0,/event[0-9]+/)) print substr($0,RSTART,RLENGTH) }' | sort -u
}

bridge_input_access() { # open /dev/input/eventN for IR/climate (until reboot, needs root)
  local e perm closed=()
  for e in $(bridge_input_devs); do
    perm=$(ash ls -l "/dev/input/$e" | awk '{print $1}')
    [[ "${perm:7:1}" == r ]] || closed+=("$e")
  done
  ((${#closed[@]})) || { ok "The IR receiver and the climate sensor are readable"; return 0; }
  warn "No read access to /dev/input/{${closed[*]}}: without it the bridge will not see the IR remote and climate."
  [[ "$ROOT" != none ]] || { echo "  No root — IR and climate will not work through the bridge (relays and IO will)."; return 0; }
  if yes_no "Open access now (chmod 644 via root; after a panel reboot — repeat: menu 7 → 3)?"; then
    for e in "${closed[@]}"; do rsh "chmod 644 /dev/input/$e"; done; ok "Access open until reboot"
  fi
}

bridge_link_json() { # bridge_link_json <file> — relays in the Panel Assistant device? illuminance from the bridge?
  local out="$1" link=false light=false macs m
  if ash pm list packages | grep -qiE "$PA_PATTERN"; then
    echo "Relays, IO and IR can be shown inside the Panel Assistant device instead of a separate MQTT device."
    echo "  Home Assistant merges devices with the same MAC address — the bridge will report the panel's MAC."
    yes_no "Show them in the Panel Assistant device?" && link=true
  fi
  echo "Light sensor: Android reports only changes, so after a Panel Assistant restart"
  echo "  its «Illuminance» stays empty until the light changes. The bridge reads the current value at once (8 steps, 10…10240 lx)."
  yes_no "Publish the illuminance from the bridge (sensor «Osveshchennost»)?" && light=true
  for m in eth0 wlan0; do macs+=" $(ash cat /sys/class/net/$m/address 2>/dev/null | tr -d '\r' | grep -iE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$')"; done
  python3 -I -c 'import json,sys; json.dump({"LINK_TO_PANEL": sys.argv[2] == "true", "MACS": sys.argv[3].split(), "ENABLE_LIGHT": sys.argv[4] == "true"}, open(sys.argv[1], "w"))' "$out" "$link" "$macs" "$light"
  [[ "$link" == true ]] && echo "  Panel MAC: ${macs# } (if empty — the bridge reads them itself)"
  [[ "$link" == true ]] && echo "  If there used to be a separate «SMT156 …» device in MQTT, delete it once it is empty after the move."
  [[ "$light" == true ]] && echo "  Panel Assistant → ambient-light source: choose the bridge's «Osveshchennost» sensor (auto-brightness, Ambient theme)."
}

bridge_install() {
  say "Installing the panel_bridge bridge (relays, IO, IR → MQTT → Home Assistant)"
  local src; src=$(bridge_src) || { err "No bridge/panel_bridge.py and bridge/install-termux.sh next to the script — download the whole repository."; return 1; }
  cat <<EOF
What you need beforehand:
  • in Home Assistant — the Mosquitto broker add-on and the MQTT integration;
  • a user for MQTT (the panel user from README 3.1 works — the HA broker accepts HA users);
  • on the panel — Termux and Termux:Boot from F-Droid (not Google Play), Termux opened once.
EOF
  connect_panel || return
  detect_root
  local p miss=()
  for p in com.termux com.termux.boot; do ash pm list packages "$p" | grep -qx "package:$p" || miss+=("$p"); done
  if ((${#miss[@]})); then
    err "Missing on the panel: ${miss[*]}"
    if yes_no "Download and install them from F-Droid now?" && fdroid_install "${miss[@]}"; then
      warn "Open Termux and Termux:Boot on the panel once each (Termux — wait for «~ \$»), then repeat item 7 → 1."
      return 0
    fi
    echo "  Install from F-Droid: https://f-droid.org/packages/com.termux/ and https://f-droid.org/packages/com.termux.boot/"
    echo "  (or download the APKs on the PC and: adb install <file.apk>), open Termux and Termux:Boot once each, repeat this item."
    return 1
  fi
  if [[ "$ROOT" != none ]] && [[ -z "$(rsh "ls /data/data/com.termux/files/usr/bin/bash 2>/dev/null")" ]]; then
    warn "Termux is not initialised yet: open it on the panel and wait for the «~ \$» prompt, then press Enter here."
    ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; pause
  fi

  local broker host user pass node name ir clim iomode
  host=$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")
  broker=$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}'); broker=${broker:-$host}
  broker=$(ask "MQTT broker address (Home Assistant IP; .local may not work on the panel)" "$broker")
  user=$(ask "MQTT: user" "panel")
  read -r -s -p "MQTT: password: " pass; echo
  node=$(ask "Panel identifier (Latin letters, no spaces)" "smt156_${PANEL_IP##*.}")
  node=$(tr -cd 'A-Za-z0-9_-' <<<"$node"); node=${node:-smt156}
  name=$(ask "Device name in HA" "SMT156 ${node#smt156_}")
  iomode=$(ask "IO-1/IO-2 lines: input — sensor (dry contact), output — switch" "input")
  yes_no "Send IR remote codes to HA?" && ir=true || ir=false
  yes_no "Send temperature and humidity (only if Panel Assistant does not provide them)?" && clim=true || clim=false
  local variant; variant=$(bridge_variant_ask python)

  local tmp; tmp=$(mktemp -d)
  python3 -I - "$tmp/panel_bridge.json" "$broker" "$user" "$pass" "$node" "$name" "$iomode" "$ir" "$clim" <<'PYJ'
import json, sys
out, broker, user, pw, node, name, iomode, ir, clim = sys.argv[1:]
json.dump({"BROKER": broker, "PORT": 1883, "USER": user, "PASSWORD": pw, "NODE": node, "NAME": name,
           "RELAYS": {"1": 3, "2": 2}, "IO_LINES": {"1": 0, "2": 1}, "IO_MODE": iomode,
           "ENABLE_IR": ir == "true", "ENABLE_CLIMATE": clim == "true"}, open(out, "w"), ensure_ascii=False, indent=1)
PYJ
  bridge_link_json "$tmp/panel_bridge.link.json"
  a shell mkdir -p /sdcard/panel_bridge >/dev/null
  a push "$src/panel_bridge.py" "$src/cpp/panel_bridge.cpp" "$src/install-termux.sh" "$tmp/panel_bridge.json" "$tmp/panel_bridge.link.json" /sdcard/panel_bridge/ >/dev/null \
    && ok "Files copied to /sdcard/panel_bridge/" || { rm -rf "$tmp"; err "adb push failed"; return 1; }
  rm -rf "$tmp"
  ash pm grant com.termux android.permission.READ_EXTERNAL_STORAGE  >/dev/null 2>&1
  ash pm grant com.termux android.permission.WRITE_EXTERNAL_STORAGE >/dev/null 2>&1
  ash dumpsys deviceidle whitelist +com.termux >/dev/null 2>&1        # do not let Termux sleep
  ash dumpsys deviceidle whitelist +com.termux.boot >/dev/null 2>&1
  [[ "$ir" == true || "$clim" == true ]] && bridge_input_access

  say "Starting the installation in Termux on the panel"
  ash input keyevent 224 >/dev/null 2>&1                              # wake the screen
  ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; sleep 4
  ash input text "bash%s/sdcard/panel_bridge/install-termux.sh%s--$variant"; ash input keyevent 66
  echo "  The installation is running on the panel's screen ($([[ $variant == cpp ]] && echo "clang and the C++ build" || echo "Python, paho-mqtt")) — 2–5 minutes. If the command was not typed,"
  echo "  type in Termux by hand: bash /sdcard/panel_bridge/install-termux.sh --$variant"
  if [[ "$ROOT" != none ]]; then
    local i
    for i in $(seq 1 60); do
      rsh "grep -q '^config:' $TERMUX_HOME/panel_bridge/panel_bridge.log 2>/dev/null && echo y" | grep -q y && break
      (( i % 6 == 0 )) && echo "  …waiting for the bridge to start ($((i*5)) s)"
      sleep 5
    done
    rsh "tail -n 5 $TERMUX_HOME/panel_bridge/panel_bridge.log 2>/dev/null" | sed 's/^/    /'
  else pause; fi
  if have mosquitto_sub && yes_no "Check that the bridge is connected to the broker (mosquitto_sub, 20 s)?"; then
    local st; st=$(timeout 20 mosquitto_sub -h "$broker" -u "$user" -P "$pass" -t "panel/$node/status" -C 1 2>/dev/null)
    [[ "$st" == online ]] && ok "The bridge is connected: panel/$node/status = online" || warn "No status received — see the log (menu 7 → 2)."
  fi
  cat <<EOF

In Home Assistant: Settings → Devices & services → MQTT → device «$name»:
  switches «Rele 1/2»$([[ "$iomode" == output ]] && echo ", «IO-1/2»" || echo ", sensors «IO-1/2»")$([[ "$ir" == true ]] && echo ", sensor «IR kod»")$([[ "$clim" == true ]] && echo ", temperature and humidity").
The bridge starts by itself after a panel reboot (Termux:Boot). Check which relay clicks and label the terminals.
EOF
}

bridge_variant_ask() { # bridge_variant_ask <python|keep> — Python or C++ → output: python, cpp or keep
  local def=1
  echo "Bridge variant:" >&2
  if [[ "$1" == keep ]]; then
    echo "  1) keep the installed one   2) Python   3) C++ (native)" >&2
    case "$(ask "Choice" 1)" in 2) echo python ;; 3) echo cpp ;; *) echo keep ;; esac
    return
  fi
  echo "  1) Python — easier to edit right on the panel; installs Python and paho-mqtt (~150 MB), ~25 MB of memory" >&2
  echo "  2) C++ — native, ~2 MB of memory; built on the panel with clang from Termux (temporary," >&2
  echo "     until Panel Assistant itself has the relays). Same settings and HA entities." >&2
  case "$(ask "Choice" "$def")" in 2) echo cpp ;; *) echo python ;; esac
}

bridge_update() { # update the bridge (Python or C++), the settings on the panel stay
  local src; src=$(bridge_src) || { err "No bridge/panel_bridge.py next to the script — download the whole repository."; return 1; }
  connect_panel || return
  detect_root
  local tmp variant flag=""; tmp=$(mktemp -d)
  bridge_link_json "$tmp/panel_bridge.link.json"
  variant=$(bridge_variant_ask keep)
  [[ "$variant" != keep ]] && flag="--$variant"
  a shell mkdir -p /sdcard/panel_bridge >/dev/null
  a push "$src/panel_bridge.py" "$src/cpp/panel_bridge.cpp" "$src/install-termux.sh" "$tmp/panel_bridge.link.json" /sdcard/panel_bridge/ >/dev/null || { rm -rf "$tmp"; err "adb push failed"; return 1; }
  rm -rf "$tmp"
  ash input keyevent 224 >/dev/null 2>&1
  ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; sleep 4
  ash input text "bash%s/sdcard/panel_bridge/install-termux.sh%s--update${flag:+%s$flag}"; ash input keyevent 66
  ok "Update started in Termux on the panel (settings and password are unchanged)"
  echo "  If the command was not typed, type in Termux: bash /sdcard/panel_bridge/install-termux.sh --update${flag:+ $flag}"
  sleep 15; [[ "$ROOT" != none ]] && bridge_status
}

bridge_status() {
  connect_panel || return
  detect_root
  [[ "$ROOT" != none ]] || { warn "Without root the Termux log cannot be read: open Termux → cat ~/panel_bridge/panel_bridge.log"; return; }
  echo "Process: $(ash 'ps -A -o PID,ARGS' | grep -E '[p]anel_bridge\.py|[.]/panel_bridge$' | sed 's/^ *//' | head -2 | tr '\n' ';')"
  echo "Variant: $(rsh "cat $TERMUX_HOME/panel_bridge/variant 2>/dev/null" || true)"
  echo "Autostart: $(rsh "ls $TERMUX_HOME/.termux/boot/panel_bridge.sh 2>/dev/null" | grep -q boot && echo yes || echo no)"
  echo "Version on the panel: $(rsh "if [ \"\$(cat $TERMUX_HOME/panel_bridge/variant 2>/dev/null)\" = cpp ]; then $TERMUX_HOME/panel_bridge/panel_bridge --version; else grep -m1 -o '^VERSION = \"[0-9.]*' $TERMUX_HOME/panel_bridge/panel_bridge.py; fi 2>/dev/null" | grep -o '[0-9.]*\( (C++)\)\?$' || echo 'older than 3.2')"
  echo "Extra settings (panel_bridge.link.json): $(rsh "cat $TERMUX_HOME/panel_bridge/panel_bridge.link.json 2>/dev/null" || true)"
  echo "Log since the last start:"
  rsh "f=$TERMUX_HOME/panel_bridge/panel_bridge.log; n=\$(grep -n '^=====' \$f 2>/dev/null | tail -1 | cut -d: -f1); tail -n +\${n:-1} \$f 2>/dev/null | tail -n 25" | sed 's/^/    /'
}

bridge_remove() {
  connect_panel || return
  detect_root
  confirm_word "Remove the panel_bridge bridge from the panel (its HA entities will become unavailable)?" || return
  if [[ "$ROOT" != none ]]; then
    rsh "pkill -f 'while true; do .*panel_bridge'; pkill -f panel_bridge.py; pkill -x panel_bridge; rm -rf $TERMUX_HOME/panel_bridge $TERMUX_HOME/.termux/boot/panel_bridge.sh"
    ok "Bridge removed. In HA, delete the device in the MQTT integration."
  else
    echo "In Termux run: pkill -f 'while true; do .*panel_bridge'; pkill -f panel_bridge.py; pkill -x panel_bridge; rm -rf ~/panel_bridge ~/.termux/boot/panel_bridge.sh"
  fi
  a shell rm -rf /sdcard/panel_bridge >/dev/null 2>&1
}

menu_bridge() {
  echo "${B}7. Relay / IO / IR bridge → Home Assistant (panel_bridge, MQTT)${N}"
  echo "  1) Install or update"
  echo "  2) Status and log"
  echo "  3) Open access to the IR receiver and climate sensor (after every reboot, needs root)"
  echo "  4) Remove"
  echo "  5) Update the bridge / Python or C++ / Panel Assistant device / illuminance (MQTT settings are kept)"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) bridge_install ;;
    5) bridge_update ;;
    2) bridge_status ;;
    3) connect_panel && { detect_root; bridge_input_access; } ;;
    4) bridge_remove ;;
    *) return ;;
  esac
}

# =============================================================================
#  8. APK INSTALLATION
# =============================================================================
apk_explain() { # apk_explain <adb install output> — a plain explanation of the error
  case "$1" in
    *UPDATE_INCOMPATIBLE*)  echo "  The signature does not match the installed app: remove the old one (menu 8 → 4) and retry." ;;
    *VERSION_DOWNGRADE*)    echo "  The panel has a newer version. Downgrading is possible with -d (the script will offer it)." ;;
    *NO_MATCHING_ABIS*)     echo "  The APK is built for another CPU. The panel needs arm64-v8a or armeabi-v7a: $(ash getprop ro.product.cpu.abilist)." ;;
    *OLDER_SDK*)            echo "  The app needs a newer Android than Android $(ash getprop ro.build.version.release) on the panel." ;;
    *INSUFFICIENT_STORAGE*) echo "  Not enough storage on the panel." ;;
    *INVALID_APK*|*PARSE_FAILED*) echo "  The file is damaged or is not an APK." ;;
    *MISSING_SPLIT*)        echo "  This is a split app: all parts are needed (.apks/.xapk/.apkm or a folder with base.apk and split_*.apk)." ;;
    *VERIFICATION_FAILURE*|*VERIFICATION_TIMEOUT*)
                            echo "  The package verifier rejected the installation (app verification for installs over ADB)." ;;
  esac
}

apk_verify_off() { # turn off verification of installs over ADB (asks once per session)
  [[ "${APK_VERIFY_OFF:-}" == done ]] && return 1
  echo "  Verifiers on the panel: $(ash cmd package query-receivers --brief -a android.intent.action.PACKAGE_NEEDS_VERIFICATION 2>/dev/null | grep -v '^No' | awk -F/ 'NF>1{print $1}' | sort -u | tr '\n' ' ')"
  echo "  Now: verifier_verify_adb_installs=$(ash settings get global verifier_verify_adb_installs), package_verifier_enable=$(ash settings get global package_verifier_enable)"
  yes_no "Turn off app verification for installs over ADB and retry? (restore: menu 8 → 6)" || return 1
  ash settings put global verifier_verify_adb_installs 0
  ash settings put global package_verifier_enable 0
  APK_VERIFY_OFF=done; ok "Verification of installs over ADB is off"
}

apk_install_one() { # apk_install_one <file.apk|.apks|.xapk|.apkm|folder> — with flags from APK_FLAGS
  local f="$1" out tmp parts=()
  case "${f,,}" in
    *.apks|*.xapk|*.apkm)
      need unzip "sudo pacman -S unzip" || return 1
      tmp=$(mktemp -d); unzip -qo "$f" '*.apk' -d "$tmp" 2>/dev/null
      mapfile -t parts < <(find "$tmp" -name '*.apk' | sort)
      [[ "${f,,}" == *.xapk ]] && unzip -l "$f" 2>/dev/null | grep -qi '\.obb' && warn "The .xapk contains OBB data — the script does not copy it (Android/obb/<package>/ manually)."
      ;;
    *) if [[ -d "$f" ]]; then mapfile -t parts < <(find "$f" -maxdepth 1 -iname '*.apk' | sort); else parts=("$f"); fi ;;
  esac
  ((${#parts[@]})) || { err "No APK in $f"; [[ -n "${tmp:-}" ]] && rm -rf "$tmp"; return 1; }
  printf '  %-40s ' "$(basename "$f")$( ((${#parts[@]} > 1)) && echo " (${#parts[@]} parts)")"
  if ((${#parts[@]} > 1)); then out=$(a install-multiple "${APK_FLAGS[@]}" "${parts[@]}" 2>&1)
  else out=$(a install "${APK_FLAGS[@]}" "${parts[0]}" 2>&1); fi
  [[ -n "${tmp:-}" ]] && rm -rf "$tmp"
  if grep -q Success <<<"$out"; then echo "${G}ok${N}"; return 0; fi
  echo "${R}error${N}: $(grep -oE 'INSTALL_[A-Z_]+|Failure \[[^]]*\]' <<<"$out" | head -1)"
  apk_explain "$out"
  if [[ "$out" == *VERIFICATION_FAILURE* || "$out" == *VERIFICATION_TIMEOUT* ]]; then
    if apk_verify_off; then apk_install_one "$f"; return; fi
    [[ "${APK_VERIFY_OFF:-}" == done ]] && apk_verify_hint
    return 1
  fi
  if [[ "$out" == *VERSION_DOWNGRADE* ]] && yes_no "Install with a version downgrade (-d)?"; then
    APK_FLAGS+=(-d); apk_install_one "$f"; local rc=$?; unset 'APK_FLAGS[-1]'; return $rc
  fi
  return 1
}

apk_verify_hint() { # verification is already off, but the install is still rejected
  warn "ADB verification is already off, but the install is still refused — a restriction of the vendor firmware."
  echo "  Options: install the APK on the panel itself through a file manager (allow «Install unknown apps»),"
  echo "  ask the seller how to lift the restriction, or look at the verifiers: adb shell dumpsys package | grep -A3 -i verifier"
}

apk_verify_restore() {
  connect_panel || return
  ash settings put global verifier_verify_adb_installs 1
  ash settings put global package_verifier_enable 1
  APK_VERIFY_OFF=""; ok "Verification of installs over ADB is on again"
}

apk_install_files() {
  connect_panel || return
  local p f list=() bad=0
  p=$(ask "Path to an APK (.apk/.apks/.xapk/.apkm) or a folder with them")
  p="${p/#\~/$HOME}"; [[ -e "$p" ]] || { err "Not found: $p"; return 1; }
  if [[ -d "$p" ]]; then
    if compgen -G "$p/base.apk" >/dev/null || compgen -G "$p/split_*.apk" >/dev/null; then list=("$p")   # a single split app
    else mapfile -t list < <(find "$p" -maxdepth 1 -type f \( -iname '*.apk' -o -iname '*.apks' -o -iname '*.xapk' -o -iname '*.apkm' \) | sort); fi
  else list=("$p"); fi
  ((${#list[@]})) || { err "No APK in $p"; return 1; }
  echo "To install: ${#list[@]}"
  APK_FLAGS=(-r)
  yes_no "Grant all permissions to the apps right away (-g; handy for a kiosk, but the app gets everything it asks for)?" && APK_FLAGS+=(-g)
  for f in "${list[@]}"; do apk_install_one "$f" || bad=$((bad+1)); done
  (( bad )) && warn "Not installed: $bad of ${#list[@]}" || ok "Installed: ${#list[@]}"
}

fdroid_install() { # fdroid_install <package…> — the suggested version from f-droid.org (with fallbacks)
  connect_panel || return
  need curl "sudo pacman -S curl" || return 1
  local pkg code codes d="$WORKDIR/apk" bad=0 done out
  mkdir -p "$d"; APK_FLAGS=(-r)
  for pkg in "$@"; do
    # suggestedVersionCode, then every published versionCode (the suggested build may not exist yet,
    # and some apps have separate builds for different CPUs)
    codes=$(curl -fsS -m 20 "https://f-droid.org/api/v1/packages/$pkg" | python3 -I -c 'import json,sys
j=json.load(sys.stdin); c=[j.get("suggestedVersionCode")]+[p["versionCode"] for p in j.get("packages",[])]
print(" ".join(dict.fromkeys(str(x) for x in c if x)))' 2>/dev/null)
    [[ -n "$codes" ]] || { err "$pkg: F-Droid did not answer or there is no such package"; bad=$((bad+1)); continue; }
    done=no; out=""
    for code in $codes; do
      if [[ ! -s "$d/${pkg}_$code.apk" ]]; then
        curl -fsL -m 300 --retry 2 -o "$d/${pkg}_$code.apk.part" "https://f-droid.org/repo/${pkg}_$code.apk" \
          && mv -f "$d/${pkg}_$code.apk.part" "$d/${pkg}_$code.apk" || { rm -f "$d/${pkg}_$code.apk.part"; continue; }
      fi
      out=$(a install "${APK_FLAGS[@]}" "$d/${pkg}_$code.apk" 2>&1)
      if grep -q Success <<<"$out"; then ok "$pkg (versionCode $code) installed"; done=yes; break; fi
      grep -q NO_MATCHING_ABIS <<<"$out" && continue            # a build for another CPU — try the next one
      if grep -qE 'VERIFICATION_(FAILURE|TIMEOUT)' <<<"$out" && apk_verify_off; then
        out=$(a install "${APK_FLAGS[@]}" "$d/${pkg}_$code.apk" 2>&1)
        if grep -q Success <<<"$out"; then ok "$pkg (versionCode $code) installed"; done=yes; break; fi
      fi
      err "$pkg: $(grep -oE 'INSTALL_[A-Z_]+' <<<"$out" | head -1)"; apk_explain "$out"; break
    done
    [[ $done == yes ]] || { [[ -z "${out:-}" ]] && err "$pkg: no build could be downloaded"; bad=$((bad+1)); }
  done
  return $bad
}

apk_list() {
  connect_panel || return
  say "Third-party apps on the panel"
  local p
  for p in $(ash pm list packages -3 | cut -d: -f2 | sort); do
    printf '  %-45s %s\n' "$p" "$(ash dumpsys package "$p" | grep -m1 versionName | sed 's/.*=//')"
  done
}

apk_uninstall() {
  connect_panel || return
  local pk sel
  mapfile -t pk < <(ash pm list packages -3 | cut -d: -f2 | sort)
  ((${#pk[@]})) || { warn "No third-party apps"; return; }
  local i; for i in "${!pk[@]}"; do printf '  %2d) %s\n' $((i+1)) "${pk[$i]}"; done
  sel=$(ask "Number (or package name)")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#pk[@]} )) && sel=${pk[$((sel-1))]}
  [[ -n "$sel" ]] || return
  [[ "$sel" =~ $PA_PATTERN ]] && warn "This is Panel Assistant — remove it via menu 2 → 1 (restores the stock launcher)."
  confirm_word "Remove $sel from the panel (the app data is removed too)?" || return
  a uninstall "$sel" 2>&1 | grep -q Success && ok "Removed $sel" || err "Could not remove $sel"
}

webview_info() { # current WebView and the allowed options
  local d; d=$(ash dumpsys webviewupdate 2>/dev/null)
  echo "Current WebView: $(grep -m1 -i 'Current WebView package' <<<"$d" | sed -E 's/.*\): *//; s/.*package: *//')"
  echo "WebView options in this firmware:"
  grep -iE 'Valid package|Invalid package|is installed|Package name' <<<"$d" | sed 's/^ */    /' | head -12
}

WEBVIEW_PAGE="https://www.apkmirror.com/apk/google-inc/android-system-webview/"

webview_find_file() { # the newest downloaded WebView file in the Downloads folder
  find "$HOME/Загрузки" "$HOME/Downloads" "$WORKDIR/apk" -maxdepth 1 -type f \
       \( -iname '*webview*.apk' -o -iname '*webview*.apkm' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
}

webview_update() {
  connect_panel || return
  say "WebView: update"
  webview_info
  local cur_name cur_code
  cur_name=$(ash dumpsys package com.google.android.webview | grep -m1 versionName | sed 's/.*=//')
  cur_code=$(ash dumpsys package com.google.android.webview | grep -m1 -o 'versionCode=[0-9]*' | cut -d= -f2)
  cat <<EOF

Where to get a new version: APKMirror → Android System WebView (the page opens in the browser):
  $WEBVIEW_PAGE
How to choose:
  1. The newest version WITHOUT the «beta» label (the panel has ${cur_name:-?} now).
  2. In the variants table — «arm64-v8a + armeabi-v7a», «Android 10+» (or «12L+»), «nodpi», type APK.
  3. The downloaded file name must contain «arm64-v8a» (APKMirror puts the architecture in the file name).
  4. Size — about 90–250 MB. A 5 MB file does NOT fit: it is a stub that needs a separate Trichrome Library.
  5. «Download APK» → the file is saved to Downloads; the script finds it by itself.
EOF
  have xdg-open && yes_no "Open the page in the browser?" && { xdg-open "$WEBVIEW_PAGE" >/dev/null 2>&1 & }
  local f; f=$(webview_find_file)
  f=$(ask "Path to the WebView file (.apk/.apkm), empty — only choose the implementation" "$f")
  if [[ -n "$f" ]]; then
    f="${f/#\~/$HOME}"; [[ -e "$f" ]] || { err "Not found: $f"; return 1; }
    local code size
    code=$(basename "$f" | grep -oE -- '-[0-9]{9,}' | head -1 | tr -d -)
    size=$(( $(stat -c %s "$f") / 1048576 ))
    echo "File: $(basename "$f"), ${size} MiB${code:+, versionCode $code}"
    (( size < 20 )) && { warn "The file is too small (${size} MiB) — it is a Trichrome stub that needs the Trichrome Library. Download the full variant."; yes_no "Install anyway?" || return 1; }
    [[ "$(basename "$f")" == *arm64* ]] || { warn "The file name has no «arm64-v8a» — this may be a variant for another device (x86 or armeabi-v7a only)."; yes_no "Install anyway?" || return 1; }
    [[ -n "$code" && -n "$cur_code" ]] && (( code <= cur_code )) && { warn "The file version is not newer than the installed one ($code ≤ $cur_code)."; yes_no "Install anyway?" || return 1; }
    APK_FLAGS=(-r); apk_install_one "$f" || return 1
  fi
  local pkg; pkg=$(ask "Which package to use as WebView" "com.google.android.webview")
  ash cmd webviewupdate set-webview-implementation "$pkg" 2>&1 | sed 's/^/  /'
  webview_info
  local pa; pa=$(ash pm list packages | grep -iE "$PA_PATTERN" | head -1 | cut -d: -f2)
  [[ -n "$pa" ]] && yes_no "Restart Panel Assistant ($pa) so it picks up the new WebView?" && { ash am force-stop "$pa"; ash monkey -p "$pa" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; ok "Panel Assistant restarted"; }
}

menu_apk() {
  echo "${B}8. APK installation${N}"
  echo "  1) Install from the PC: a .apk / .apks / .xapk / .apkm file or a folder with APKs"
  echo "  2) Install from F-Droid: Termux + Termux:Boot (for the bridge, menu 7)"
  echo "  3) Install from F-Droid by package name"
  echo "  4) Remove an app"
  echo "  5) List installed apps"
  echo "  6) Turn verification of installs over ADB back on (if it was turned off)"
  echo "  7) WebView: current version, update from a file, choose the implementation"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) apk_install_files ;;
    2) fdroid_install com.termux com.termux.boot && echo "Open Termux and Termux:Boot on the panel once each." ;;
    3) local p; p=$(ask "Package(s) separated by spaces, e.g. com.termux.api"); [[ -n "$p" ]] && fdroid_install $p ;;
    4) apk_uninstall ;;
    5) apk_list ;;
    6) apk_verify_restore ;;
    7) webview_update ;;
    *) return ;;
  esac
}

# =============================================================================
#  9. HOME ASSISTANT OS AND PANEL ASSISTANT CONFIGURATION
# =============================================================================
pick_file() { # pick_file <folder> <pattern> <prompt> → path (default: the newest file)
  local last; last=$(find "$1" -type f -name "$2" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  ask "$3" "$last"
}

hacfg_target() { # Home Assistant SSH for tools/ha-config.sh → HACFG (command) and HA_SSH_HOST
  HACFG_SH="$SCRIPT_DIR/tools/ha-config.sh"
  [[ -f "$HACFG_SH" ]] || { err "$HACFG_SH is missing — download the whole repository (the tools folder next to the script)."; return 1; }
  need ssh "sudo pacman -S openssh" || return 1
  HA_SSH_HOST=$(ask "Home Assistant SSH: address" "${HA_SSH_HOST:-$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")}")
  HA_SSH_PORT=$(ask "SSH: port (Terminal & SSH add-on — 22)" "$HA_SSH_PORT")
  HA_SSH_USER=$(ask "SSH: user" "$HA_SSH_USER")
  if [[ ! -f "$HA_SSH_KEY" ]]; then
    local k; for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do [[ -f "$k" ]] && { HA_SSH_KEY="$k"; break; }; done
  fi
  HA_SSH_KEY=$(ask "SSH: private key" "$HA_SSH_KEY")
  save_conf
  HACFG=(bash "$HACFG_SH" -u "$HA_SSH_USER" -p "$HA_SSH_PORT" -k "$HA_SSH_KEY")
  if [[ ! -f "$HA_SSH_KEY" ]]; then
    warn "Key $HA_SSH_KEY does not exist."
    yes_no "Create the key and show where to add it in Home Assistant?" || return 1
    "${HACFG[@]}" --setup; pause
  fi
  ssh -i "$HA_SSH_KEY" -p "$HA_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
    "$HA_SSH_USER@$HA_SSH_HOST" true 2>/dev/null && return 0
  err "SSH login failed: key $HA_SSH_KEY, $HA_SSH_USER@$HA_SSH_HOST:$HA_SSH_PORT."
  echo "  In HA: Settings → Add-ons → «Terminal & SSH» (or «Advanced SSH & Web Terminal») → Configuration →"
  echo "  authorized_keys — add this line, save and restart the add-on:"
  echo "  $(cat "$HA_SSH_KEY.pub" 2>/dev/null || echo "(no file $HA_SSH_KEY.pub)")"
  return 1
}

ha_cfg_git_dir() { # git repository folder with the HA configuration (/config layout) → HA_GIT_DIR
  need git "sudo pacman -S git" || return 1
  local d top
  d=$(ask "Git repository folder of the HA configuration" "${HA_GIT_DIR:-$HOME/home-assistant-config}")
  d="${d/#\~/$HOME}"
  top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) || { err "$d is not a git repository (git clone … or git init)"; return 1; }
  [[ -f "$top/configuration.yaml" ]] || warn "No configuration.yaml in $top — the repository should mirror the /config folder."
  HA_GIT_DIR="$top"; save_conf
}

ha_cfg_pull() {
  say "HAOS: download the Home Assistant configuration (passwords, tokens and keys become REDACTED on the server itself)"
  hacfg_target || return 1
  local out="$WORKDIR/ha-config/ha-config-$(stamp)" args=()
  echo "  1) HA configuration and all add-ons (addon_configs files and the «Configuration» tab)"
  echo "  2) HA configuration and only some add-ons"
  echo "  3) HA configuration only"
  case "$(ask "Choice" 1)" in
    2) args=(-a "$(ask "Add-ons: part of the name, several — separated by |" "asterisk|mosquitto")") ;;
    3) args=(-A) ;;
  esac
  mkdir -p "$WORKDIR/ha-config"
  "${HACFG[@]}" "${args[@]}" -o "$out" "$HA_SSH_HOST" || { err "Download failed"; return 1; }
  chmod -R go-rwx "$out" "$out.tar.gz" 2>/dev/null
  ok "Configuration: $out"
  yes_no "Put the files into the configuration git repository?" && ha_cfg_to_git "$out"
  return 0
}

ha_cfg_to_git() { # ha_cfg_to_git <downloaded folder> — update the git repository files (no commit unless asked)
  local src="$1/homeassistant" repo list n=0 f
  [[ -d "$src" ]] || { err "No homeassistant folder in $1"; return 1; }
  ha_cfg_git_dir || return 1; repo="$HA_GIT_DIR"
  list=$(mktemp)
  (cd "$src" && find . -type f -printf '%P\n' | LC_ALL=C sort) > "$list.all"
  git -C "$repo" check-ignore --stdin < "$list.all" | LC_ALL=C sort > "$list.ign"   # the repository's .gitignore
  LC_ALL=C comm -23 "$list.all" "$list.ign" > "$list"
  while IFS= read -r f; do
    mkdir -p "$repo/$(dirname "$f")" && cp -p "$src/$f" "$repo/$f" && n=$((n + 1))
  done < "$list"
  ok "Files copied: $n (skipped by .gitignore: $(wc -l < "$list.ign"))"
  echo "Add-ons (addon_configs) are not copied into the repository: they have their own layout — see $1/addon_configs."
  git -C "$repo" ls-files | LC_ALL=C sort | LC_ALL=C comm -23 - "$list.all" > "$list.only"
  [[ -s "$list.only" ]] && echo "Only in the repository (not on the server, not deleted): $(wc -l < "$list.only"), e.g.: $(head -5 "$list.only" | paste -sd' ' -)"
  # files where the server sent passwords as REDACTED placeholders are left alone: the repository version stays
  git -C "$repo" -c core.quotePath=false diff -U0 | awk '/^\+\+\+ b\//{f=substr($0,7)} /^\+[^+]/ && /REDACTED/ && f!="" {print f; f=""}' > "$list.red"
  while IFS= read -r -d '' f; do grep -q REDACTED "$repo/$f" && printf '%s\n' "$f"; done \
    < <(git -C "$repo" ls-files -z --others --exclude-standard) >> "$list.red"
  if [[ -s "$list.red" ]]; then
    warn "These files came from the server with passwords replaced by REDACTED — they are kept as in the repository:"
    while IFS= read -r f; do
      echo "    $f"
      if git -C "$repo" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then git -C "$repo" checkout -q -- "$f"; else rm -f "$repo/$f"; fi
    done < "$list.red"
    echo "  To have them updated too, move the passwords to secrets.yaml and write !secret <name> in the files."
  fi
  grep -vxF -f "$list.red" "$list" > "$list.ok" || true
  echo; git -C "$repo" status --short | head -40
  if git -C "$repo" status --porcelain | grep -q . && yes_no "Commit these files?"; then
    git -C "$repo" add --pathspec-from-file="$list.ok" && \
      git -C "$repo" commit -q -m "Home Assistant config from $HA_SSH_HOST $(date '+%Y-%m-%d %H:%M')" && \
      ok "Committed. To send it to GitHub: git -C \"$repo\" push"
  fi
  rm -f "$list" "$list.all" "$list.ign" "$list.only" "$list.red" "$list.ok"
}

ha_cfg_stage_git() { # the repository's tracked files in the ha-config.sh layout (homeassistant/ folder) → path
  local st f
  mkdir -p "$WORKDIR/ha-config"; st=$(mktemp -d "$WORKDIR/ha-config/.stage-XXXXXX") || return 1
  mkdir -p "$st/homeassistant"
  while IFS= read -r -d '' f; do
    [[ -f "$HA_GIT_DIR/$f" && "$f" != .git* ]] || continue
    case "${f,,}" in *.mp4|*.mkv|*.mov|*.avi|*.mp3|*.wav|*.gsm|*.ulaw|*.alaw) continue ;; esac   # video and sound are not needed in /config
    if (( $(stat -c %s "$HA_GIT_DIR/$f") > 5242880 )); then echo "  skipped (over 5 MB): $f" >&2; continue; fi
    mkdir -p "$st/homeassistant/$(dirname "$f")" && cp -p "$HA_GIT_DIR/$f" "$st/homeassistant/$f"
  done < <(git -C "$HA_GIT_DIR" ls-files -z)
  echo "$st"
}

ha_cfg_restore() {
  say "HAOS: upload configuration changes to Home Assistant"
  echo "The differences are shown first. Before writing, the server keeps a copy, the configuration is checked"
  echo "(ha core check), and on an error the files are put back. REDACTED lines keep their real values on the server."
  local last src stage="" rc opts=()
  last=$(ls -1dt "$WORKDIR"/ha-config/ha-config-*/ 2>/dev/null | head -1); last=${last%/}
  echo "  1) The latest downloaded folder${last:+: $last}"
  echo "  2) The configuration git repository${HA_GIT_DIR:+: $HA_GIT_DIR}"
  echo "  3) Another folder or .tar.gz archive made by ha-config.sh"
  case "$(ask "Choice" 1)" in
    1) [[ -n "$last" ]] || { err "No downloaded folders — use item 9 → 1 first"; return 1; }; src="$last" ;;
    2) ha_cfg_git_dir || return 1; stage=$(ha_cfg_stage_git) || return 1; src="$stage" ;;
    3) src=$(ask "Path" ""); src="${src/#\~/$HOME}"; [[ -e "$src" ]] || { err "$src does not exist"; return 1; } ;;
    *) return 0 ;;
  esac
  if hacfg_target; then
    [[ -d "$src/addon_options" ]] && yes_no "Upload the add-on settings too (the «Configuration» tab)?" && opts+=(-O)
    yes_no "Restart Home Assistant and the changed add-ons after the upload?" && opts+=(-R)
    "${HACFG[@]}" "${opts[@]}" --restore "$src" "$HA_SSH_HOST"; rc=$?
  else rc=1; fi
  [[ -n "$stage" ]] && rm -rf "$stage"
  return $rc
}

ha_cfg_undo() {
  say "HAOS: undo the last configuration upload"
  hacfg_target || return 1
  local opts=()
  yes_no "Restart Home Assistant and the add-ons after the undo?" && opts+=(-R)
  "${HACFG[@]}" "${opts[@]}" --undo "$HA_SSH_HOST"
}

# ------------------------------------------------- Panel Assistant: the ha-paneld HTTP API on the panel (port 8888)
PA_HTTP_PORT=8888

pa_http_base() { # ha-paneld API address → PA_BASE
  need curl "sudo pacman -S curl" || return 1
  local ip="$PANEL_IP"
  [[ -z "$ip" ]] && adb_alive && ip=$(panel_ip)
  PANEL_IP=$(ask "Panel IP" "$ip"); [[ -n "$PANEL_IP" ]] || return 1; save_conf
  PA_BASE="http://$PANEL_IP:$PA_HTTP_PORT/api/v1"
  curl -fsS -m 8 -o /dev/null "http://$PANEL_IP:$PA_HTTP_PORT/health" && return 0
  err "The panel does not answer on http://$PANEL_IP:$PA_HTTP_PORT — Panel Assistant (ha-paneld) is not running or the IP is different."
  return 1
}

pa_req() { # pa_req <method> <path> <response file> [curl arguments…] → HTTP code; waits for approval on the panel
  local m="$1" p="$2" out="$3" code try; shift 3
  for try in 1 2 3 4; do
    code=$(curl -sS -m 300 -o "$out" -w '%{http_code}' -X "$m" "$PA_BASE$p" "$@") || code=000
    if [[ "$code" == 202 ]] && grep -q 'approval-required' "$out" 2>/dev/null; then
      warn "The panel asks for approval: allow the request on the panel's screen (or in Home Assistant), then press Enter." >&2
      pause; continue
    fi
    break
  done
  echo "$code"
}

pa_cfg_export() {
  say "Panel Assistant: download the panel settings"
  pa_http_base || return 1
  local dir="$WORKDIR/pa-config" q="" f code
  mkdir -p "$dir"
  echo "Usually without passwords (MQTT, HA login etc.): convenient to keep, compare and move settings."
  yes_no "Include passwords too (the panel asks for approval, the file becomes secret)?" && q="?include_secrets=1"
  f="$dir/pa-config-${PANEL_IP//./-}-$(stamp)${q:+-secrets}.json"
  code=$(pa_req GET "/config/export$q" "$f")
  [[ "$code" == 200 ]] || { err "The panel answered $code: $(head -c 300 "$f" 2>/dev/null)"; rm -f "$f"; return 1; }
  python3 -I - "$f" <<'PY' || { rm -f "$f"; return 1; }
import json, sys
try:
    b = json.load(open(sys.argv[1], encoding="utf-8"))
    assert b.get("kind") == "ha-paneld-config" and isinstance(b.get("values"), dict)
except Exception:
    sys.exit("not a ha-paneld settings file")
print(f"  {len(b['values'])} settings, panel {b.get('exported_by', '?')}, schema {b.get('schema')}")
PY
  [[ -n "$q" ]] && chmod 600 "$f"
  ok "Panel settings: $f"
}

pa_cfg_import() {
  say "Panel Assistant: upload settings to the panel"
  pa_http_base || return 1
  local f mode="" out code exp
  f=$(pick_file "$WORKDIR/pa-config" '*.json' "Settings file"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "No file $f"; return 1; }
  yes_no "Is the file from another panel (move only the common settings, without passwords and panel-bound ones)?" && mode="mode=fleet"
  out=$(mktemp)
  code=$(pa_req POST "/config/import?dry_run=1${mode:+&$mode}" "$out" -H 'Content-Type: application/json' --data-binary "@$f")
  [[ "$code" == 200 ]] || { err "The panel did not accept the file ($code): $(head -c 400 "$out")"; rm -f "$out"; return 1; }
  exp=$(python3 -I - "$out" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
ch = r.get("changes") or []
for c in ch:
    print(f"  {c.get('key')}: {c.get('from')} -> {c.get('to')}", file=sys.stderr)
if r.get("skipped"):
    print(f"  skipped: {', '.join(r['skipped'][:20])}", file=sys.stderr)
for w in (r.get("warnings") or [])[:20]:
    print(f"  ! {w}", file=sys.stderr)
print(f"{len(ch)} {r.get('expected_cfg', '')}")
PY
  ) || { rm -f "$out"; return 1; }
  if [[ "${exp%% *}" == 0 ]]; then ok "No changes — the panel already has these settings."; rm -f "$out"; return 0; fi
  echo "Settings to change: ${exp%% *}"
  if yes_no "Apply on the panel?"; then
    code=$(pa_req POST "/config/import?expected_cfg=${exp#* }${mode:+&$mode}" "$out" -H 'Content-Type: application/json' --data-binary "@$f")
    case "$code" in
      200) ok "Done: $(head -c 300 "$out")"; echo "To put it back: menu 9 → 7 (roll back to an earlier revision)." ;;
      409) err "The panel settings changed after the check — try again." ;;
      *)   err "The panel answered $code: $(head -c 400 "$out")" ;;
    esac
  fi
  rm -f "$out"
}

pa_cfg_revisions() {
  say "Panel Assistant: roll the settings back to an earlier revision"
  pa_http_base || return 1
  local out code id; out=$(mktemp)
  code=$(pa_req GET /config/revisions "$out")
  [[ "$code" == 200 ]] || { err "The panel answered $code"; rm -f "$out"; return 1; }
  python3 -I - "$out" <<'PY' || { rm -f "$out"; return 1; }
import json, sys, time
revs = json.load(open(sys.argv[1], encoding="utf-8"))
if not revs:
    sys.exit("no revisions on the panel")
for r in revs:
    ts = str(r.get("exported_at", ""))
    when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(int(ts) / 1000)) if ts.isdigit() else ts
    print(f"  {r.get('id'):>6}  {when}  {r.get('keys')} settings")
PY
  id=$(ask "Revision number (empty — cancel)" "")
  [[ "$id" =~ ^[0-9]+$ ]] || { rm -f "$out"; return 0; }
  code=$(pa_req POST "/config/revisions/$id/restore" "$out")
  [[ "$code" == 200 ]] && ok "Settings restored: $(head -c 300 "$out")" || err "The panel answered $code: $(head -c 300 "$out")"
  rm -f "$out"
}

pa_full_backup() {
  say "Panel Assistant: full panel backup (encrypted .hpb)"
  pa_http_base || return 1
  local dir="$WORKDIR/pa-config" pw pw2 f code tmp comp=false
  echo "The archive holds all ha-paneld settings, passwords included; it is encrypted with a password you choose."
  read -r -s -p "Archive password: " pw; echo; read -r -s -p "Again: " pw2; echo
  [[ -n "$pw" && "$pw" == "$pw2" ]] || { err "The password is empty or does not match"; return 1; }
  yes_no "Add the HA Companion app login (if it is installed on the panel)?" && comp=true
  mkdir -p "$dir"; tmp=$(mktemp); chmod 600 "$tmp"; printf '%s' "$pw" > "$tmp"; pw=""; pw2=""
  f="$dir/pa-backup-${PANEL_IP//./-}-$(stamp).hpb"
  code=$(pa_req POST /backup "$f" --data-urlencode "passphrase@$tmp" --data-urlencode "include_companion=$comp")
  rm -f "$tmp"
  [[ "$code" == 200 ]] || { err "The panel answered $code: $(head -c 300 "$f" 2>/dev/null)"; rm -f "$f"; return 1; }
  chmod 600 "$f"; ok "Panel backup: $f ($(hbytes "$(stat -c %s "$f")"))"
  warn "The archive password is not stored anywhere — without it there is no restore. Do not publish the archive."
}

pa_full_restore() {
  say "Panel Assistant: restore the panel from a .hpb backup"
  pa_http_base || return 1
  local f pw hdr out code
  f=$(pick_file "$WORKDIR/pa-config" '*.hpb' "Backup file"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "No file $f"; return 1; }
  read -r -s -p "Archive password: " pw; echo
  hdr=$(mktemp); chmod 600 "$hdr"; printf 'X-Backup-Passphrase: %s\n' "$pw" > "$hdr"; pw=""; out=$(mktemp)
  code=$(pa_req POST "/restore?dry_run=1" "$out" -H "@$hdr" -H 'Content-Type: application/octet-stream' --data-binary "@$f")
  if [[ "$code" != 200 ]]; then
    err "The archive check failed ($code): $(head -c 400 "$out")"
  else
    echo "Archive: $(head -c 600 "$out")"
    if confirm_word "The restore overwrites the Panel Assistant settings on the panel (and the HA Companion login, if it is in the archive)."; then
      code=$(pa_req POST /restore "$out" -H "@$hdr" -H 'Content-Type: application/octet-stream' --data-binary "@$f")
      [[ "$code" == 200 ]] && ok "Restored: $(head -c 400 "$out")" || err "The panel answered $code: $(head -c 400 "$out")"
    fi
  fi
  rm -f "$hdr" "$out"
}

menu_haconf() {
  echo "${B}9. Home Assistant OS and Panel Assistant configuration${N}"
  echo "  Home Assistant OS — over SSH (tools/ha-config.sh), passwords never leave the server:"
  echo "  1) Download the HA and add-on configuration to the PC (and into a git repository)"
  echo "  2) Upload changes to HA (differences → copy on the server → check → roll back on error)"
  echo "  3) Undo the last upload"
  echo "  4) Set the configuration git repository${HA_GIT_DIR:+ (now: $HA_GIT_DIR)}"
  echo "  Panel Assistant on the panel — ha-paneld HTTP API, port $PA_HTTP_PORT:"
  echo "  5) Download the panel settings (JSON)"
  echo "  6) Upload settings to the panel (changes are shown first)"
  echo "  7) Roll the panel settings back to an earlier revision"
  echo "  8) Full panel backup (.hpb, encrypted)"
  echo "  9) Restore the panel from a .hpb"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) ha_cfg_pull ;;
    2) ha_cfg_restore ;;
    3) ha_cfg_undo ;;
    4) ha_cfg_git_dir && ok "Repository: $HA_GIT_DIR" ;;
    5) pa_cfg_export ;;
    6) pa_cfg_import ;;
    7) pa_cfg_revisions ;;
    8) pa_full_backup ;;
    9) pa_full_restore ;;
    *) return ;;
  esac
}

# =============================================================================
#  10. HOME ASSISTANT DASHBOARDS
# =============================================================================
DASH_DIR="$WORKDIR/dashboards"

dash_tool() { # tools/ha_dash.py, HA address and an admin token (memory only)
  DASH_PY="$SCRIPT_DIR/tools/ha_dash.py"
  [[ -f "$DASH_PY" ]] || { err "$DASH_PY is missing — download the whole repository (the tools folder next to the script)."; return 1; }
  need python3 "sudo pacman -S python" || return 1
  HA_URL=$(ask "Home Assistant address" "$HA_URL"); save_conf
  if [[ -z "$HA_TOKEN" ]]; then
    echo "A long-lived token of an ADMIN user is needed: profile → Security → Long-lived access tokens."
    echo "The panel user's token (no admin rights) will not do. The token is not written to disk."
    read -r -s -p "Token: " HA_TOKEN; echo
  fi
  [[ -n "$HA_TOKEN" ]]
}

dash_run() { # dash_run <ha_dash.py command> …
  HA_URL="$HA_URL" HA_TOKEN="$HA_TOKEN" SMT156_LANG="$SMT156_LANG" python3 -I "$DASH_PY" "$@"
  local rc=$?
  [[ $rc == 4 ]] && HA_TOKEN=""      # token rejected — ask again next time
  return $rc
}

dash_download() {
  say "Dashboards: download from Home Assistant into YAML files"
  dash_tool || return 1
  dash_run list || return 1
  local u d
  u=$(ask "Which dashboard (address from the list; all — every one)" all)
  if [[ "$u" == all ]]; then d="$DASH_DIR/$(stamp)"; dash_run get-all "$d" && ok "Folder: $d"
  else dash_run get "$u" "$DASH_DIR/$u-$(stamp).yaml"; fi
}

dash_upload() {
  say "Dashboards: upload a file into an existing dashboard"
  echo "For dashboards created in the HA interface. The current version is saved to $DASH_DIR/backup first."
  echo "A YAML-mode dashboard (configuration.yaml) is a configuration file: change it and upload it with item 9 → 2."
  dash_tool || return 1
  dash_run list || return 1
  local u f
  u=$(ask "Dashboard address (lovelace — «Overview»)" ""); [[ -n "$u" ]] || return 0
  f=$(pick_file "$DASH_DIR" '*.yaml' "File (.yaml or .json)"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "No file $f"; return 1; }
  yes_no "Replace dashboard «$u» with the contents of $f?" || return 0
  dash_run put "$u" "$f" --backup-dir "$DASH_DIR/backup"
}

dash_install() {
  say "Dashboards: install a dashboard from a file as a new one"
  echo "The dashboard is created in interface mode (you can edit it in HA later). The file is dashboard YAML or JSON,"
  echo "e.g. dashboards/panel_smt156.yaml from the configuration repository. If the address already exists, it is replaced"
  echo "(the previous version is saved to $DASH_DIR/backup)."
  dash_tool || return 1
  local f u title icon side=()
  f=$(ask "Dashboard file" "${HA_GIT_DIR:+$HA_GIT_DIR/dashboards/panel_smt156.yaml}"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "No file $f"; return 1; }
  u=$(ask "Dashboard address (lower-case latin, with a hyphen)" "dashboard-smt156")
  title=$(ask "Title" "SMT156")
  icon=$(ask "Icon" "mdi:tablet-dashboard")
  yes_no "Hide it from the HA sidebar?" && side=(--no-sidebar)
  dash_run put "$u" "$f" --create --title "$title" --icon "$icon" "${side[@]}" --backup-dir "$DASH_DIR/backup" || return 1
  open_url "${HA_URL%/}/$u"
  yes_no "Make it the panel's home screen (Panel Assistant → Home dashboard)?" && dash_set_home "$u"
  return 0
}

dash_set_home() { # dash_set_home [dashboard address] — the Panel Assistant «Home dashboard» entity
  say "Dashboards: the panel's home screen"
  dash_tool || return 1
  local rows ent val
  rows=$(dash_run pa-home) || return 1
  awk -F'\t' '{printf "  %s = %s\n", $1, $2}' <<<"$rows"
  ent=$(ask "Entity" "$(head -1 <<<"$rows" | cut -f1)")
  val=$(ask "Dashboard/view, e.g. dashboard-smt156/home" "${1:+$1/home}")
  [[ -n "$val" ]] || return 0
  dash_run set-home "$ent" "$val"
}

menu_dash() {
  echo "${B}10. Home Assistant dashboards${N}"
  echo "  1) List dashboards"
  echo "  2) Download dashboard(s) into YAML files"
  echo "  3) Upload a file into an existing dashboard"
  echo "  4) Install a dashboard from a file as a new one (e.g. the SMT156 panel dashboard)"
  echo "  5) The panel's home dashboard (Panel Assistant)"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) dash_tool && dash_run list ;;
    2) dash_download ;;
    3) dash_upload ;;
    4) dash_install ;;
    5) dash_set_home ;;
    *) return ;;
  esac
}

# =============================================================================
#  11. DAHUA DOORBELL: MELODIES AND LINPHONE
# =============================================================================
LIN_PKG=org.linphone

dahua_dir() { # doorbell project folder (dahua-vto2311-home-assistant) → DAHUA_DIR
  local d
  d=$(ask "Doorbell project folder (dahua-vto2311-home-assistant)" "${DAHUA_DIR:-$HOME/dahua-vto2311-home-assistant}")
  d="${d/#\~/$HOME}"
  [[ -d "$d/media/doorbell_sounds" || -d "$d/linphone" ]] || { err "$d has no media/doorbell_sounds and no linphone — not that project"; return 1; }
  DAHUA_DIR="$d"; save_conf
}

ring_sources() { # ring_sources <file|folder> → list of audio files (one per line)
  local s="$1"
  if [[ -d "$s" ]]; then
    find "$s" -maxdepth 1 -type f \( -iname '*.mp3' -o -iname '*.ogg' -o -iname '*.wav' -o -iname '*.m4a' \
      -o -iname '*.flac' -o -iname '*.opus' -o -iname '*.aac' \) | sort
  elif [[ -f "$s" ]]; then echo "$s"; fi
}

ring_name() { # safe file name: Cyrillic → Latin, everything else → «_» (only A-Z a-z 0-9 . _ -)
  python3 -I -c 'import re,sys
t=dict(zip("абвгдеёжзийклмнопрстуфхцчшщъыьэюя","a b v g d e e zh z i y k l m n o p r s t u f kh ts ch sh shch _ y _ e yu ya".split()))
n=sys.argv[1].rsplit("/",1)[-1]
n="".join(t.get(c.lower(),c).capitalize() if c.isupper() and c.lower() in t else t.get(c,c) for c in n)
n=re.sub(r"[^A-Za-z0-9._-]+","_",n).replace("_.",".").strip("_")
n="melody"+n if not n or n.startswith(".") else n
print(re.sub(r"_+","_",n))' "$1"
}

ring_ask_src() { # ask for a melody file or folder (default: the doorbell project's sounds)
  local def=""
  [[ -n "$DAHUA_DIR" && -d "$DAHUA_DIR/media/doorbell_sounds" ]] && def="$DAHUA_DIR/media/doorbell_sounds"
  local s; s=$(ask "Melody file or folder with melodies (mp3, ogg, wav, m4a, flac)" "$def"); echo "${s/#\~/$HOME}"
}

ring_query() { # ring_query <where> → lines «id|name|folder» from the Android media library (external storage)
  ash "content query --uri content://media/external/audio/media --projection _id:_display_name:relative_path --where \"$1\"" |
    sed -n 's/^Row: [0-9]* _id=\([0-9]*\), _display_name=\(.*\), relative_path=\(.*\)$/\1|\2|\3/p'
}

ring_scan() { # ring_scan <name> <folder> → content:// of the melody once the media library sees it
  local n="$1" dir="$2" p="/storage/emulated/0/$2/$1" try id
  for try in 0 1 2 3; do
    case $try in
      1) ash "cmd media_scanner scan-file '$p'" >/dev/null ;;
      2) ash "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file://$p'" >/dev/null ;;
      3) ash "content call --uri content://media --method scan_volume --arg external_primary" >/dev/null ;;
    esac
    for _ in 1 2 3 4; do
      id=$(ring_query "_display_name='$n' AND relative_path='$dir/'" | head -1 | cut -d'|' -f1)
      [[ -n "$id" ]] && { echo "content://media/external/audio/media/$id"; return 0; }
      (( try == 0 )) && break
      sleep 1
    done
  done
  return 1
}

ring_set_default() { # ring_set_default <ringtone|notification_sound|alarm_alert> <uri>
  ash "settings put system $1 '$2'" >/dev/null
  [[ "$(ash "settings get system $1")" == "$2" ]] && ok "Android: $1 = $2" || err "Could not write $1"
}

ring_upload() {
  say "Melody to the panel — into the Android system sound list"
  connect_panel || return 1
  local src dir kind f n uri cnt=0 last="" files
  src=$(ring_ask_src)
  files=$(ring_sources "$src"); [[ -n "$files" ]] || { err "No audio files: $src"; return 1; }
  echo "  1) Ringtones — call melodies: the Linphone ringtone, a long ring (recommended for the doorbell)"
  echo "  2) Notifications — notification sounds, a short signal"
  echo "  3) Alarms — alarms and sirens"
  case "$(ask "Folder on the panel" 1)" in
    2) dir=Notifications; kind=notification_sound ;;
    3) dir=Alarms; kind=alarm_alert ;;
    *) dir=Ringtones; kind=ringtone ;;
  esac
  ash "mkdir -p /sdcard/$dir" >/dev/null
  while IFS= read -r f; do
    n=$(ring_name "$f")
    adb -s "$SERIAL" push "$f" "/sdcard/$dir/$n" >/dev/null 2>&1 || { err "$n: copy failed"; continue; }
    if uri=$(ring_scan "$n" "$dir"); then ok "$dir/$n → $uri"; last="$uri"; cnt=$((cnt + 1))
    else warn "$dir/$n is copied but the media library does not see it yet — reboot the panel and it will appear."; fi
  done <<<"$files"
  (( cnt > 0 )) || return 0
  if (( cnt == 1 )) && yes_no "Make it the Android default sound ($kind)?"; then ring_set_default "$kind" "$last"; fi
  echo "Linphone ringtone: item 11 → 4 offers to pick a melody when it creates the config,"
  echo "or in Linphone on the panel: Settings → Calls → Ringtone."
}

ring_manage() {
  say "Melodies on the panel"
  connect_panel || return 1
  local rows i=0 id name rel mark sel act cur_r cur_n cur_a
  rows=$(ring_query "relative_path IN ('Ringtones/','Notifications/','Alarms/')")
  [[ -n "$rows" ]] || { warn "No own melodies in Ringtones / Notifications / Alarms — item 11 → 1."; return 0; }
  cur_r=$(ash "settings get system ringtone"); cur_n=$(ash "settings get system notification_sound"); cur_a=$(ash "settings get system alarm_alert")
  while IFS='|' read -r id name rel; do
    i=$((i + 1)); mark=""
    [[ "${cur_r%%\?*}" == */$id ]] && mark+=" [ringtone]"
    [[ "${cur_n%%\?*}" == */$id ]] && mark+=" [notifications]"
    [[ "${cur_a%%\?*}" == */$id ]] && mark+=" [alarm]"
    printf '  %2d) %s%s%s\n' "$i" "$rel" "$name" "$mark"
  done <<<"$rows"
  sel=$(ask "Melody number (empty — exit)" "")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= i )) || return 0
  IFS='|' read -r id name rel <<<"$(sed -n "${sel}p" <<<"$rows")"
  echo "  1) Default ringtone   2) Notification sound   3) Alarm   4) Delete from the panel"
  act=$(ask "Action" 1)
  case "$act" in
    1) ring_set_default ringtone "content://media/external/audio/media/$id" ;;
    2) ring_set_default notification_sound "content://media/external/audio/media/$id" ;;
    3) ring_set_default alarm_alert "content://media/external/audio/media/$id" ;;
    4) yes_no "Delete $rel$name?" && { ash "content delete --uri content://media/external/audio/media/$id" >/dev/null
         ash "rm -f '/sdcard/$rel$name'" >/dev/null; ok "Deleted: $rel$name"; } ;;
  esac
}

ring_pick_panel() { # pick a melody on the panel for Linphone → content:// (empty — the system one)
  local rows i=0 id name rel sel
  rows=$(ring_query "relative_path IN ('Ringtones/','Notifications/','Alarms/')")
  [[ -n "$rows" ]] || return 0
  echo "Linphone ringtone on the panel:" >&2
  echo "   0) the system ringtone" >&2
  while IFS='|' read -r id name rel; do i=$((i + 1)); printf '  %2d) %s%s\n' "$i" "$rel" "$name" >&2; done <<<"$rows"
  sel=$(ask "Number" 0)
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= i )) || return 0
  echo "content://media/external/audio/media/$(sed -n "${sel}p" <<<"$rows" | cut -d'|' -f1)"
}

ring_to_ha() {
  say "Melody in Home Assistant — for the doorbell ring (Raspberry Pi speaker) and for the panel by link"
  local src files f n www=0 names=()
  src=$(ring_ask_src)
  files=$(ring_sources "$src"); [[ -n "$files" ]] || { err "No audio files: $src"; return 1; }
  hacfg_target || return 1
  yes_no "Also put it into /config/www/doorbell_sounds (the panel plays the chime by the /local/… link)?" && www=1
  local sshc=(ssh -i "$HA_SSH_KEY" -p "$HA_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 "$HA_SSH_USER@$HA_SSH_HOST")
  while IFS= read -r f; do
    n=$(ring_name "$f")
    "${sshc[@]}" "mkdir -p /media/doorbell_sounds && cat > '/media/doorbell_sounds/$n'" < "$f" \
      && ok "/media/doorbell_sounds/$n" || { err "$n: copy failed"; continue; }
    (( www )) && "${sshc[@]}" "d=/homeassistant; [ -d \$d ] || d=/config; mkdir -p \$d/www/doorbell_sounds && cat > \$d/www/doorbell_sounds/'$n'" < "$f" \
      && ok "/config/www/doorbell_sounds/$n"
    names+=("$n")
  done <<<"$files"
  (( ${#names[@]} )) || return 1
  echo
  echo "To pick the melody on the dashboard, add it to packages/doorbell.yaml,"
  echo "to the input_select.doorbell_chime → options list (before «random»), then Developer tools → YAML → «Input selects»:"
  printf '      - %s\n' "${names[@]}"
  echo "Check: Media → My media → doorbell_sounds."
}

lin_installed() { # Linphone on the panel? if not, offer to install it from F-Droid
  ash "pm list packages $LIN_PKG" | grep -qx "package:$LIN_PKG" && return 0
  warn "Linphone ($LIN_PKG) is not installed on the panel."
  yes_no "Install it from F-Droid?" || return 1
  fdroid_install "$LIN_PKG" || return 1
  lin_perms
  warn "Open Linphone on the panel once, accept the terms and come back here."; pause
}

lin_perms() {
  say "Linphone on the panel: permissions for a call above all windows"
  connect_panel || return 1
  ash "pm list packages $LIN_PKG" | grep -qx "package:$LIN_PKG" || { err "Linphone is not installed (item 11 → 5)"; return 1; }
  local p r
  for p in RECORD_AUDIO CAMERA POST_NOTIFICATIONS BLUETOOTH_CONNECT READ_PHONE_STATE; do
    r=$(ash "pm grant $LIN_PKG android.permission.$p 2>&1")
    [[ -z "$r" ]] && ok "permission $p" || echo "  — $p: not needed by this version"
  done
  for p in SYSTEM_ALERT_WINDOW USE_FULL_SCREEN_INTENT RUN_ANY_IN_BACKGROUND; do
    r=$(ash "appops set $LIN_PKG $p allow 2>&1")
    [[ -z "$r" ]] && ok "access $p" || echo "  — $p: not in this Android version"
  done
  ash "dumpsys deviceidle whitelist +$LIN_PKG" >/dev/null && ok "no battery restrictions (deviceidle)"
  echo "The rest is manual on the panel (section 13 of the doorbell project): the «incoming calls» notification channel"
  echo "→ «Pop on screen / urgent», show on the lock screen; Do Not Disturb off."
}

lin_push() { # lin_push <xml> — into Linphone on the panel via adb reverse: the file never leaves the ADB link
  local f="$1" log pid url port rc i
  connect_panel || return 1
  lin_installed || return 1
  log=$(mktemp)
  python3 -I "$LIN_PY" serve "$f" --host 127.0.0.1 --timeout 90 > "$log" 2>/dev/null & pid=$!
  for i in $(seq 1 50); do url=$(head -1 "$log" 2>/dev/null); [[ "$url" == http* ]] && break; sleep 0.1; done
  if [[ "$url" != http* ]]; then err "Could not start serving the file"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1; fi
  port=${url##*:}; port=${port%%/*}
  if ! adb -s "$SERIAL" reverse "tcp:$port" "tcp:$port" >/dev/null 2>&1; then
    err "adb reverse failed"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1
  fi
  ash "am start -a android.intent.action.VIEW -d 'linphone-config:$url' -p $LIN_PKG" >/dev/null
  echo "Linphone on the panel is fetching the settings (up to 90 s)…"
  wait "$pid"; rc=$?
  adb -s "$SERIAL" reverse --remove "tcp:$port" >/dev/null 2>&1; rm -f "$log"
  if (( rc == 0 )); then
    ok "Linphone got the settings. In a few seconds the account should become «Connected»."
    echo "Check: call this number from the phone or press the button on the door station."
  else
    err "Linphone did not fetch the file within 90 s."
    echo "  Open Linphone on the panel (on first start accept the terms) and repeat 11 → 4."
    echo "  If Linphone reports a provisioning error: Settings → Advanced → «Remote provisioning URL» — clear it."
  fi
  return $rc
}

lin_serve_lan() { # lin_serve_lan <xml> — a one-time link on the home network (for a phone), 5 minutes
  local f="$1" ip log pid url
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  ip=$(ask "This PC's IP on the home network" "$ip"); [[ -n "$ip" ]] || return 1
  log=$(mktemp)
  python3 -I "$LIN_PY" serve "$f" --host "$ip" --timeout 300 > "$log" 2>/dev/null & pid=$!
  for _ in $(seq 1 50); do url=$(head -1 "$log" 2>/dev/null); [[ "$url" == http* ]] && break; sleep 0.1; done
  [[ "$url" == http* ]] || { err "Could not open a port on $ip"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1; }
  echo "One-time link (5 minutes, can be downloaded once):"
  echo "  ${B}$url${N}"
  if command -v qrencode >/dev/null; then qrencode -t ansiutf8 "$url"
  else echo "  (QR code in the terminal: sudo pacman -S qrencode)"; fi
  echo "In Linphone on the phone: setup assistant → «Remote provisioning» → the link or the QR code."
  local port=${url##*:}; port=${port%%/*}
  echo "If the phone cannot open the link, allow incoming connections to port $port in the PC firewall."
  wait "$pid" && ok "The phone fetched the settings." || err "Nobody fetched the file within 5 minutes."
  rm -f "$log"
}

lin_config() {
  say "Linphone: SIP account config for calls from the Dahua door station"
  LIN_PY="$SCRIPT_DIR/tools/linphone_cfg.py"
  [[ -f "$LIN_PY" ]] || { err "$LIN_PY is missing — download the whole repository (the tools folder next to the script)."; return 1; }
  need python3 "sudo pacman -S python" || return 1
  local who user name srv port pass pass2 ring="" out extra=()
  echo "  1) SMT156 panel (302)   2) Phone (301)   3) Another number (e.g. a second phone 303)"
  who=$(ask "For whom" 1)
  case "$who" in
    1) user=302; name="SMT156 panel"; extra=(--panel) ;;
    2) user=301; name="Phone" ;;
    *) user=303; name="Phone 2" ;;
  esac
  user=$(ask "SIP number (as in pjsip_custom.conf)" "$user")
  name=$(ask "Name in Linphone" "$name")
  SIP_SERVER=$(ask "SIP server address (Asterisk on Home Assistant)" "${SIP_SERVER:-$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")}")
  port=$(ask "SIP port" 5060)
  save_conf
  read -r -s -p "SIP account $user password (CHANGE_ME_… from pjsip_custom.conf; not written to disk): " pass; echo
  read -r -s -p "Again: " pass2; echo
  [[ -n "$pass" && "$pass" == "$pass2" ]] || { err "The password is empty or does not match"; return 1; }
  [[ "$who" == 1 ]] && connect_panel && ring=$(ring_pick_panel)
  out="$WORKDIR/linphone/linphone-$user.xml"; mkdir -p "$WORKDIR/linphone"; chmod 700 "$WORKDIR/linphone"
  LINPHONE_PASS="$pass" python3 -I "$LIN_PY" make "$out" --server "$SIP_SERVER" --user "$user" --name "$name" \
    --port "$port" ${ring:+--ring "$ring"} "${extra[@]}" >/dev/null || { pass=""; pass2=""; return 1; }
  pass=""; pass2=""
  ok "Linphone config: $out${ring:+ (melody $ring)}"
  warn "The file holds the SIP password — do not publish it or put it into /config/www."
  if [[ "$who" == 1 ]]; then
    yes_no "Load it into Linphone on the panel now?" && lin_push "$out"
  else
    yes_no "Send it to the phone over Wi-Fi (one-time link and QR code)?" && lin_serve_lan "$out"
  fi
  return 0
}

menu_doorbell() {
  echo "${B}11. Dahua doorbell: melodies and Linphone${N}"
  echo "  Melodies:"
  echo "  1) Upload a melody to the panel (Ringtones / Notifications / Alarms) — shown in the system sounds"
  echo "  2) Melodies on the panel: list, default sound, delete"
  echo "  3) Upload a melody to Home Assistant (doorbell ring, /media/doorbell_sounds)"
  echo "  Linphone:"
  echo "  4) Linphone config (panel 302 / phone 301) — create and load"
  echo "  5) Install Linphone on the panel (F-Droid)"
  echo "  6) Linphone permissions on the panel: above windows, notifications, microphone, battery"
  echo "  7) Doorbell project folder${DAHUA_DIR:+ (now: $DAHUA_DIR)}"
  echo "  0) Back"
  case "$(ask "Choice" 1)" in
    1) ring_upload ;;
    2) ring_manage ;;
    3) ring_to_ha ;;
    4) lin_config ;;
    5) connect_panel && { fdroid_install "$LIN_PKG" && lin_perms
         echo "Open Linphone on the panel once and accept the terms, then 11 → 4."; } ;;
    6) lin_perms ;;
    7) dahua_dir && ok "Project: $DAHUA_DIR" ;;
    *) return ;;
  esac
}

main_menu() {
  load_conf
  while true; do
    echo
    echo "${B}SMT156 service v$VERSION${N}   connection: ${SERIAL:-none}${LINK:+ ($LINK)}   folder: $WORKDIR"
    echo "  1) Backup (Ethernet/Wi-Fi network or USB)"
    echo "  2) Panel Assistant rollback"
    echo "  3) Flash a new version + install Panel Assistant"
    echo "  4) SMT156 diagnostics"
    echo "  5) Device README"
    echo "  6) Zigbee → Home Assistant (ZHA or MQTT)"
    echo "  7) Relay / IO / IR bridge → Home Assistant (panel_bridge)"
    echo "  8) APK installation (files from the PC, F-Droid), app removal"
    echo "  9) HAOS and Panel Assistant configuration: download / upload"
    echo " 10) Home Assistant dashboards: download / upload / install"
    echo " 11) Dahua doorbell: melodies and Linphone on the panel"
    echo "  c) Change connection      q) Quit"
    local c; read -r -p "Choice: " c || { echo; exit 0; }   # Ctrl+D — quit
    case "$c" in
      1) menu_backup ;; 2) menu_rollback ;; 3) menu_flash ;; 4) menu_diag ;; 5) menu_readme ;; 6) menu_zigbee ;; 7) menu_bridge ;; 8) menu_apk ;; 9) menu_haconf ;; 10) menu_dash ;; 11) menu_doorbell ;;
      c|C) SERIAL=""; LINK=""; ROOT=""; connect_panel ;;
      q|Q|0) exit 0 ;;
      *) warn "Unknown item" ;;
    esac
  done
}

case "${1:-}" in
  backup)   load_conf; menu_backup ;;
  rollback) load_conf; menu_rollback ;;
  flash)    load_conf; menu_flash ;;
  diag)     load_conf; diagnostics ;;
  zigbee)   load_conf; zigbee_info ;;
  zha)      load_conf; menu_zigbee ;;
  bridge)   load_conf; menu_bridge ;;
  apk)      load_conf; shift; if (($#)); then connect_panel && { APK_FLAGS=(-r); for f in "$@"; do apk_install_one "$f"; done; }; else menu_apk; fi ;;
  readme)   load_conf; menu_readme ;;
  haconf)   load_conf; menu_haconf ;;
  dash)     load_conf; menu_dash ;;
  doorbell) load_conf; menu_doorbell ;;
  -h|--help) awk 'NR>1 && /^set -uo/ {exit} NR>1' "$0" | sed 's/^# \{0,1\}//' ;;
  *)        main_menu ;;
esac
