#!/usr/bin/env bash
# zigbee-fw.sh — what firmware runs on the SMT156 Zigbee module (Silicon Labs EFR32MG21) and how to move it
# to EmberZNet 7.4.x+ for Zigbee2MQTT (adapter: ember). Works over the panel's TCP bridge (port 6638),
# which smt156.sh sets up in menu 6. Standalone: needs only bash, python3 and the pipx tools below.
#
#   zigbee-fw.sh [--host IP] [--port 6638] [--dir FOLDER] <command>
#     info              firmware: EmberZNet version, EZSP protocol, EUI64, bootloader/app type
#     backup            Zigbee network backup (open coordinator backup JSON — holds the network KEY)
#     check FILE.gbl    is this firmware image suitable (type, flow control, speed, version, board)?
#     flash FILE.gbl    write it through the Gecko bootloader (backup first, confirmation YES)
#     restore FILE.json put the network from a backup back into the module (after a flash)
#     z2m [FILE.json]   Zigbee2MQTT settings (ember over TCP) with the network from a backup
#
#   Tools (Arch): sudo pacman -S python-pipx && pipx install universal-silabs-flasher zigpy-cli bellows
#   Language: SMT156_LANG=ru|en (default from $LANG).
set -uo pipefail

HOST="${ZB_HOST:-}" PORT=6638 DIR="${HOME}/smt156/zigbee"
L=en; [[ "${SMT156_LANG:-${LANG:-}}" == ru* ]] && L=ru
t() { if [[ $L == ru ]]; then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi; }
B=$'\e[1m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' N=$'\e[0m'; [[ -t 1 ]] || { B=; G=; Y=; R=; N=; }
say()  { echo; echo "${B}==> $*${N}"; }
ok()   { echo "${G}[OK]${N} $*"; }
warn() { echo "${Y}[!]${N} $*"; }
err()  { echo "${R}[x]${N} $*" >&2; }
ask()  { local a; read -r -p "$1${2:+ [$2]}: " a; echo "${a:-${2:-}}"; }
yes_no() { local a; read -r -p "$1 [y/N]: " a; [[ "$a" == [yYдД]* ]]; }
confirm_word() { local a; echo "$1"; read -r -p "$(t 'Введите YES для продолжения: ' 'Type YES to continue: ')" a; [[ "$a" == YES ]]; }
stamp() { date +%Y%m%d-%H%M%S; }

# Python 3.14+ no longer creates an event loop by itself; older zigpy/bellows/flasher builds expect one.
pyloop() { # pyloop <pipx command> <args…>
  local bin py; bin=$(command -v "$1") || { err "$1: $(t 'не установлен' 'not installed') — pipx install $1"; return 127; }; shift
  py="$(dirname "$(readlink -f "$bin")")/python"
  [[ -x "$py" ]] || py=$(head -1 "$bin" | sed -n 's/^#! *\([^ ]*python[^ ]*\).*/\1/p')
  [[ -n "$py" && -x "$py" ]] || { "$bin" "$@"; return; }
  "$py" -c 'import asyncio, runpy, sys
asyncio.set_event_loop(asyncio.new_event_loop())
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$bin" "$@"
}

need_tool() { command -v "$1" >/dev/null 2>&1 && return 0; err "$(t "Нужен $1:" "$1 is needed:") pipx install $2"; return 1; }

target() { # host of the panel; the TCP bridge must answer
  if [[ -z "$HOST" && -f "$HOME/smt156/smt156.conf" ]]; then
    HOST=$(sed -n 's/^PANEL_IP="\(.*\)"$/\1/p' "$HOME/smt156/smt156.conf" | head -1)
  fi
  [[ -n "${HOST_SET:-}" ]] || HOST=$(ask "$(t 'IP панели' 'Panel IP')" "$HOST")
  [[ -n "$HOST" ]] || return 1; HOST_SET=1
  DEV="socket://$HOST:$PORT"
  if ! timeout 4 bash -c "</dev/tcp/$HOST/$PORT" 2>/dev/null; then
    err "$(t "Порт $HOST:$PORT не отвечает. Включите мост Zigbee: smt156.sh → меню 6 (режим ZHA / TCP-мост)." \
             "Port $HOST:$PORT does not answer. Turn on the Zigbee bridge: smt156.sh → menu 6 (ZHA / TCP bridge mode).")"
    return 1
  fi
  mkdir -p "$DIR"; chmod 700 "$DIR"
}

only_client() { # the bridge serves one client: ZHA / Zigbee2MQTT must let go of the port
  warn "$(t "К мосту может быть подключён только один клиент. Отключите сейчас ZHA (Настройки → Устройства и службы →
    Zigbee Home Automation → ⋮ → Отключить) или остановите Zigbee2MQTT." \
           "The bridge serves one client only. Disable ZHA now (Settings → Devices & services → Zigbee Home
    Automation → ⋮ → Disable) or stop Zigbee2MQTT.")"
  yes_no "$(t 'ZHA / Zigbee2MQTT отключены?' 'ZHA / Zigbee2MQTT disabled?')"
}

usf_global() { # global flasher options for the installed version
  local h; h=$(universal-silabs-flasher --help 2>&1)
  echo --device; echo "$DEV"
  grep -q -- '--bootloader-baudrate' <<<"$h" && { echo --bootloader-baudrate; echo 115200; }
  return 0   # the application baud rate defaults to 115200 in every version
}

ezsp_for() { # EmberZNet version → EZSP protocol version
  case "$1" in
    6.7*|6.8*|6.9*|6.10*) echo 8 ;; 7.0*) echo 9 ;; 7.1*) echo 10 ;; 7.2*) echo 11 ;; 7.3*) echo 12 ;;
    7.4*) echo 13 ;; 8.0*) echo 16 ;; 8.1*) echo 17 ;; 8.2*) echo 18 ;; *) echo "?" ;;
  esac
}

ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

# ---------------------------------------------------------------------------------------------- info
cmd_info() {
  need_tool universal-silabs-flasher universal-silabs-flasher || return 1
  target || return 1
  only_client || return 1
  local out="$DIR/probe-$(stamp).txt" g ver app
  mapfile -t g < <(usf_global)
  say "$(t 'Опрос модуля (universal-silabs-flasher probe)' 'Probing the module (universal-silabs-flasher probe)')"
  pyloop universal-silabs-flasher "${g[@]}" probe 2>&1 | tee "$out" | grep -iE 'detected|version|bootloader|ezsp|error' | tail -8
  ver=$(grep -oE "version '?[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?( build [0-9]+)?" "$out" | head -1 | sed "s/version '\?//")
  app=$(grep -oE 'ApplicationType\.[A-Z_]+' "$out" | tail -1); app=${app#ApplicationType.}
  if command -v bellows >/dev/null 2>&1; then
    say "$(t 'Подробности стека (bellows info)' 'Stack details (bellows info)')"
    pyloop bellows -d "$DEV" -b 115200 info 2>&1 | grep -viE 'network key|key:' | tail -25 | tee -a "$out"
  fi
  echo
  if [[ -n "$ver" ]]; then
    local e; e=$(ezsp_for "$ver")
    echo "${B}$(t 'Прошивка модуля' 'Module firmware'):${N} ${app:-EZSP} — EmberZNet $ver (EZSP v$e)"
    t "  Это версия ПРОШИВКИ (стека Silicon Labs EmberZNet). «Zigbee 3.0», что называет поставщик, — версия
  стандарта Zigbee, а не прошивки: чип EFR32MG21 с прошивкой 6.10.3 тоже «Zigbee 3.0»." \
      "  This is the FIRMWARE version (Silicon Labs EmberZNet stack). «Zigbee 3.0» from the supplier is the
  Zigbee standard version, not the firmware: an EFR32MG21 running 6.10.3 is «Zigbee 3.0» too."
    if ver_ge "${ver%% *}" 7.4; then ok "$(t 'Zigbee2MQTT (adapter: ember) с этой прошивкой работает.' 'Zigbee2MQTT (adapter: ember) works with this firmware.')"
    else
      warn "$(t "Zigbee2MQTT ember требует EmberZNet 7.4.x (EZSP 13) и новее. С $ver работают ZHA и устаревший
    адаптер Zigbee2MQTT «ezsp»; для ember нужно обновление (команды check / flash)." \
                "Zigbee2MQTT ember needs EmberZNet 7.4.x (EZSP 13) or newer. $ver works with ZHA and the deprecated
    Zigbee2MQTT «ezsp» adapter; ember needs an update (commands check / flash).")"
    fi
  else
    warn "$(t "Версию определить не удалось — смотрите $out" "Could not read the version — see $out")"
  fi
  echo "$(t 'Отчёт' 'Report'): $out"
}

# ---------------------------------------------------------------------------------------------- backup
zigpy_radio() { # zigpy_radio <command> <args…> — zigpy-cli with the module's serial settings
  local h flow=(); h=$(zigpy radio --help 2>&1)
  grep -q -- '--flow-control' <<<"$h" && flow=(--flow-control software)
  pyloop zigpy radio --baudrate 115200 "${flow[@]}" ezsp "$DEV" "$@"
}

cmd_backup() {
  need_tool zigpy zigpy-cli || return 1
  target || return 1
  only_client || return 1
  local f="$DIR/zigbee-network-backup-$(stamp).json"
  say "$(t 'Резервная копия сети Zigbee' 'Zigbee network backup')"
  zigpy_radio backup "$f" || { err "$(t 'Копия не сделана' 'Backup failed')"; rm -f "$f"; return 1; }
  if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["network_key"]["key"]' "$f" 2>/dev/null; then
    chmod 600 "$f"
    ok "$(t 'Копия' 'Backup'): $f"
    warn "$(t 'В файле ключ сети Zigbee — не публикуйте и не отправляйте его.' 'The file holds the Zigbee network key — never publish or send it.')"
  else
    err "$(t "Файл не похож на копию сети: $(head -c 200 "$f")" "Not a network backup: $(head -c 200 "$f")")"; rm -f "$f"; return 1
  fi
}

latest_backup() { ls -1t "$DIR"/zigbee-network-backup-*.json 2>/dev/null | head -1; }

# ---------------------------------------------------------------------------------------------- check
cmd_check() { # check FILE.gbl → 0 suitable, 1 refused, 2 risky
  local f="${1:-}"; [[ -f "$f" ]] || { err "$(t 'Нет файла' 'No file'): $f"; return 1; }
  [[ "$f" == *.gbl ]] || { err "$(t 'Нужен образ .gbl для загрузчика Gecko' 'A .gbl image for the Gecko bootloader is needed')"; return 1; }
  need_tool universal-silabs-flasher universal-silabs-flasher || return 1
  local meta type baud ver name rc=0
  meta=$(pyloop universal-silabs-flasher dump-gbl-metadata --firmware "$f" 2>&1)
  name=$(basename "$f")
  type=$(grep -oE 'ncp-uart-(hw|sw)|rcp-uart-802154|ot-rcp|zigbee[-_]router|NCP_UART_(HW|SW)|RCP_UART_802154|OT_RCP' <<<"$meta $name" | head -1 | tr 'A-Z_' 'a-z-')
  baud=$(grep -oE "baudrate['\"]?[=:] *[0-9]+" <<<"$meta" | grep -oE '[0-9]+$' | head -1)
  [[ -z "$baud" ]] && baud=$(grep -oE '(57600|115200|230400|460800|921600)' <<<"$name" | head -1)
  ver=$(grep -oE "ezsp_version['\"]?[=:] *'?[0-9.]+" <<<"$meta" | grep -oE '[0-9][0-9.]+' | head -1)
  [[ -z "$ver" ]] && ver=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' <<<"$name" | head -1)
  say "$name"
  echo "  $(t 'тип' 'type'): ${type:-?}, $(t 'скорость' 'speed'): ${baud:-?}, EmberZNet: ${ver:-?}"
  case "$type" in
    ncp-uart-sw) ok "$(t 'Zigbee NCP, программное управление потоком (XON/XOFF) — как сейчас у модуля' 'Zigbee NCP, software flow control (XON/XOFF) — as the module uses now')" ;;
    ncp-uart-hw) rc=2; warn "$(t "Аппаратное управление потоком (RTS/CTS). У модуля панели работает XON/XOFF — линии RTS/CTS,
    скорее всего, не разведены, и с такой прошивкой модуль замолчит (вернуть — только программатором SWD)." \
      "Hardware flow control (RTS/CTS). The panel's module runs XON/XOFF — RTS/CTS are most likely not wired,
    and with this image the module goes silent (recovery only with an SWD programmer).")" ;;
    *) rc=1; err "$(t 'Это не прошивка Zigbee-координатора (NCP) — для ZHA/Zigbee2MQTT не подходит.' 'Not a Zigbee coordinator (NCP) image — not for ZHA/Zigbee2MQTT.')" ;;
  esac
  [[ -n "$baud" && "$baud" != 115200 ]] && { rc=$(( rc > 2 ? rc : 2 )); warn "$(t "Скорость $baud: мост панели работает на 115200 (менять — smt156.sh меню 6)." "Speed $baud: the panel bridge runs at 115200 (change it in smt156.sh menu 6).")"; }
  if [[ -n "$ver" ]] && ! ver_ge "$ver" 7.4; then rc=$(( rc > 2 ? rc : 2 )); warn "$(t "EmberZNet $ver — для Zigbee2MQTT ember нужно 7.4+." "EmberZNet $ver — Zigbee2MQTT ember needs 7.4+.")"; fi
  if grep -qiE 'zbdongle|sonoff|skyconnect|zbt|yellow|slzb|zb-gw|ihost|tube|smlight|mgm24|mg24|xzg|elelabs' <<<"$name"; then
    rc=2; warn "$(t "Образ собран для ДРУГОГО устройства. Одного чипа EFR32MG21 мало: важны выводы UART (TX/RX),
    управление потоком, кварц и усилитель. При несовпадении модуль перестанет отвечать — восстановление только через SWD.
    Нужна сборка именно для модуля панели: у поставщика или своя (см. README, раздел про Zigbee2MQTT)." \
      "The image is built for ANOTHER device. The same EFR32MG21 chip is not enough: UART pins (TX/RX), flow control,
    crystal and amplifier matter. On a mismatch the module stops answering — recovery only through SWD.
    You need a build for the panel's own module: from the supplier or your own (see README, Zigbee2MQTT section).")"
  fi
  echo "$meta" | grep -iE "metadata|sdk|ezsp|fw_type|baud" | head -6 | sed 's/^/    /'
  return $rc
}

# ---------------------------------------------------------------------------------------------- flash
cmd_flash() {
  local f="${1:-}"
  cmd_check "$f"; local rc=$?
  (( rc == 1 )) && return 1
  if (( rc == 2 )); then
    yes_no "$(t 'Есть предупреждения. Вы точно знаете, что образ собран для модуля этой панели?' 'There are warnings. Are you sure the image is built for this panel module?')" || return 1
  fi
  target || return 1
  only_client || return 1
  local bk; bk=$(latest_backup)
  if [[ -z "$bk" || $(( $(date +%s) - $(stat -c %Y "$bk") )) -gt 3600 ]]; then
    say "$(t 'Сначала — свежая копия сети' 'A fresh network backup first')"
    cmd_backup_noprompt || { err "$(t 'Без копии сети не прошиваю.' 'Not flashing without a network backup.')"; return 1; }
    bk=$(latest_backup)
  fi
  echo "$(t 'Копия сети' 'Network backup'): $bk"
  t "  Если запись прервётся, загрузчик Gecko останется, и прошивку можно повторить. Опасна не прерванная,
  а записанная НЕПОДХОДЯЩАЯ прошивка. Не выключайте панель и сеть во время записи (около минуты)." \
    "  If writing is interrupted the Gecko bootloader stays and the flash can be repeated. The danger is not an
  interrupted flash but a WRONG image written in full. Keep the panel and network up while writing (about a minute)."
  confirm_word "$(t "Записать $(basename "$f") в Zigbee-модуль панели $HOST?" "Write $(basename "$f") to the Zigbee module of panel $HOST?")" || return 1
  local g log="$DIR/flash-$(stamp).log"
  mapfile -t g < <(usf_global)
  pyloop universal-silabs-flasher "${g[@]}" flash --firmware "$f" 2>&1 | tee "$log"
  if (( PIPESTATUS[0] != 0 )); then
    err "$(t "Ошибка прошивки (лог: $log). Если модуль остался в загрузчике — повторите flash." "Flash failed (log: $log). If the module stayed in the bootloader — run flash again.")"
    return 1
  fi
  ok "$(t 'Записано. Проверяю версию…' 'Written. Checking the version…')"
  sleep 5
  mapfile -t g < <(usf_global)
  pyloop universal-silabs-flasher "${g[@]}" probe 2>&1 | grep -iE 'detected|version' | tail -3
  t "Дальше: если сеть пропала (ZHA/Zigbee2MQTT не видят устройства) — zigbee-fw.sh restore $bk
Для Zigbee2MQTT: zigbee-fw.sh z2m $bk" \
    "Next: if the network is gone (ZHA/Zigbee2MQTT see no devices) — zigbee-fw.sh restore $bk
For Zigbee2MQTT: zigbee-fw.sh z2m $bk"
}

cmd_backup_noprompt() { # backup inside flash: target and the client check are already done
  need_tool zigpy zigpy-cli || return 1
  local f="$DIR/zigbee-network-backup-$(stamp).json"
  zigpy_radio backup "$f" && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["network_key"]["key"]' "$f" 2>/dev/null \
    && { chmod 600 "$f"; ok "$(t 'Копия' 'Backup'): $f"; } || { rm -f "$f"; return 1; }
}

# ---------------------------------------------------------------------------------------------- restore
cmd_restore() {
  local f="${1:-$(latest_backup)}"
  [[ -f "$f" ]] || { err "$(t 'Нет файла копии' 'No backup file'): $f"; return 1; }
  need_tool zigpy zigpy-cli || return 1
  target || return 1
  only_client || return 1
  python3 -I - "$f" <<'PY' || return 1
import json, sys
d = json.load(open(sys.argv[1]))
print(f"  channel {d['channel']}, PAN 0x{d['pan_id']}, extended PAN {d['extended_pan_id']}, "
      f"coordinator {d['coordinator_ieee']}, devices {len(d.get('devices', []))}")
PY
  confirm_word "$(t 'Записать эту сеть в модуль (текущие настройки сети в модуле будут заменены)?' 'Write this network into the module (the module network settings are replaced)?')" || return 1
  zigpy_radio restore "$f" && ok "$(t 'Сеть восстановлена.' 'Network restored.')"
}

# ---------------------------------------------------------------------------------------------- z2m
cmd_z2m() {
  local f="${1:-$(latest_backup)}" out
  [[ -f "$f" ]] || { err "$(t 'Нужна копия сети (команда backup)' 'A network backup is needed (command backup)')"; return 1; }
  [[ -n "$HOST" ]] || HOST=$(ask "$(t 'IP панели' 'Panel IP')" "$(sed -n 's/^PANEL_IP="\(.*\)"$/\1/p' "$HOME/smt156/smt156.conf" 2>/dev/null | head -1)")
  mkdir -p "$DIR"; out="$DIR/zigbee2mqtt-smt156-$(stamp).yaml"
  ( umask 077; python3 -I - "$f" "$HOST" "$PORT" > "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
host, port = sys.argv[2], sys.argv[3]
# Open coordinator backup: plain hex in the order zigbee-herdsman also writes (Z2M array = these bytes).
# The colon form «aa:bb:…» (ZHA network_info display) is the reverse order.
epid = d["extended_pan_id"]
ext = list(bytes.fromhex(epid.replace(":", "")))
if ":" in epid:
    ext.reverse()
key = list(bytes.fromhex(d["network_key"]["key"].replace(":", "")))
pan = int(d["pan_id"], 16)
print("# Zigbee2MQTT for the SMT156 Zigbee module over the panel's TCP bridge (smt156.sh menu 6).")
print("# Network values come from the backup: same network, devices stay joined. Holds the network KEY — keep private.")
print("serial:")
print(f"  port: tcp://{host}:{port}")
print("  adapter: ember          # needs EmberZNet 7.4.x+ on the module; with 6.10.x only the deprecated «ezsp»")
print("  baudrate: 115200")
print("  rtscts: false           # the module uses software flow control (XON/XOFF)")
print("advanced:")
print(f"  channel: {d['channel']}")
print(f"  pan_id: {pan}           # 0x{d['pan_id']}")
print(f"  ext_pan_id: {ext}")
print(f"  network_key: {key}")
PY
  ) || { err "$(t 'Не удалось прочитать копию' 'Could not read the backup')"; rm -f "$out"; return 1; }
  ok "$(t 'Настройки Zigbee2MQTT' 'Zigbee2MQTT settings'): $out"
  t "Как перейти с ZHA на Zigbee2MQTT с этим модулем:
  1. Прошивка модуля — EmberZNet 7.4.x+ (команда info). С 6.10.3 ember не запустится.
  2. В HA удалите (или отключите) интеграцию ZHA — порт должен быть свободен.
  3. Установите приложение Zigbee2MQTT, в его настройки перенесите блоки serial и advanced из файла выше
     (в интерфейсе приложения: «Настройки» → serial / advanced) и запустите.
  4. Сеть та же (ключ, PAN, канал), поэтому устройства остаются в сети; Zigbee2MQTT добавит их по мере выхода
     на связь. Устройства с питанием от сети — выключите и включите; датчики на батарейках — нажмите кнопку.
     Если устройство так и не появилось — сопрягите его заново.
  5. При первом запуске смотрите журнал Zigbee2MQTT: если там «does not match» / «forming new network» —
     сразу остановите его и верните сеть: zigbee-fw.sh restore <копия>.
  6. Файл содержит ключ сети: после переноса удалите его или храните в надёжном месте." \
    "Moving from ZHA to Zigbee2MQTT with this module:
  1. Module firmware — EmberZNet 7.4.x+ (command info). With 6.10.3 ember does not start.
  2. In HA delete (or disable) the ZHA integration — the port must be free.
  3. Install the Zigbee2MQTT app, copy the serial and advanced blocks from the file above into its settings
     (in the app UI: «Configuration» → serial / advanced) and start it.
  4. The network is the same (key, PAN, channel), so devices stay joined; Zigbee2MQTT adds them as they talk.
     Mains devices — power cycle them; battery sensors — press their button.
     If a device never shows up — pair it again.
  5. On the first start watch the Zigbee2MQTT log: if it says «does not match» / «forming new network» —
     stop it at once and put the network back: zigbee-fw.sh restore <backup>.
  6. The file holds the network key: delete it after the move or keep it somewhere safe."
}

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

ARGS=()
while (($#)); do
  case "$1" in
    --host) HOST="$2"; HOST_SET=1; shift ;;
    --port) PORT="$2"; shift ;;
    --dir) DIR="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
case "${1:-}" in
  info) cmd_info ;;
  backup) cmd_backup ;;
  check) cmd_check "${2:-}" ;;
  flash) cmd_flash "${2:-}" ;;
  restore) cmd_restore "${2:-}" ;;
  z2m) cmd_z2m "${2:-}" ;;
  *) usage; exit 2 ;;
esac
