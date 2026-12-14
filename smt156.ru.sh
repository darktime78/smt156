#!/usr/bin/env bash
# =============================================================================
#  smt156.sh — сервисный скрипт для настенной панели ELC SMT156 (RK3566, rk3566_t)
#  Arch Linux. Подключение панели: Ethernet / Wi-Fi (ADB по сети) или USB.
#
#   1) Бэкап               — по сети или USB (ADB + root) либо USB в режиме Loader
#   2) Откат Panel Assistant — удалить PA, вернуть заводской лаунчер, восстановить разделы
#   3) Прошивка + установка Panel Assistant
#   4) Диагностика SMT156   — сбор всего, что нужно для дальнейшей настройки (./smt156.sh zigbee — шлюз Zigbee)
#   5) README по устройству
#   6) Zigbee → Home Assistant — мост EFR32 для ZHA (EZSP по TCP), режим MQTT, прошивка модуля
#   7) Мост реле/IO/ИК → Home Assistant — panel_bridge в Termux на панели (MQTT)
#   8) Установка APK — файлы с ПК (.apk/.apks/.xapk/.apkm, папка), F-Droid; удаление  (./smt156.sh apk файл.apk …)
#   9) Конфигурация HAOS (SSH, без паролей) и Panel Assistant (настройки панели): скачать / загрузить / откатить
#  10) Дашборды Home Assistant: скачать, загрузить, установить новый, домашний дашборд панели
#  11) Домофон Dahua: мелодии на панель (системные звуки) и в HA, конфиг Linphone и его загрузка на панель
#
#  Зависимости:  sudo pacman -S --needed android-tools android-udev gptfdisk zstd pv mosquitto curl python-pipx
#                pipx install universal-silabs-flasher  (прошивка Zigbee-модуля, меню 6)
#                yay -S rkdeveloptool-git           (бэкап/прошивка в режиме Loader)
#                sudo pacman -S --needed openssh git python-yaml  (меню 9 и 10)
#  Рабочая папка: $SMT156_DIR (по умолчанию ~/smt156)
#  Язык: ./smt156.ru.sh --lang en  или  SMT156_LANG=en — английская версия (smt156.sh)
# =============================================================================
set -uo pipefail

VERSION="3.13"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# --- язык интерфейса: --lang ru|en, SMT156_LANG или локаль системы ($LANG)
THIS_LANG=ru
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
SERIAL=""          # серийный номер adb (USB) или ip:port (сеть)
LINK=""            # usb | net
ROOT=""            # adbroot | su0 | suc | none
PANEL_IP=""
HA_URL="http://homeassistant.local:8123"
HA_SSH_HOST=""; HA_SSH_PORT=22; HA_SSH_USER=root; HA_SSH_KEY="$HOME/.ssh/haos_ed25519"   # SSH Home Assistant (меню 9)
HA_GIT_DIR=""      # git-репозиторий с конфигурацией HA (меню 9)
DAHUA_DIR=""; SIP_SERVER=""   # проект домофона и SIP-сервер Asterisk (меню 11)
PA_PATTERN='paneld|panelassistant|panel_assistant|panel\.assistant'
REMOVED=" "        # пакеты, удалённые в этом сеансе (не предлагать переустановку)
mkdir -p "$WORKDIR"

# ---------------------------------------------------------------- оформление
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; C=$'\e[36m'; N=$'\e[0m'
else B=""; G=""; Y=""; R=""; C=""; N=""; fi
say()  { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
ok()   { printf '%s[OK]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[!]%s  %s\n' "$Y" "$N" "$*"; }
err()  { printf '%s[x]%s  %s\n' "$R" "$N" "$*" >&2; }
pause(){ read -r -p "Нажмите Enter, чтобы продолжить… " _; }
ask()  { local p="$1" d="${2:-}" a; read -r -p "$p${d:+ [$d]}: " a; printf '%s' "${a:-$d}"; }
yes_no(){ local a; read -r -p "$1 [y/N] " a; [[ "${a,,}" == y* || "${a,,}" == д* ]]; }
confirm_word(){ local a; warn "$1"; read -r -p "Для подтверждения введите ${B}YES${N}: " a; [[ "$a" == "YES" ]]; }
have() { command -v "$1" >/dev/null 2>&1; }
stamp(){ date +%Y%m%d-%H%M%S; }

need() { # need <команда> <пакет/подсказка>
  have "$1" && return 0
  err "Не найдено: $1. Установите: $2"; return 1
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

# ------------------------------------------------------------- подключение ADB
a()   { adb -s "$SERIAL" "$@"; }
ash() { adb -s "$SERIAL" shell "$@" 2>/dev/null | tr -d '\r'; }

adb_alive() { [[ -n "$SERIAL" ]] && [[ "$(timeout 10 adb -s "$SERIAL" get-state 2>/dev/null)" == "device" ]]; }

connect_usb() {
  local wait=90
  if rk_present; then   # панель в Loader/MaskROM: ADB там не работает, инструкция про отладку не нужна
    warn "Панель сейчас в режиме Loader/MaskROM (${B}$(rk_usb | sed 's/.*ID //')${N}) — ADB в этом режиме не работает."
    if yes_no "Перезагрузить панель в Android (rkdeveloptool rd), чтобы подключиться по ADB?"; then
      rk rd >/dev/null 2>&1 || sudo rkdeveloptool rd >/dev/null 2>&1
      say "Жду загрузки Android и ADB по USB (до 3 минут)"; wait=180
    else
      echo "  Бэкап в этом режиме: меню 1 → 2. Вернуть панель в Android: sudo rkdeveloptool rd или выключить питание."
      return 1
    fi
  else
    say "Подключение по USB"
    echo "На панели: Настройки → О планшете → 7× «Номер сборки» → Для разработчиков → «Отладка по USB»."
    echo "Подключите кабель USB-C с передачей данных и подтвердите ключ на экране панели."
  fi
  adb start-server >/dev/null 2>&1
  if ! timeout "$wait" adb wait-for-usb-device 2>/dev/null; then
    err "Панель не появилась по USB за $wait с (проверьте кабель, режим USB «Device», отладку)."; return 1
  fi
  SERIAL=$(adb devices | awk 'NR>1 && $2=="device" && $1 !~ /:/ {print $1; exit}')
  [[ -n "$SERIAL" ]] || { err "Устройство не авторизовано — подтвердите отладку на экране панели."; return 1; }
  LINK=usb; ok "USB: $SERIAL"
  local ip; ip=$(panel_ip)
  if [[ -n "$ip" ]]; then
    PANEL_IP="$ip"; save_conf
    if yes_no "Включить ADB по сети ($ip:$ADB_PORT), чтобы дальше работать без кабеля?"; then
      enable_net_adb
    fi
  fi
  return 0
}

connect_net() {
  local ip; ip=$(ask "IP-адрес панели" "$PANEL_IP")
  [[ -n "$ip" ]] || { err "IP не указан"; return 1; }
  if ! ping -c1 -W2 "$ip" >/dev/null 2>&1; then warn "$ip не отвечает на ping (может быть нормой) — пробую ADB…"; fi
  adb start-server >/dev/null 2>&1
  if adb connect "$ip:$ADB_PORT" 2>&1 | grep -qE "connected to|already connected"; then
    sleep 1; SERIAL="$ip:$ADB_PORT"
    if adb_alive; then LINK=net; PANEL_IP="$ip"; save_conf; ok "Сеть: $SERIAL"; return 0; fi
    warn "Подключено, но устройство не авторизовано — подтвердите отладку на экране панели."
    sleep 8; adb_alive && { LINK=net; PANEL_IP="$ip"; save_conf; ok "Сеть: $SERIAL"; return 0; }
  fi
  err "ADB по сети на $ip:$ADB_PORT недоступен."
  rk_present && warn "Панель подключена по USB в режиме Loader/MaskROM — поэтому ADB недоступен. Бэкап в этом режиме: меню 1 → 2."
  echo "    После перезагрузки панели сетевой ADB выключается. Его включают один раз по USB."
  return 1
}

connect_panel() { # connect_panel [usb]  — гарантирует живое ADB-подключение
  adb_alive && [[ "${1:-}" != usb || "$LINK" == usb ]] && return 0
  need adb "sudo pacman -S android-tools android-udev" || return 1
  if [[ "${1:-}" == usb ]]; then connect_usb; return; fi
  echo "Как подключена панель?"
  echo "  1) По сети — Ethernet/PoE или Wi-Fi (нужен включённый ADB по сети)"
  echo "  2) По USB"
  local c; c=$(ask "Выбор" "$([[ -n "$PANEL_IP" ]] && echo 1 || echo 2)")
  case "$c" in
    1) connect_net || { yes_no "Подключиться по USB вместо сети?" && connect_usb; } ;;
    *) connect_usb ;;
  esac
}

panel_ip() {
  ash ip -4 -o addr show | awk '$2 ~ /^(eth|wlan)/ {split($4,x,"/"); print x[1]; exit}'
}

enable_net_adb() {
  local ip; ip=$(panel_ip)
  [[ -n "$ip" ]] || { err "У панели нет IP-адреса (подключите Ethernet или Wi-Fi)."; return 1; }
  a tcpip "$ADB_PORT" >/dev/null 2>&1; sleep 3
  if adb connect "$ip:$ADB_PORT" 2>&1 | grep -qE "connected"; then
    PANEL_IP="$ip"; save_conf; ok "ADB по сети: $ip:$ADB_PORT (выключится после перезагрузки панели)"
  else warn "Не удалось подключиться к $ip:$ADB_PORT"; fi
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
    none) warn "Root недоступен: полный бэкап по сети невозможен (используйте режим Loader по USB)." ;;
    *)    ok "Root: $ROOT" ;;
  esac
}
# выполнить команду под root и вернуть текст
rsh() {
  local b; b=$(printf '%s' "$1" | base64 -w0)
  case "$ROOT" in
    adbroot) ash "$1" ;;
    su0)     ash "echo $b | base64 -d | su 0 sh" ;;
    suc)     ash "echo $b | base64 -d | su -c sh" ;;
    *)       return 1 ;;
  esac
}
# выполнить команду под root и отдать сырые байты (для dd)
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
RK_SUDO=""          # "sudo", если нет прав на USB-устройство Rockchip
rk() { if [[ -n "$RK_SUDO" ]]; then sudo rkdeveloptool "$@"; else rkdeveloptool "$@"; fi; }
rk_check() {
  need rkdeveloptool "yay -S rkdeveloptool-git" || return 1
  if ! grep -q "ReadLBA" <<<"$(rkdeveloptool -h 2>&1)"; then
    err "Установлен rkdeveloptool с длинными командами (pine64). Нужен rkdeveloptool-git (AUR)."; return 1
  fi
}
rk_usb() { # строка lsusb устройства Rockchip в режиме Loader/MaskROM (rockusb) или пусто
  # PID rockusb оканчиваются буквой: 350a (RK3566/RK3568), 350b (RK3588), 330c (RK3399)…
  # Android на той же панели виден как 2207:0006/0010/0017 (ADB/MTP) — это НЕ Loader.
  have lsusb && lsusb -d 2207: 2>/dev/null | grep -iE 'ID 2207:[23][0-9a-f]{2}[a-f]([^0-9a-f]|$)' | head -1
}
rk_usb_any() { have lsusb && lsusb -d 2207: 2>/dev/null | head -1; } # любое устройство Rockchip, в т. ч. Android
rk_usb_node() { # /dev/bus/usb/BBB/DDD устройства Rockchip
  local l; l=$(rk_usb)
  [[ "$l" =~ Bus\ ([0-9]+)\ Device\ ([0-9]+) ]] && echo "/dev/bus/usb/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
}
rk_udev_rule() { # правило udev: доступ к устройствам Rockchip без sudo
  local f=/etc/udev/rules.d/99-rk-rockusb.rules
  printf '%s\n' '# Rockchip Loader/MaskROM (rkdeveloptool) — добавлено smt156.sh' \
    'SUBSYSTEM=="usb", ATTR{idVendor}=="2207", MODE="0666", GROUP="users", TAG+="uaccess"' | sudo tee "$f" >/dev/null || return 1
  sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=2207
  ok "Правило udev: $f"
}
rk_access() { # убедиться, что rkdeveloptool видит панель и может читать; при необходимости — udev или sudo
  RK_SUDO=""
  local n need=0; n=$(rk_usb_node)
  if [[ -z "$(rk_mode)" ]]; then
    [[ -n "$(rk_usb)" ]] || { err "Устройство Rockchip на USB не найдено."; rk_help; return 1; }
    warn "lsusb видит панель ($(rk_usb)), а «rkdeveloptool ld» — нет: $(rkdeveloptool ld 2>&1 | head -1)"
    need=1
  elif [[ -n "$n" && ! -w "$n" ]] || rk_noaccess; then
    warn "Нет прав на USB-устройство Rockchip${n:+ ($n)}: без них rkdeveloptool видит панель, но не может читать память."
    need=1
  fi
  (( need )) || return 0
  echo "  1) Установить правило udev (рекомендуется, один раз; нужен sudo)"
  echo "  2) Запускать rkdeveloptool через sudo в этом сеансе"
  if [[ "$(ask "Выбор" 1)" == 1 ]] && rk_udev_rule; then
    sleep 2; n=$(rk_usb_node)
    if [[ -n "$(rk_mode)" ]] && ! rk_noaccess; then ok "Доступ к панели есть"; return 0; fi
    warn "Правило установлено, но к уже подключённому устройству не применилось — работаю через sudo."
    echo "  (в следующий раз переподключите USB-кабель — sudo не понадобится)"
  fi
  RK_SUDO=sudo
  sudo -v || return 1
  if [[ -z "$(rk_mode)" ]]; then
    err "Даже с sudo rkdeveloptool не видит устройство: $(rk ld 2>&1 | head -1)"
    echo "  rkdeveloptool: $(rkdeveloptool -v 2>&1 | head -1 | grep . || echo 'версия не определена'). Переподключите кабель в другой порт ПК (USB 2.0, без хаба)"
    echo "  и обновите rkdeveloptool: yay -S rkdeveloptool-git --rebuild"
    return 1
  fi
  rk_noaccess && { err "Даже с sudo rkdeveloptool не открывает устройство."; return 1; }
  ok "Доступ через sudo: $(rk ld 2>/dev/null | head -1)"
}
rk_noaccess() { grep -qiE 'Comm Object failed|LIBUSB_ERROR_ACCESS|open.*fail' <<<"$(rk rfi 2>&1)"; }
rk_mode() { # Loader | Maskrom | пусто. rkdeveloptool пишет «… LocationID=303 Loader», upgrade_tool — «Mode=Loader»
  local m; m=$(rk ld 2>/dev/null | grep -m1 -oiE '(Mode=)?\b(loader|maskrom)\b' | sed 's/^Mode=//I')
  case "${m,,}" in loader) echo Loader ;; maskrom) echo Maskrom ;; esac
}
rk_present() { [[ -n "$(rk_mode)" || -n "$(rk_usb)" ]]; } # панель на USB как устройство Rockchip
rk_help() { # почему ПК не видит панель в Loader и что делать
  say "Проверка USB"
  local l; l=$(rk_usb)
  if [[ -n "$l" ]]; then ok "ПК видит устройство Rockchip: $l"
    echo "  rkdeveloptool ld: $(rk ld 2>&1 | head -1)"
  elif [[ -n "$(rk_usb_any)" ]]; then warn "Панель на USB, но в режиме Android, а не Loader: $(rk_usb_any)"
  elif have lsusb; then warn "ПК не видит устройство Rockchip (VID 2207) на USB."
  else warn "Нет lsusb (sudo pacman -S usbutils) — проверка USB пропущена."; fi
  adb devices 2>/dev/null | grep -qw device && echo "  ADB видит устройство: панель, похоже, загрузила Android, а не Loader."
  cat <<EOF

${B}Что означает экран:${N} в режиме Loader на панели остаётся логотип загрузки — это нормально.
Чёрный экран при подключённом USB — скорее всего MaskROM.

${B}Если ПК не видит панель:${N}
  • кабель USB-C с передачей данных, напрямую в порт ПК (без хаба), в порт USB-C панели
    (порты USB-A на панели — только хост, через них Loader не работает);
  • после подключения кабеля подождите 5 с и проверьте: lsusb | grep 2207  (2207:350a — RK3566);
  • если команда «reboot loader» не сработала: выключите питание (PoE/12 В), зажмите кнопку
    Recovery/Update (если на панели есть скрытая кнопка), подайте питание, держите 5 с.

${B}Вернуть панель в Android:${N} sudo rkdeveloptool rd  или выключить и включить питание.
${B}Если Loader так и не удаётся:${N} меню 1 → 1 (по сети/USB через ADB с root) тоже снимает весь eMMC
и годится для отката прошивки; отличаются только данные userdata (см. меню 1 → 4).
EOF
}
wait_loader() {
  local i
  while :; do
    for i in $(seq 1 90); do
      if rk_present; then ok "Rockchip на USB: $(rk ld 2>/dev/null | head -1 || true) $(rk_usb)"; return 0; fi
      if (( i > 40 )) && adb devices 2>/dev/null | grep -qw device; then
        warn "Панель загрузила Android вместо Loader — прошивка не поддерживает «reboot loader»."; break
      fi
      (( i % 15 == 0 )) && echo "  …жду устройство Rockchip на USB ($i с)"
      sleep 1
    done
    err "ПК не видит панель в режиме Loader."
    rk_help
    yes_no "Проверить ещё раз (после исправления кабеля/кнопки)?" || return 1
  done
}
to_loader() {
  rk_check || return 1
  if rk_present; then ok "Панель уже в режиме Loader/MaskROM: $(rk_usb)"
  else
    say "Перевожу панель в режим Loader (USB-кабель должен быть подключён к ПК)"
    adb_alive || connect_panel || { rk_help; return 1; }
    [[ "$LINK" == net ]] && echo "  Панель подключена по сети: для Loader нужен ещё и USB-кабель от панели к ПК."
    # по сети adb reboot иногда не возвращается — ограничиваем время, команда уже отправлена
    timeout 15 adb -s "$SERIAL" reboot loader >/dev/null 2>&1
    echo "  Команда перезагрузки в Loader отправлена, жду устройство Rockchip на USB…"
    SERIAL=""; LINK=""; ROOT=""
    wait_loader || return 1
  fi
  rk_access || return 1
  if [[ "$(rk_mode)" == Maskrom ]]; then
    warn "Панель в режиме MaskROM: сначала нужно загрузить в ОЗУ загрузчик MiniLoaderAll.bin (из файла прошивки RK3566)."
    local ml; ml=$(find "$WORKDIR" -maxdepth 5 -iname 'MiniLoaderAll*.bin' 2>/dev/null | head -1)
    ml=$(ask "Путь к MiniLoaderAll.bin" "$ml"); ml="${ml/#\~/$HOME}"
    [[ -f "$ml" ]] || { err "Файл не найден. Распакуйте прошивку (меню 3 → 1) или возьмите загрузчик RK3566 из rkbin."; return 1; }
    rk db "$ml" || { err "Загрузчик не принят"; return 1; }
    sleep 2; ok "Режим: $(rk_mode)"
  fi
}

byname() { # ls -l /dev/block/by-name (с root, если без него не читается)
  local o; o=$(ash 'ls -l /dev/block/by-name/')
  if ! grep -q -- '->' <<<"$o" && [[ -n "$ROOT" && "$ROOT" != none ]]; then o=$(rsh 'ls -l /dev/block/by-name/'); fi
  printf '%s\n' "$o" | grep -vE ' mmcblk[0-9]+(boot[0-9]+|rpmb)? -> '   # без ссылок на весь диск
}
latest_backup() { ls -1dt "$WORKDIR"/backup-* 2>/dev/null | head -1; }
pick_backup() {
  local list i=1 d sel
  mapfile -t list < <(ls -1dt "$WORKDIR"/backup-* 2>/dev/null)
  ((${#list[@]})) || { err "Бэкапов в $WORKDIR нет."; return 1; }
  echo "Бэкапы:" >&2
  for d in "${list[@]}"; do printf '  %d) %s  %s  [%s]\n' "$i" "$(basename "$d")" "$(du -sh "$d" 2>/dev/null | cut -f1)" "$(backup_method "$d" || true)" >&2; ((i++)); done
  sel=$(ask "Номер" 1)
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#list[@]} )) || { err "Неверный выбор"; return 1; }
  printf '%s' "${list[sel-1]}"
}

# =============================================================================
#  1. БЭКАП
# =============================================================================
backup_compare() {
  cat <<EOF
${B}Бэкап по сети (ADB + root) и по USB (режим Loader) — чем отличаются${N}

                         По сети / USB через ADB        По USB в режиме Loader
  Что читается           весь eMMC, сектор 0 → конец   весь eMMC, сектор 0 → конец
  Загрузчик, GPT,        да                             да
   серийный номер, MAC
  mmcblk*boot0/boot1     да (отдельные файлы)           нет
  Android во время       работает                       выключен
   чтения
  Системные разделы      точная копия (read-only)       точная копия
   boot, super, vbmeta,
   dtbo, recovery, uboot
  userdata, metadata,    снимок «на ходу»: возможны     точная копия
   cache, misc           незавершённые записи
  Root                   нужен (su есть в прошивке)     не нужен
  Скорость (~29 ГиБ)     Wi-Fi: час и больше;           USB 2.0: ~30–60 мин
                         Ethernet быстрее
  Проверка               размер + SHA-256 мелких        размер образа
                         разделов

Итог: для отката прошивки сетевой бэкап полноценный — всё, что нужно для загрузки, копируется
точно. Отличаются только данные (userdata и т. п.): при восстановлении из «живого» снимка
файловой системе может понадобиться проверка, последние изменения могут потеряться
(при откате userdata обычно и так стирается сбросом).

Рекомендация: один раз — эталонный бэкап по USB в режиме Loader (до любых изменений);
дальше — по сети перед каждым шагом. Перед сетевым бэкапом закройте приложения на панели
и используйте Ethernet: при обрыве Wi-Fi образ будет неполным (скрипт это проверит).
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
      adb-live) echo "note=Снято на работающем Android: системные разделы точные, userdata/metadata/cache/misc — снимок на ходу" ;;
      loader)   echo "note=Снято в режиме Loader: Android выключен, копия полностью согласованная" ;;
      light)    echo "note=Лёгкий бэкап: только свойства, APK, настройки — образа памяти нет" ;;
    esac
  } > "$d/backup-method.txt"
}
backup_method() { sed -n 's/^method=//p' "$1/backup-method.txt" 2>/dev/null; }

backup_light() { # backup_light <dir>  — без root: свойства, пакеты, APK, настройки
  local d="$1"; mkdir -p "$d/apk"
  say "Лёгкий бэкап (без root): свойства, пакеты, заводские APK, настройки"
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
  echo; ok "Сторонние/заводские APK: $(ls "$d/apk" | wc -l) файлов"
  echo "Не забудьте также бэкап настроек Panel Assistant (.hpb): http://${PANEL_IP:-IP}:8888/ → Install → Backup"
}

# ------------------------------------------------------- индикатор скачивания
ms_now() { local t=${EPOCHREALTIME/[.,]/}; echo $(( t / 1000 )); }
hbytes() { # hbytes <байты> → «12.34 ГиБ» / «512.0 МиБ»
  local b=${1:-0}
  if (( b >= 1073741824 )); then printf '%d.%02d ГиБ' $((b/1073741824)) $(( b%1073741824*100/1073741824 ))
  elif (( b >= 1048576 )); then printf '%d.%d МиБ' $((b/1048576)) $(( b%1048576*10/1048576 ))
  elif (( b >= 1024 )); then printf '%d КиБ' $((b/1024))
  else printf '%d Б' "$b"; fi
}
hrate() { printf '%s/с' "$(hbytes "${1:-0}")"; }
htime() { local s=${1:-0}; (( s < 0 )) && { printf -- '--:--'; return; }; (( s >= 3600 )) && printf '%d:%02d:%02d' $((s/3600)) $((s%3600/60)) $((s%60)) || printf '%d:%02d' $((s/60)) $((s%60)); }

progress_watch() { # progress_watch <файл> <всего байт> <подпись> <pid> — процент, скорость, остаток времени
  local f="$1" total="${2:-0}" label="$3" pid="$4"
  local start now cur=0 prev=0 tprev rate=0 inst avg pct=0 eta=0 fill bar el last_log=0 tty=0 w=24
  [[ -t 2 ]] && tty=1
  start=$(ms_now); tprev=$start
  while :; do
    local alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    now=$(ms_now); cur=$(stat -c %s "$f" 2>/dev/null || echo 0)
    if (( now > tprev )); then
      inst=$(( (cur - prev) * 1000 / (now - tprev) ))
      (( rate == 0 )) && rate=$inst || rate=$(( (rate * 2 + inst) / 3 ))   # сглаживание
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
        printf '  %-14s %3d.%d%%  %s  за %s, в среднем %s' "$label" $((pct/10)) $((pct%10)) "$(hbytes "$cur")" "$(htime "$el")" "$(hrate "$avg")" >&2
      else printf '  %-14s %s  за %s, в среднем %s' "$label" "$(hbytes "$cur")" "$(htime "$el")" "$(hrate "$avg")" >&2; fi
      return 0
    fi
    if (( tty )); then
      if (( total > 0 )); then
        printf '\r\033[K  %-14s [%s] %3d.%d%%  %s / %s  %s  осталось %s' "$label" "$bar" $((pct/10)) $((pct%10)) \
          "$(hbytes "$cur")" "$(hbytes "$total")" "$(hrate "$rate")" "$(htime "$eta")" >&2
      else printf '\r\033[K  %-14s %s  %s' "$label" "$(hbytes "$cur")" "$(hrate "$rate")" >&2; fi
    elif (( el - last_log >= 30 )); then   # не терминал (лог): строка раз в 30 с
      last_log=$el; printf '  %s: %d.%d%%, %s, %s\n' "$label" $((pct/10)) $((pct%10)) "$(hbytes "$cur")" "$(hrate "$rate")" >&2
    fi
    sleep 0.5
  done
}

fetch_to() { # fetch_to <файл> <всего байт> <подпись> <команда…> — stdout команды → файл, с индикатором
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

run_watch() { # run_watch <файл> <всего байт> <подпись> <лог> <команда…> — команда сама пишет файл
  local f="$1" total="$2" label="$3" log="$4"; shift 4
  "$@" > "$log" 2>&1 &
  local pid=$! rc
  trap 'kill '"$pid"' 2>/dev/null' INT TERM
  progress_watch "$f" "$total" "$label" "$pid"
  wait "$pid"; rc=$?
  trap - INT TERM
  return $rc
}

backup_adb_full() { # по сети или USB, нужен root
  local d="$1"
  detect_root
  [[ "$ROOT" == none ]] && { err "Нужен root (su или adb root). Используйте вариант «Loader по USB»."; return 1; }
  local first disk disk_name size
  first=$(byname | awk '/->/ {print $NF; exit}')
  disk=${first%p[0-9]*}; disk_name=$(basename "$disk")
  size=$(( $(num "$(ash cat "/sys/block/$disk_name/size")") * 512 ))
  (( size > 0 )) || { err "Не удалось определить размер eMMC"; return 1; }
  ok "eMMC: $disk ($((size/1024/1024)) МиБ)"
  echo "Что сохранить?"
  echo "  1) Весь eMMC одним образом (как в режиме Loader; ~$((size/1024/1024/1024)) ГиБ)"
  echo "  2) Разделы по отдельности (кроме userdata)"
  echo "  3) И то и другое"
  local c; c=$(ask "Выбор" 3)
  [[ "$LINK" == net ]] && warn "По Wi-Fi полный образ займёт около часа и больше; по Ethernet/USB — быстрее."
  echo "Бэкап снимается на работающем Android: системные разделы будут точными, а userdata/metadata —"
  echo "снимком «на ходу». Полностью согласованная копия — только в режиме Loader (меню 1 → 2)."
  if yes_no "Остановить сторонние приложения на время бэкапа (снимок данных будет аккуратнее)?"; then
    local p3
    for p3 in $(ash pm list packages -3 | cut -d: -f2); do
      [[ "$p3" =~ $PA_PATTERN ]] && continue
      ash am force-stop "$p3"
    done
    ok "Сторонние приложения остановлены"
  fi
  rsh sync >/dev/null 2>&1 && ok "Буферы записи сброшены на диск (sync)"
  mark_backup "$d" adb-live
  mkdir -p "$d/parts"
  if [[ "$c" == 1 || "$c" == 3 ]]; then
    say "Читаю весь eMMC → smt156-full.img"
    fetch_to "$d/smt156-full.img" "$size" "eMMC" rexec_out "dd if=$disk bs=4194304 2>/dev/null"; echo >&2
    local got; got=$(stat -c %s "$d/smt156-full.img")
    [[ "$got" -eq "$size" ]] && ok "Полный образ: $got байт" || err "Размер не совпал: $got из $size — повторите."
    rsh "ls -l /dev/block/${disk_name}boot0 /dev/block/${disk_name}boot1 2>/dev/null" | grep -q boot0 && {
      local bsz
      for bp in boot0 boot1; do
        bsz=$(num "$(rsh "blockdev --getsize64 /dev/block/${disk_name}$bp")")
        fetch_to "$d/emmc-$bp.img" "$bsz" "emmc-$bp" rexec_out "dd if=/dev/block/${disk_name}$bp bs=1048576 2>/dev/null"; echo >&2
      done
      ok "Аппаратные загрузочные области eMMC: emmc-boot0/1.img"; }
  fi
  if [[ "$c" == 2 || "$c" == 3 ]]; then
    say "Читаю разделы"
    local name target psize rsum lsum
    while read -r name target; do
      [[ "$name" == userdata ]] && continue
      psize=$(num "$(rsh "blockdev --getsize64 $target")")
      fetch_to "$d/parts/$name.img" "$psize" "$name" rexec_out "dd if=$target bs=4194304 2>/dev/null"; printf '  ' >&2
      [[ "$(stat -c %s "$d/parts/$name.img")" -eq "$psize" ]] || printf '%s' "${Y}размер не совпал ${N}"
      if (( psize < 600*1024*1024 )); then
        rsum=$(rsh "sha256sum $target" | cut -d' ' -f1); lsum=$(sha256sum "$d/parts/$name.img" | cut -d' ' -f1)
        [[ "$rsum" == "$lsum" ]] && echo "${G}ok${N}" || echo "${R}хеш не совпал${N}"
      else echo "(без сверки хеша)"; fi
    done < <(byname | awk '/->/ {print $(NF-2), $NF}')
  fi
  echo "Примечание: userdata и metadata снимаются «на ходу» (смонтированы). Для точной копии — бэкап в режиме Loader."
}

backup_loader() { # USB, режим Loader, root не нужен
  local d="$1"
  to_loader || return 1
  rk rfi 2>&1 | tee "$d/flash-info.txt"
  rk ppt 2>&1 | tee "$d/partition-table.txt"
  local sectors mb; sectors=$(grep -oE '[0-9]+ Sectors' "$d/flash-info.txt" | head -1 | cut -d' ' -f1)
  if [[ -z "$sectors" ]]; then
    mb=$(grep -oE 'Flash Size: *[0-9]+ *MB' "$d/flash-info.txt" | grep -oE '[0-9]+' | head -1)
    [[ -n "$mb" ]] && { sectors=$(( mb * 2048 )); warn "Число секторов взято из размера: $mb МБ → $sectors секторов."; }
  fi
  if [[ -z "$sectors" ]]; then
    warn "rkdeveloptool rfi не вернул размер памяти (вывод выше)."
    sectors=$(ask "Не удалось прочитать число секторов. Введите вручную (Flash Size в секторах)")
  fi
  [[ "$sectors" =~ ^[0-9]+$ ]] || { err "Нет числа секторов"; return 1; }
  say "Читаю весь eMMC: $sectors секторов (~$((sectors/2048)) МиБ). Не трогайте кабель."
  run_watch "$d/smt156-full.img" $((sectors*512)) "eMMC" "$d/rkdeveloptool-rl.log" rk rl 0 "$sectors" "$d/smt156-full.img" \
    || { echo >&2; err "Ошибка чтения (лог: $d/rkdeveloptool-rl.log)"; return 1; }
  echo >&2
  [[ -n "$RK_SUDO" ]] && sudo chown "$(id -un):" "$d/smt156-full.img" "$d/rkdeveloptool-rl.log" 2>/dev/null
  local got; got=$(stat -c %s "$d/smt156-full.img")
  [[ "$got" -eq $((sectors*512)) ]] && ok "Полный образ: $got байт" || err "Размер $got ≠ $((sectors*512))"
  mark_backup "$d" loader
  rk rd >/dev/null 2>&1; ok "Панель перезагружается в Android"
}

split_image() { # разрезать полный образ на разделы по GPT
  local d="$1" img="$1/smt156-full.img"
  [[ -f "$img" ]] || return 0
  need sgdisk "sudo pacman -S gptfdisk" || return 0
  sgdisk -p "$img" > "$d/gpt.txt" 2>&1 && ok "Таблица GPT читается" || { err "GPT не читается — образ неполный?"; return 1; }
  yes_no "Разрезать полный образ на отдельные разделы (нужен sudo, ещё столько же места)?" || return 0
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
  say "Контрольные суммы"
  ( cd "$d" && find . -type f ! -name SHA256SUMS.txt -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS.txt )
  [[ -f "$d/backup-method.txt" ]] || mark_backup "$d" light
  ok "Бэкап: $d ($(du -sh "$d" | cut -f1)), способ: $(backup_method "$d")"
  sed -n 's/^note=/    /p' "$d/backup-method.txt"
  echo "Храните 2 копии на разных носителях. В образе — личные данные и пароли Wi-Fi: не публикуйте его."
}

menu_backup() {
  local d; d="$WORKDIR/backup-$(stamp)"
  echo "${B}1. Бэкап${N}"
  echo "  1) По сети или USB через ADB (нужен root) — весь eMMC; данные снимаются «на ходу»"
  echo "  2) По USB в режиме Loader (root не нужен) — весь eMMC, полностью согласованная копия"
  echo "  3) Только лёгкий бэкап (без root): свойства, APK, настройки"
  echo "  4) Чем отличаются способы 1 и 2"
  echo "  5) Панель на логотипе / ПК не видит её в Loader — проверка USB и подсказки"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) connect_panel || return; mkdir -p "$d"; backup_light "$d"; backup_adb_full "$d"; split_image "$d"; finish_backup "$d" ;;
    2) rk_check || return
       if rk_present; then
         ok "Панель уже в режиме Loader/MaskROM — лёгкий бэкап через ADB пропускаю"; mkdir -p "$d"
       else
         connect_panel || { rk_help; return; }
         mkdir -p "$d"; backup_light "$d"
         echo "Для режима Loader панель должна быть подключена к ПК кабелем USB-C (порт панели USB-C)."
       fi
       backup_loader "$d" && split_image "$d"; finish_backup "$d" ;;
    3) connect_panel || return; mkdir -p "$d"; backup_light "$d"; finish_backup "$d" ;;
    4) backup_compare; pause; menu_backup ;;
    5) rk_check && rk_help; pause; menu_backup ;;
    *) return ;;
  esac
}

# =============================================================================
#  2. ОТКАТ PANEL ASSISTANT
# =============================================================================
restore_launcher() {
  local b; b=$(latest_backup)
  local f="$b/home-launcher.txt" pkg act
  if [[ -f "$f" ]]; then
    pkg=$(grep -m1 -oE 'packageName=[^ ]+' "$f" | cut -d= -f2)
    act=$(grep -m1 -oE ' name=[^ ]+' "$f" | cut -d= -f2)
  fi
  [[ "${pkg:-}" =~ $PA_PATTERN ]] && { warn "В бэкапе лаунчером уже был Panel Assistant"; pkg=""; }
  if [[ -z "${pkg:-}" || -z "${act:-}" ]]; then
    warn "Заводской лаунчер не найден в бэкапе. Варианты:"
    ash 'cmd package query-activities --brief -a android.intent.action.MAIN -c android.intent.category.HOME' | grep / | sed 's/^/    /'
    local comp; comp=$(ask "Введите компонент лаунчера (пакет/активность) или пусто — пропустить")
    [[ -z "$comp" ]] && return 0
    pkg=${comp%%/*}; act=${comp#*/}
  fi
  [[ "$act" == .* ]] && act="$pkg$act"
  if ash pm list packages | grep -q "package:$pkg\$"; then
    ash cmd package set-home-activity "$pkg/$act" && ok "Домашний экран: $pkg/$act"
  else
    local apk; apk=$(ls "$b"/apk/"${pkg}"__*.apk 2>/dev/null)
    if [[ -n "$apk" ]]; then a install-multiple -r $apk && ash cmd package set-home-activity "$pkg/$act" && ok "Лаунчер переустановлен"
    else warn "Пакета $pkg нет на панели и в бэкапе."; fi
  fi
}

reinstall_vendor_apks() {
  local b; b=$(latest_backup); [[ -d "$b/apk" ]] || return 0
  local p apks
  while read -r p; do
    p=${p#package:}; [[ -z "$p" || "$REMOVED" == *" $p "* || "$p" =~ $PA_PATTERN ]] && continue
    ash pm list packages | grep -q "package:$p\$" && continue
    apks=$(ls "$b"/apk/"${p}"__*.apk 2>/dev/null); [[ -z "$apks" ]] && continue
    yes_no "Пакета $p нет — установить из бэкапа?" && a install-multiple -r $apks
  done < "$b/packages-3rd.txt"
}

rollback_pa() {
  connect_panel || return
  say "Удаление Panel Assistant"
  local pkgs p
  pkgs=$(ash pm list packages | grep -iE "$PA_PATTERN" | cut -d: -f2)
  if [[ -z "$pkgs" ]]; then ok "Пакеты Panel Assistant не найдены"
  else
    echo "$pkgs" | sed 's/^/    /'
    if yes_no "Удалить эти пакеты?"; then
      for p in $pkgs; do
        REMOVED+="$p "
        a uninstall "$p" 2>&1 | grep -q Success && ok "Удалён $p" || {
          warn "$p не удаляется обычным способом (системный?) — отключаю для пользователя 0"
          ash pm uninstall --user 0 "$p"; }
      done
    fi
  fi
  local extra; extra=$(ash pm list packages | grep -iE 'wallpanelcontrol|com\.termux|\.ava|knoop7' | cut -d: -f2)
  if [[ -n "$extra" ]]; then
    echo "Найдены дополнительные приложения из инструкции:"; echo "$extra" | sed 's/^/    /'
    if yes_no "Удалить и их?"; then for p in $extra; do REMOVED+="$p "; a uninstall "$p" >/dev/null 2>&1 && ok "Удалён $p"; done; fi
  fi
  restore_launcher
  reinstall_vendor_apks
  echo
  echo "Осталось в Home Assistant: Настройки → Устройства и службы → Panel Assistant → панель → ⋮ → Удалить."
  echo "Если ставили мост/WallPanelControl — удалите их MQTT-/интеграционные устройства там же."
}

restore_partitions() {
  local b; b=$(pick_backup) || return
  local parts="$b/parts"
  [[ -d "$parts" ]] || { err "В бэкапе нет папки parts/ (разрежьте образ: меню 1 → split)."; split_image "$b"; [[ -d "$parts" ]] || return; }
  ( cd "$b" && sha256sum -c --quiet SHA256SUMS.txt ) && ok "Контрольные суммы бэкапа в порядке" || { err "Бэкап повреждён!"; return 1; }
  local default="boot dtbo vbmeta recovery misc super" list=() n
  for n in $default; do [[ -f "$parts/$n.img" ]] && list+=("$n"); done
  echo "Будут записаны разделы: ${list[*]}"
  echo "Дополнительно можно вернуть данные «как в момент бэкапа»: metadata + userdata (только на ЭТУ же панель)."
  local withdata=no; yes_no "Восстановить также metadata и userdata?" && withdata=yes
  if [[ $withdata == yes && "$(backup_method "$b")" == adb-live ]]; then
    warn "metadata и userdata в этом бэкапе сняты на работающей панели («на ходу»)."
    warn "Возможна проверка файловой системы при загрузке и потеря последних изменений."
    yes_no "Всё равно восстановить данные из этого бэкапа?" || withdata=no
  fi
  [[ $withdata == yes ]] && for n in metadata userdata; do [[ -f "$parts/$n.img" ]] && list+=("$n"); done
  confirm_word "Запись разделов ${list[*]} на панель. Загрузчик и таблица разделов не трогаются." || return
  to_loader || return
  for n in "${list[@]}"; do
    printf '  %-10s ' "$n"; rk wlx "$n" "$parts/$n.img" >/dev/null 2>&1 && echo "${G}ok${N}" || echo "${R}ОШИБКА${N}"
  done
  rk rd >/dev/null 2>&1; ok "Перезагрузка. Если зависнет на логотипе — recovery → Wipe data."
}

restore_full_image() {
  local b; b=$(pick_backup) || return
  local img="$b/smt156-full.img"
  [[ -f "$img" ]] || { err "В бэкапе нет smt156-full.img"; return 1; }
  warn "Крайний случай: запись всего eMMC с сектора 0 в режиме Loader."
  warn "Используйте, только если таблица разделов изменилась и восстановление по разделам невозможно."
  [[ "$(backup_method "$b")" == adb-live ]] && warn "Образ снят по сети на работающей панели: системная часть точная, userdata — снимок «на ходу» (после записи может понадобиться сброс данных)."
  confirm_word "Перезаписать ВСЮ память панели образом $(basename "$b")/smt156-full.img?" || return
  to_loader || return
  rk wl 0 "$img" && ok "Записано" || err "Ошибка записи"
  rk rd >/dev/null 2>&1
}

factory_reset() {
  connect_panel || return
  warn "Сброс Android стирает userdata: приложения, Wi-Fi, настройки."
  yes_no "Перезагрузить панель в recovery для сброса?" || return
  a reboot recovery
  echo "В меню recovery: кнопками/касанием выберите «Wipe data/factory reset» → Yes → «Reboot system now»."
}

menu_rollback() {
  echo "${B}2. Откат Panel Assistant${N}"
  echo "  1) Удалить Panel Assistant и вернуть заводской лаунчер (без перепрошивки)"
  echo "  2) Сброс Android до заводских настроек (recovery)"
  echo "  3) Восстановить системные разделы из бэкапа (USB, режим Loader)"
  echo "  4) Записать полный образ eMMC из бэкапа (крайний случай)"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) rollback_pa ;; 2) factory_reset ;; 3) restore_partitions ;; 4) restore_full_image ;; *) return ;;
  esac
}

# =============================================================================
#  3. ПРОШИВКА + УСТАНОВКА PANEL ASSISTANT
# =============================================================================
FW_FILE=""; FW_OUT=""
rk_tools() { # распаковщик прошивок Rockchip (RKFW/RKAF) на Python — без внешних программ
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
  FW_FILE=$(ask "Путь к файлу прошивки" "${FW_FILE:-$HOME/firmware.img}")
  FW_FILE="${FW_FILE/#\~/$HOME}"
  [[ -f "$FW_FILE" ]] || { err "Файл не найден: $FW_FILE"; return 1; }
  FW_FILE=$(realpath "$FW_FILE")
  FW_OUT="$WORKDIR/fw-$(basename "${FW_FILE%.*}")"; mkdir -p "$FW_OUT"
  say "Проверка $(basename "$FW_FILE") ($(du -h "$FW_FILE" | cut -f1))"
  sha256sum "$FW_FILE" | tee "$FW_OUT/firmware.sha256"
  local magic; magic=$(head -c 4 "$FW_FILE")
  case "$magic" in
    RKFW|RKAF)
      ok "Формат: пакет Rockchip ($magic)"
      rk_tools || return 1
      local md5=(); [[ "$magic" == RKFW ]] && yes_no "Проверить MD5 файла прошивки (ещё одно чтение файла, ~1 мин)?" && md5=(--md5)
      rm -rf "$FW_OUT/out"
      python3 -I "$RKUNPACK" "$FW_FILE" "$FW_OUT/out" "${md5[@]}" | tee "$FW_OUT/unpack.txt"
      (( PIPESTATUS[0] == 0 )) || { err "Распаковка не удалась (см. $FW_OUT/unpack.txt)"; return 1; }
      ;;
    *)
      if [[ "$(dd if="$FW_FILE" bs=1 skip=512 count=8 2>/dev/null)" == "EFI PART" ]]; then
        ok "Формат: сырой образ eMMC (GPT)"; need sgdisk "sudo pacman -S gptfdisk" || return 1
        sgdisk -p "$FW_FILE" | tee "$FW_OUT/gpt.txt"
        local loop dev name; loop=$(sudo losetup -Pf --show -r "$FW_FILE") || return 1
        mkdir -p "$FW_OUT/out/Image"
        for dev in "${loop}"p*; do name=$(lsblk -no PARTLABEL "$dev"); [[ -n "$name" ]] && sudo dd if="$dev" of="$FW_OUT/out/Image/$name.img" bs=4M status=none; done
        sudo chown -R "$(id -un)": "$FW_OUT"; sudo losetup -d "$loop"
      else err "Неизвестный формат (первые байты: $(head -c 8 "$FW_FILE" | od -An -tx1 | tr -d ' \n'))"; return 1; fi
      ;;
  esac
  [[ -d "$FW_OUT/out" ]] || { err "Распаковка не удалась"; return 1; }
  ls -lh "$FW_OUT/out/Image" 2>/dev/null | sed 's/^/    /'
  echo "Дальше — проверка, что прошивка для SMT156: поиск строки модели во всех образах (с super.img — несколько минут)."
  if yes_no "Пропустить проверку модели? Только если вы уверены, что файл для SMT156 вашей ревизии"; then
    warn "Проверка модели пропущена по вашему выбору. Прошивка чужой модели может не загрузиться."
  else
    say "Проверка соответствия SMT156"
    local ids; ids=$(grep -a -o -h 'ZX-SMT[A-Za-z0-9._-]*' "$FW_OUT"/out/Image/*.img 2>/dev/null | sort -u | head -5)
    echo "Строки сборки в прошивке: ${ids:-не найдены (раздел сжат?)}"
    local cur=""
    for f in "$(latest_backup)/getprop.txt" "$WORKDIR/diag-latest/getprop.txt"; do
      [[ -f "$f" ]] && cur=$(grep -m1 'ro.build.display.id' "$f") && break
    done
    echo "Текущая прошивка панели (из бэкапа): ${cur:-нет данных}"
    local cur_rev fw_rev
    cur_rev=$(grep -oE 'ZX-SMT156-R[0-9]+V[0-9.]+[A-Z]?' <<<"$cur" | head -1)
    fw_rev=$(grep -oE 'ZX-SMT156-R[0-9]+V[0-9.]+[A-Z]?' <<<"$ids" | sort -u | head -1)
    if [[ -n "$cur_rev" && -n "$fw_rev" && "$cur_rev" != "$fw_rev" ]]; then
      warn "Ревизия платы отличается: панель $cur_rev, прошивка $fw_rev. Уточните у продавца совместимость!"
      yes_no "Всё равно продолжить?" || return 1
    fi
    if grep -q 'ZX-SMT156' <<<"$ids"; then ok "Прошивка для SMT156${fw_rev:+ ($fw_rev)}"
    elif grep -q 'ZX-SMT' <<<"$ids"; then err "Прошивка для ДРУГОЙ модели: $ids — НЕ прошивайте!"; return 1
    else warn "Модель не определена — убедитесь у продавца, что файл для SMT156 вашей ревизии."; fi
  fi
  [[ -f "$FW_OUT/out/parameter.txt" ]] || { [[ -f "$FW_OUT/out/Image/parameter.txt" ]] && cp "$FW_OUT/out/Image/parameter.txt" "$FW_OUT/out/parameter.txt"; }
  [[ -f "$FW_OUT/out/parameter.txt" ]] && {
    grep -oE '\([^)]+\)' "$FW_OUT/out/parameter.txt" | tr -d '()' | cut -d: -f1 > "$FW_OUT/fw-partitions.txt"
    echo "Разделы прошивки: $(tr '\n' ' ' < "$FW_OUT/fw-partitions.txt")"
    local bk; bk=$(latest_backup)
    if [[ -f "$bk/by-name.txt" ]]; then
      awk '/->/ && $(NF-2) !~ /^mmcblk/ {print $(NF-2)}' "$bk/by-name.txt" | sort > "$FW_OUT/cur-partitions.txt"
      if diff <(sort "$FW_OUT/fw-partitions.txt") "$FW_OUT/cur-partitions.txt" >/dev/null; then ok "Таблица разделов совпадает с панелью"
      else warn "Таблица разделов ОТЛИЧАЕТСЯ — прошивка по разделам не подойдёт, откат будет сложнее:"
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
  echo "Разделы к записи: ${list[*]}"
  echo "Загрузчик (uboot, MiniLoader) и таблица разделов НЕ трогаются."
  local with_uboot=no; [[ -f "$img/uboot.img" ]] && yes_no "Записать также uboot.img (только если без него не загружается)?" && with_uboot=yes
  [[ $with_uboot == yes ]] && list+=("uboot")
  confirm_word "Полная перепрошивка стирает приложения и Panel Assistant. Бэкап сделан?" || return
  to_loader || return
  for n in "${list[@]}"; do
    printf '  %-12s ' "$n"
    if rk wlx "$n" "$img/$n.img" >/dev/null 2>&1; then echo "${G}ok${N}"
    else echo "${Y}пропуск (нет такого раздела на панели?)${N}"; fi
  done
  rk rd >/dev/null 2>&1
  ok "Готово. Первая загрузка — до 10 минут. Зависла на логотипе > 10 мин → recovery → Wipe data."
}

fw_flash_full() {
  [[ -n "$FW_FILE" && -d "$FW_OUT/out/Image" ]] || { fw_check || return; }
  local ut; ut=$(command -v upgrade_tool || true)
  [[ -z "$ut" && -x "$WORKDIR/tools/upgrade_tool" ]] && ut="$WORKDIR/tools/upgrade_tool"
  if [[ -z "$ut" ]]; then
    echo "upgrade_tool (закрытая программа Rockchip) не найден. Варианты:"
    echo "  1) Прошить целиком через rkdeveloptool — то же, что «upgrade_tool uf»: загрузчик, таблица разделов, все образы"
    echo "  2) Указать путь к upgrade_tool (файл или папка Linux_Upgrade_Tool)"
    echo "  3) Скачать upgrade_tool (копия из GitHub vicharak-in/Linux_Upgrade_Tool, не от Rockchip)"
    echo "  0) Назад"
    case "$(ask "Выбор" 1)" in
      1) fw_flash_full_rk; return ;;
      3) ut_download || return 1; ut="$WORKDIR/tools/upgrade_tool" ;;
      2) ut=$(ask "Путь к upgrade_tool"); ut="${ut/#\~/$HOME}"; [[ -d "$ut" ]] && ut="$ut/upgrade_tool" ;;
      *) return ;;
    esac
  fi
  [[ -f "$ut" && ! -x "$ut" ]] && chmod +x "$ut" 2>/dev/null   # после распаковки zip бит запуска часто теряется
  [[ -x "$ut" ]] || { err "upgrade_tool не найден: $ut"; return 1; }
  warn "upgrade_tool uf обновит загрузчик и таблицу разделов. Команды lf/ef НЕ используются."
  confirm_word "Прошить $(basename "$FW_FILE") целиком?" || return
  to_loader || return
  sudo "$ut" uf "$FW_FILE" && ok "Прошивка завершена" || err "upgrade_tool вернул ошибку"
}

ut_download() { # upgrade_tool из стороннего зеркала на GitHub
  local dst="$WORKDIR/tools/upgrade_tool" url="https://raw.githubusercontent.com/vicharak-in/Linux_Upgrade_Tool/HEAD/upgrade_tool"
  warn "upgrade_tool — закрытая программа Rockchip. Это копия из репозитория vicharak-in/Linux_Upgrade_Tool"
  warn "(производитель плат Vicharak), не с сайта Rockchip: подлинность проверить нельзя, а запускается она через sudo."
  yes_no "Скачать её в $dst?" || return 1
  need curl "sudo pacman -S curl" || return 1
  mkdir -p "$WORKDIR/tools"
  curl -fL --retry 2 "$url" -o "$dst.part" || { rm -f "$dst.part"; err "Скачать не удалось: $url"; return 1; }
  [[ "$(head -c 4 "$dst.part" | od -An -tx1 | tr -d ' ')" == 7f454c46 ]] || { rm -f "$dst.part"; err "Скачанный файл — не программа Linux (ELF)."; return 1; }
  mv -f "$dst.part" "$dst"; chmod +x "$dst"
  ok "upgrade_tool: $dst"
  echo "  SHA-256: $(sha256sum "$dst" | cut -d' ' -f1)"
  have ldd && ldd "$dst" 2>/dev/null | grep -q 'not found' && warn "Не хватает библиотек: $(ldd "$dst" | grep 'not found' | awk '{print $1}' | tr '\n' ' ')(sudo pacman -S libusb)"
  echo "  $("$dst" -v 2>&1 | grep -m1 -iE 'version|ver' || echo 'версию программа не сообщила')"
}

fw_flash_full_rk() { # полная прошивка без upgrade_tool: ul (загрузчик) → gpt (таблица) → wlx всех образов
  local out="$FW_OUT/out" img="$FW_OUT/out/Image" ldr par n f list=() files=()
  ldr=$(ls "$img"/MiniLoaderAll*.bin "$out"/MiniLoaderAll*.bin 2>/dev/null | head -1)
  par="$out/parameter.txt"; [[ -f "$par" ]] || par="$img/parameter.txt"
  [[ -f "$ldr" ]] || { err "В прошивке нет MiniLoaderAll.bin — полная прошивка этим способом невозможна."; return 1; }
  [[ -f "$par" ]] || { err "В прошивке нет parameter.txt — полная прошивка этим способом невозможна."; return 1; }
  rk_check || return 1
  local rkh; rkh=$(rkdeveloptool -h 2>&1)
  if ! grep -q 'UpgradeLoader' <<<"$rkh" || ! grep -q 'WriteGPT' <<<"$rkh"; then
    err "Ваш rkdeveloptool не умеет ul/gpt — обновите: yay -S rkdeveloptool-git --rebuild"; return 1
  fi
  for n in $(grep -oE '\([^)]+\)' "$par" | tr -d '()' | cut -d: -f1); do   # разделы из parameter.txt
    f=""
    [[ -f "$out/package-file" ]] && f=$(awk -v n="$n" '$1==n {print $2; exit}' "$out/package-file")
    [[ -n "$f" && -f "$out/$f" ]] && f="$out/$f" || f="$img/$n.img"
    [[ -f "$f" ]] && { list+=("$n"); files+=("$f"); }
  done
  ((${#list[@]})) || { err "Не нашёл образов для разделов из parameter.txt"; return 1; }
  echo "Загрузчик:       $(basename "$ldr")"
  echo "Таблица разделов: $(basename "$par") → GPT"
  echo "Образы:          ${list[*]}"
  warn "Это полная перепрошивка: обновятся загрузчик и таблица разделов, данные и Panel Assistant будут стёрты."
  warn "Команды стирания всей памяти (ef/lf) не используются: серийный номер и MAC не трогаются."
  confirm_word "Прошить $(basename "$FW_FILE") целиком через rkdeveloptool? Бэкап сделан?" || return
  to_loader || return
  printf '  %-14s ' "loader"; if rk ul "$ldr" >/dev/null 2>&1; then echo "${G}ok${N}"; else echo "${R}ОШИБКА${N}"; err "Загрузчик не записан — дальше не продолжаю (таблица разделов и образы не тронуты)."; return 1; fi
  printf '  %-14s ' "gpt"; if rk gpt "$par" >/dev/null 2>&1; then echo "${G}ok${N}"; else echo "${R}ОШИБКА${N}"; err "Таблица разделов не записана — образы не пишу. Повторите или восстановите бэкап (меню 2 → 4)."; return 1; fi
  local i bad=0
  for i in "${!list[@]}"; do
    printf '  %-14s %8s МиБ\n' "${list[$i]}" "$(( $(stat -c %s "${files[$i]}") / 1048576 ))"
    if rk wlx "${list[$i]}" "${files[$i]}"; then echo "  ${G}ok${N}"; else echo "  ${R}ОШИБКА${N}"; bad=1; fi   # прогресс выводит сам rkdeveloptool
  done
  (( bad )) && { err "Часть образов не записалась — не перезагружаю. Повторите пункт или восстановите бэкап (меню 2 → 4)."; return 1; }
  rk rd >/dev/null 2>&1
  ok "Готово. Первая загрузка — до 10 минут. Зависла на логотипе > 10 мин → recovery → Wipe data."
}

# ------------------------------------------------- интеграция Panel Assistant в HA
PA_REPO="panel-assistant/ha-integration"
PA_MY_HACS="https://my.home-assistant.io/redirect/hacs_repository/?owner=panel-assistant&repository=ha-integration&category=integration"
PA_MY_FLOW="https://my.home-assistant.io/redirect/config_flow_start/?domain=panel_assistant"
HA_TOKEN=""          # долгосрочный токен HA — только в памяти, на диск не пишется

ha_api() { # ha_api <путь> — GET к REST API Home Assistant
  [[ -n "$HA_TOKEN" ]] || return 1
  curl -fsS -m 10 -H "Authorization: Bearer $HA_TOKEN" "${HA_URL%/}/api/$1"
}
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }   # ver_ge A B → A ≥ B
open_url() { echo "  $1"; have xdg-open && xdg-open "$1" >/dev/null 2>&1 & }

pa_integration_check() { # версия HA, есть ли HACS и Panel Assistant (по API, если дан токен)
  HA_URL=$(ask "Адрес Home Assistant" "$HA_URL"); save_conf
  HA_HAS_HACS=""; HA_HAS_PA=""
  if [[ -z "$HA_TOKEN" ]] && yes_no "Проверить Home Assistant по API (нужен долгосрочный токен: профиль → Безопасность → Долгосрочные токены доступа)?"; then
    read -r -s -p "Токен (не сохраняется на диск): " HA_TOKEN; echo
  fi
  local cfg; cfg=$(ha_api config 2>/dev/null) || { [[ -n "$HA_TOKEN" ]] && warn "API не ответил: проверьте адрес $HA_URL и токен."; HA_VER=""; return 0; }
  HA_VER=$(grep -oE '"version": *"[^"]+"' <<<"$cfg" | head -1 | cut -d'"' -f4)
  HA_HAS_HACS=no; HA_HAS_PA=no
  grep -q '"hacs"' <<<"$cfg" && HA_HAS_HACS=yes
  grep -q '"panel_assistant"' <<<"$cfg" && HA_HAS_PA=yes
  ok "Home Assistant $HA_VER; HACS: $HA_HAS_HACS; Panel Assistant настроен: $HA_HAS_PA"
  ver_ge "$HA_VER" 2026.8.3 || warn "Panel Assistant требует Home Assistant 2026.8.3 или новее — сначала обновите HA."
}

pa_integration() { # установить интеграцию Panel Assistant в Home Assistant
  say "Интеграция Panel Assistant в Home Assistant"
  echo "Panel Assistant — не встроенная интеграция: в «Добавить интеграцию» она появляется только после"
  echo "скачивания из каталога ($PA_REPO на GitHub). Нужен Home Assistant 2026.8.3 или новее."
  HA_VER=""; pa_integration_check
  [[ "${HA_HAS_PA:-no}" == yes ]] && { ok "Интеграция уже добавлена — переходите к установке на панель (меню 3 → 4)."; return 0; }
  echo
  echo "  1) Через каталог HA: Marketplace (HA 2026.11 и новее) или HACS — рекомендуется, обновления приходят сами"
  echo "  2) Без каталога — по SSH скачать последний релиз в /config/custom_components (нужно дополнение «Terminal & SSH»)"
  echo "  3) Установить HACS по SSH (если HACS нет, а HA старше 2026.11)"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) pa_integration_catalog ;;
    2) pa_integration_ssh ;;
    3) hacs_install_ssh ;;
    *) return ;;
  esac
}

pa_integration_catalog() {
  if [[ -n "${HA_VER:-}" ]] && ver_ge "$HA_VER" 2026.11; then
    echo "Home Assistant $HA_VER: найдите «Panel Assistant» в Marketplace и скачайте его, затем перезапустите HA."
  else
    [[ -z "${HA_VER:-}" ]] && echo "Home Assistant 2026.11 и новее: найдите «Panel Assistant» в Marketplace и скачайте. Более старые версии — через HACS:"
    [[ "${HA_HAS_HACS:-}" == no ]] && warn "HACS в этом Home Assistant не найден — установите его (пункт 3) или выберите пункт 2."
    cat <<EOF
HACS → ⋮ (справа вверху) → «Пользовательские репозитории» (Custom repositories):
    Репозиторий: https://github.com/$PA_REPO
    Тип:         Integration
→ найдите «Panel Assistant» → «Скачать» → перезапустите Home Assistant.
Ссылка, которая откроет этот репозиторий в HACS вашего HA:
EOF
    open_url "$PA_MY_HACS"
  fi
  pause
  echo "После перезапуска HA — добавить интеграцию:"; open_url "$PA_MY_FLOW"
}

ha_ssh_target() { # спросить адрес SSH Home Assistant → HA_SSH (массив ssh-аргументов)
  local host port user
  host=$(ask "SSH Home Assistant: адрес" "$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")")
  port=$(ask "SSH: порт (дополнение Terminal & SSH — 22)" 22)
  user=$(ask "SSH: пользователь" root)
  HA_SSH=(-p "$port" -o ConnectTimeout=10 "$user@$host")
  ssh "${HA_SSH[@]}" 'ls -d /config /homeassistant 2>/dev/null' >/dev/null || { err "SSH не подключился. В HA: Настройки → Дополнения → «Terminal & SSH» → ключ или пароль, порт 22, запустить."; return 1; }
}

pa_integration_ssh() {
  need ssh "sudo pacman -S openssh" || return 1
  warn "Установка без каталога: обновлять интеграцию придётся так же, этим пунктом."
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
    && ok "Интеграция скопирована в custom_components/panel_assistant" || { err "Не получилось (нет интернета у HA или нет wget/tar в SSH)"; return 1; }
  if yes_no "Перезапустить Home Assistant сейчас (ha core restart)?"; then ssh "${HA_SSH[@]}" 'ha core restart' && ok "HA перезапускается (1–2 мин)"; fi
  echo "После перезапуска — добавить интеграцию:"; open_url "$PA_MY_FLOW"
}

hacs_install_ssh() {
  need ssh "sudo pacman -S openssh" || return 1
  echo "HACS ставится официальным скриптом get.hacs.xyz в /config/custom_components/hacs."
  ha_ssh_target || return 1
  ssh "${HA_SSH[@]}" 'cd /config 2>/dev/null || cd /homeassistant; wget -O - https://get.hacs.xyz | bash -' \
    && ok "HACS скопирован" || { err "Установка HACS не удалась"; return 1; }
  if yes_no "Перезапустить Home Assistant сейчас (ha core restart)?"; then ssh "${HA_SSH[@]}" 'ha core restart'; fi
  echo "После перезапуска: Настройки → Устройства и службы → Добавить интеграцию → HACS (вход через GitHub),"
  echo "затем снова меню 3 → 6 → 1."
}

install_pa() {
  say "Установка Panel Assistant"
  connect_panel || return
  local model build
  model=$(ash getprop ro.product.model); build=$(ash getprop ro.build.display.id)
  echo "Модель: $model | Прошивка: $build | Android $(ash getprop ro.build.version.release)"
  [[ "$model" == rk3566_t ]] || warn "Модель не rk3566_t"
  [[ "$build" == ZX-SMT156* ]] || warn "Строка прошивки не ZX-SMT156…"
  if [[ -z "$(panel_ip)" ]] && yes_no "У панели нет сети. Подключить Wi-Fi?"; then
    local ssid pass; ssid=$(ask "SSID"); read -r -s -p "Пароль: " pass; echo
    ash cmd wifi set-wifi-enabled enabled; ash cmd wifi connect-network "$ssid" wpa2 "$pass" || warn "Подключите Wi-Fi вручную"
    sleep 10
  fi
  ash settings put global stay_on_while_plugged_in 7
  ash settings put system screen_off_timeout 2147483647
  ash settings put global wifi_sleep_policy 2
  echo "WebView: $(ash dumpsys webviewupdate | grep -m1 -i 'Current WebView package' | sed -E 's/.*\): *//')"
  [[ "$LINK" == usb ]] && enable_net_adb
  local ip; ip=$(panel_ip)
  HA_URL=$(ask "Адрес Home Assistant" "$HA_URL"); save_conf
  if ! yes_no "Интеграция Panel Assistant уже есть в Home Assistant (видна в «Добавить интеграцию»)?"; then
    pa_integration || return
  fi
  echo "  1) Установить из Home Assistant (рекомендуется)"
  echo "  2) Консольный установщик проекта"
  if [[ "$(ask "Способ" 1)" == 2 ]]; then
    local tmp; tmp=$(mktemp -d)
    curl -fsSL https://raw.githubusercontent.com/panel-assistant/android/main/scripts/install.sh -o "$tmp/install.sh" \
      || curl -fsSL https://raw.githubusercontent.com/maxlyth/ha-paneld/main/scripts/install.sh -o "$tmp/install.sh" \
      || { err "Не удалось скачать установщик"; return 1; }
    yes_no "Просмотреть установщик перед запуском?" && ${PAGER:-less} "$tmp/install.sh"
    echo "Адрес панели для установщика: $ip:$ADB_PORT"
    bash "$tmp/install.sh"
  else
    cat <<EOF

  1. Откройте $HA_URL/config/integrations/dashboard
  2. «Добавить интеграцию» → Panel Assistant → «Add a panel on your network»
  3. Адрес панели: $ip
  4. На панели нажмите «Разрешить» (отметьте «Всегда разрешать с этого компьютера»)
  5. «Open the panel's setup page» → имя, вход под пользователем панели, дашборд, зона
     Вход — под отдельным пользователем HA без прав администратора, только локальный вход
     (Настройки → Люди → «Добавить человека»; подробнее — README, раздел 3.1).
EOF
    have xdg-open && xdg-open "$HA_URL/config/integrations/dashboard" >/dev/null 2>&1 &
    pause
  fi
  local pk; pk=$(ash pm list packages | grep -iE "$PA_PATTERN" | cut -d: -f2)
  [[ -n "$pk" ]] && ok "Установлено: $pk  → веб-интерфейс: http://$ip:8888/" \
                 || warn "Panel Assistant не найден — проверьте раздел «Ремонт» (Repairs) в HA"
}

menu_flash() {
  echo "${B}3. Прошивка новой версией и установка Panel Assistant${N}"
  echo "  1) Проверить и распаковать файл прошивки (модель, разделы)"
  echo "  2) Прошить по разделам (rkdeveloptool, загрузчик не трогается) — рекомендуется"
  echo "  3) Прошить целиком (загрузчик + таблица разделов + все образы: upgrade_tool uf или rkdeveloptool)"
  echo "  4) Установить Panel Assistant"
  echo "  5) Весь процесс: проверка → бэкап → прошивка по разделам → установка PA"
  echo "  6) Интеграция Panel Assistant в Home Assistant (Marketplace / HACS / SSH), если её нет в списке"
  echo "  0) Назад"
  case "$(ask "Выбор" 5)" in
    1) fw_check ;;
    2) fw_flash_parts ;;
    3) fw_flash_full ;;
    4) install_pa ;;
    6) pa_integration ;;
    5) fw_check || return
       yes_no "Сделать свежий бэкап перед прошивкой (рекомендуется)?" && menu_backup
       fw_flash_parts || return
       say "Жду загрузки Android…"; sleep 30
       connect_panel usb && install_pa ;;
    *) return ;;
  esac
}

# =============================================================================
#  4. ДИАГНОСТИКА
# =============================================================================
abs_value() { # abs_value <вывод getevent -p> <код оси hex, 4 знака>  → текущее значение
  grep -E "(^|[^0-9a-f])$2 +: +value" <<<"$1" | head -1 | sed -E 's/.*value (-?[0-9]+).*/\1/'
}
num() { [[ "${1:-}" =~ ^[0-9]+$ ]] && echo "$1" || echo 0; }

diagnostics() {
  connect_panel || return
  detect_root
  local d="$WORKDIR/diag-$(stamp)"; mkdir -p "$d"
  local S="$d/summary.md"
  say "Диагностика → $d"
  ash getprop > "$d/getprop.txt"
  prop() { grep -m1 "^\[$1\]" "$d/getprop.txt" | sed 's/.*: \[\(.*\)\]/\1/'; }
  {
    echo "# Диагностика SMT156 — $(date '+%F %T')"
    echo
    echo "| Параметр | Значение |"
    echo "| --- | --- |"
    echo "| Модель | $(prop ro.product.model) |"
    echo "| Прошивка | $(prop ro.build.display.id) |"
    echo "| Android / SDK | $(prop ro.build.version.release) / $(prop ro.build.version.sdk) |"
    echo "| Патч безопасности | $(prop ro.build.version.security_patch) |"
    echo "| Тип сборки | $(prop ro.build.type) (debuggable=$(prop ro.debuggable)) |"
    echo "| Серийный номер | $(prop ro.serialno) |"
    echo "| Root | $ROOT |"
    echo "| SELinux | $(ash getenforce) |"
    echo "| Ядро | $(ash uname -r) |"
    echo "| Экран | $(ash wm size | tail -1 | awk '{print $NF}'), $(ash wm density | tail -1 | awk '{print $NF}') dpi |"
  } > "$S"
  echo "• Сеть"
  ash ip addr > "$d/ip-addr.txt"; ash ip route > "$d/ip-route.txt"; ash cmd wifi status > "$d/wifi-status.txt"
  local ip mac_e mac_w ssid
  ip=$(panel_ip); mac_e=$(ash cat /sys/class/net/eth0/address); mac_w=$(ash cat /sys/class/net/wlan0/address)
  ssid=$(grep -m1 -oE 'SSID: "[^"]+"' "$d/wifi-status.txt" | cut -d'"' -f2)
  {
    echo "| IP | ${ip:-нет} |"
    echo "| MAC Ethernet | ${mac_e:-нет} |"
    echo "| MAC Wi-Fi | ${mac_w:-нет} (при случайном MAC в настройках сети — другой) |"
    echo "| Wi-Fi сеть | ${ssid:-не подключено} |"
  } >> "$S"
  echo "• Память и разделы"
  byname > "$d/by-name.txt"; ash df -h > "$d/df.txt"
  local first disk; first=$(awk '/->/ {print $NF; exit}' "$d/by-name.txt"); disk=$(basename "${first%p[0-9]*}")
  echo "| eMMC | /dev/block/$disk, $(( $(num "$(ash cat /sys/block/$disk/size)") / 2048 / 1024 )) ГиБ |" >> "$S"
  echo "| Разделы | $(awk '/->/ {printf "%s ", $(NF-2)}' "$d/by-name.txt") |" >> "$S"
  echo "• Приложения"
  ash pm list packages > "$d/packages.txt"; ash pm list packages -3 > "$d/packages-3rd.txt"
  ash cmd package resolve-activity -c android.intent.category.HOME -a android.intent.action.MAIN > "$d/home-launcher.txt"
  local pa wpc ava tmx wv launcher
  pa=$(grep -iE "$PA_PATTERN" "$d/packages.txt" | cut -d: -f2 | tr '\n' ' ')
  wpc=$(grep -i wallpanelcontrol "$d/packages.txt" | cut -d: -f2); ava=$(grep -iE '\.ava|knoop7' "$d/packages.txt" | cut -d: -f2 | tr '\n' ' ')
  tmx=$(grep -c 'com.termux' "$d/packages.txt")
  launcher=$(grep -m1 -oE 'packageName=[^ ]+' "$d/home-launcher.txt" | cut -d= -f2)
  wv=$(ash dumpsys webviewupdate | grep -m1 -i 'Current WebView package' | sed -E 's/.*\): *//')
  {
    echo "| Panel Assistant | ${pa:-не установлен} |"
    echo "| WallPanelControl / Ava / Termux | ${wpc:-нет} / ${ava:-нет} / $([[ $tmx -gt 0 ]] && echo есть || echo нет) |"
    echo "| Домашний экран | ${launcher:-?} |"
    echo "| WebView | ${wv:-?} |"
    echo "| Сторонние приложения | $(sed 's/package://' "$d/packages-3rd.txt" | tr '\n' ' ') |"
  } >> "$S"
  echo "• Оборудование"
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
  scale() { [[ -z "$1" ]] && { echo "—"; return; }; (( $1 > 200 )) && awk -v v="$1" 'BEGIN{printf "%.1f (сырое %d, сотые доли)", v/100, v}' || echo "$1 (целые единицы)"; }
  {
    echo "| /dev/gpio_control (реле, IO) | ${gpio_perm:-нет} |"
    echo "| /dev/ledjni (RGB-подсветка) | ${led_perm:-нет} |"
    echo "| Температура sun-ths | ${tdev:-нет} → $(scale "${tval:-}") °C |"
    echo "| Влажность sun-hum | ${hdev:-нет} → $(scale "${hval:-}") % |"
    echo "| ИК-приёмник fdd70030.pwm | ${irdev:-нет} |"
    echo "| Последовательные порты | $(grep -oE '/dev/ttyS[0-9]+' "$d/dev-nodes.txt" | tr '\n' ' ') (RS485: ttyS5, ttyS9 по документации) |"
    echo "| Права ttyS5 / ttyS9 | $(grep -E 'ttyS5$' "$d/dev-nodes.txt" | awk '{print $1}') / $(grep -E 'ttyS9$' "$d/dev-nodes.txt" | awk '{print $1}') |"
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
  # открытые TCP-порты
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; [[ "$ROOT" != none ]] && rsh 'cat /proc/net/tcp /proc/net/tcp6'; } \
    | awk '$4=="0A" {split($2,x,":"); print x[2]}' | sort -u \
    | while read -r h; do printf '%d ' "0x$h"; done > "$d/listen-ports.txt"
  local ports eui=""; ports=$(cat "$d/listen-ports.txt")
  if [[ " $ports " == *" 1883 "* ]] && have mosquitto_sub && [[ -n "$ip" ]]; then
    echo "  Слушаю MQTT панели 15 с (gw/#)…"
    timeout 15 mosquitto_sub -h "$ip" -p 1883 -t 'gw/#' -v > "$d/zigbee-mqtt.txt" 2>&1
    eui=$(grep -m1 -oE '^gw/[0-9A-Fa-f]{16}' "$d/zigbee-mqtt.txt" | cut -d/ -f2)
  fi
  local otbr; otbr=$(curl -s -m 3 "http://$ip:8081/node/state" 2>/dev/null)
  {
    echo "| Процессы радио | $(awk '{print $2}' "$d/radio-procs.txt" | sort -u | tr '\n' ' ') |"
    echo "| Zigbee-модуль (EFR32) | $(grep -m1 -E 'lmiot|efr32|Z3Gateway' "$d/radio-procs.txt" | awk '{$1=$2=""; sub(/^ +/,""); print}') |"
    echo "| Открытые TCP-порты | $ports |"
    echo "| MQTT 1883 на панели | $([[ " $ports " == *" 1883 "* ]] && echo открыт || echo закрыт) |"
    echo "| Zigbee-шлюз EUI64 (gw/…) | ${eui:-не найден (нужен mosquitto_sub и активный шлюз)} |"
    echo "| OpenThread REST :8081 | ${otbr:-нет ответа} |"
  } >> "$S"
  # выводы
  {
    echo
    echo "## Выводы"
    [[ -n "$gpio_perm" ]] && echo "- Реле/IO: /dev/gpio_control есть ($gpio_perm). Карта: IO-1=GPIO0, IO-2=GPIO1, реле=GPIO2 и GPIO3."
    [[ "$ROOT" != none ]] && echo "- Root доступен ($ROOT): возможен полный бэкап по сети и мосты к RS485/Zigbee." \
                          || echo "- Root нет: полный бэкап только в режиме Loader по USB."
    [[ -n "$tval" ]] && echo "- Датчик климата отвечает. Масштаб: $( (( ${tval:-0} > 200 )) && echo 'сотые доли (÷100)' || echo 'целые единицы')."
    [[ -n "$irdev" ]] && echo "- ИК-приёмник есть ($irdev): кнопки пульта приходят как клавиши Android (DPAD 19–22, OK 66)."
    grep -qE 'lmiot|efr32|Z3Gateway' "$d/radio-procs.txt" && echo "- Zigbee: модуль EFR32 на $(grep -m1 -oE '/dev/tty[A-Za-z0-9]+' "$d/radio-procs.txt") ($(grep -m1 -oE -- '-b +[0-9]+' "$d/radio-procs.txt" | awk '{print $2}') бод), служба «zigbee». Подробности: меню 4 → 4."
    [[ -n "$eui" ]] && echo "- Встроенный Zigbee-шлюз Silicon Labs отвечает по MQTT: топики gw/$eui/…"
    [[ -z "$pa" ]] && echo "- Panel Assistant не установлен: меню 3 → 4."
  } >> "$S"
  tar -C "$WORKDIR" -czf "$d.tar.gz" "$(basename "$d")"
  ln -sfn "$d" "$WORKDIR/diag-latest"
  echo; cat "$S"; echo
  ok "Отчёт: $S"; ok "Архив для поддержки: $d.tar.gz (без файлов прошивки)"
}

zigbee_info() { # zigbee_info [папка] — подробности о встроенном Zigbee-шлюзе (EFR32, служба zigbee)
  connect_panel || return
  detect_root
  local d="${1:-$WORKDIR/zigbee-$(stamp)}"; mkdir -p "$d"
  local Z="$d/zigbee.md" cmd pid tty baud exe svc rcs f conn
  say "Zigbee-шлюз → $d"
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
  # TCP-соединения шлюза с MQTT-портом 1883 (0x075B), любые состояния
  conn=$({ ash 'cat /proc/net/tcp /proc/net/tcp6'; [[ "$ROOT" != none ]] && rsh 'cat /proc/net/tcp /proc/net/tcp6'; } \
         | awk '$3 ~ /:075B$/ || $2 ~ /:075B$/ {print $2, $3, $4}' | sort -u)
  {
    echo "# Zigbee-шлюз SMT156 — $(date '+%F %T')"
    echo
    echo "| Параметр | Значение |"
    echo "| --- | --- |"
    echo "| Служба init «zigbee» | ${svc:-нет} |"
    echo "| Процесс | ${cmd:-не найден} (PID ${pid:-—}) |"
    echo "| UART модуля | ${tty:-?}, ${baud:-?} бод |"
    echo "| Права UART | $(ash ls -l "${tty:-/dev/null}" | awk '{print $1, $3":"$4}') |"
    echo "| Соединения с :1883 | ${conn:-нет (брокера на панели нет или шлюз не подключается)} |"
    echo
    echo "## zigbee.sh"; echo '```sh'; cat "$d/zigbee.sh.txt"; echo '```'
    echo "## init .rc"; echo '```'; cat "$d/init-rc.txt"; echo '```'
    echo "## Строки из бинарника шлюза (MQTT, версии, пути)"; echo '```'; head -120 "$d/gateway-strings.txt" 2>/dev/null; echo '```'
    [[ -s "$d/gateway-fds.txt" ]] && { echo "## Открытые файлы шлюза"; echo '```'; cat "$d/gateway-fds.txt"; echo '```'; }
    [[ -s "$d/files.txt" ]] && { echo "## Файлы"; echo '```'; cat "$d/files.txt"; echo '```'; }
  } > "$Z"
  ok "UART: ${tty:-?} @ ${baud:-?}, служба zigbee: ${svc:-?}"
  if yes_no "Послушать 127.0.0.1:1883 на панели 25 с — поймать подключение шлюза к MQTT (ничего не меняет)?"; then
    ash 'rm -f /data/local/tmp/mqtt-connect.bin; timeout 25 toybox nc -s 127.0.0.1 -p 1883 -l > /data/local/tmp/mqtt-connect.bin 2>/dev/null; ls -l /data/local/tmp/mqtt-connect.bin'
    a pull /data/local/tmp/mqtt-connect.bin "$d/mqtt-connect.bin" >/dev/null 2>&1
    if [[ -s "$d/mqtt-connect.bin" ]]; then
      { echo "## Пакет MQTT CONNECT от шлюза"; echo '```'; od -A x -t x1z -v "$d/mqtt-connect.bin" | head -20; echo '```'; } >> "$Z"
      ok "Шлюз подключается к MQTT-брокеру на 127.0.0.1:1883 (пакет сохранён)"
    else warn "За 25 с подключений к 127.0.0.1:1883 не было"; fi
  fi
  echo; cat "$Z" | head -40; echo "…"
  ok "Отчёт: $Z"
}

install_vendor_test_app() {
  connect_panel || return
  local apk; apk=$(ask "Путь к smt-demo.apk (из архива производителя: smt-demo/app/release/smt-demo.apk)")
  apk="${apk/#\~/$HOME}"; [[ -f "$apk" ]] || { err "Файл не найден"; return 1; }
  a install -r "$apk" && ok "Установлено приложение «smt-test». На панели: External interface — реле, IO, IR, RS-485; LED; Temperature and humidity."
  echo "Чтобы удалить после проверки: adb uninstall com.elc.smt_test"
}

menu_diag() {
  echo "${B}4. Диагностика SMT156${N}"
  echo "  1) Полная диагностика (отчёт summary.md + архив)"
  echo "  2) Установить тестовое приложение производителя smt-demo.apk (проверка реле/IO/IR/RS485/LED)"
  echo "  3) Показать события ввода в реальном времени (ИК-пульт, датчики) — Ctrl+C для выхода"
  echo "  4) Zigbee: подробности о встроенном шлюзе (UART, служба, MQTT)"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) diagnostics ;;
    2) install_vendor_test_app ;;
    3) connect_panel && adb -s "$SERIAL" shell getevent -lt ;;
    4) zigbee_info ;;
    *) return ;;
  esac
}

# =============================================================================
#  6. ZIGBEE → HOME ASSISTANT
#  Встроенный модуль EFR32 (/dev/ttyS6, 115200, ASH с XON/XOFF). Служба init «zigbee»
#  запускает /system/bin/zigbee.sh → /data/vensi/lmiot-efr32 (копия /system/xbin/lmiot-efr32).
#  Режим ZHA: копия в /data/vensi заменяется сценарием-мостом TTY↔TCP 6638 (toybox nc),
#  /system не меняется. Откат — вернуть оригинал и перезапустить службу.
# =============================================================================
ZB_DIR=/data/vensi
ZB_BIN=$ZB_DIR/lmiot-efr32
ZB_TTY=/dev/ttyS6
ZB_PORT=6638
ZB_MARK="SMT156-ZIGBEE-BRIDGE"

zb_need_root() {
  connect_panel || return 1
  detect_root
  [[ "$ROOT" != none ]] || { err "Нужен root (su). На этой прошивке он есть — проверьте подключение."; return 1; }
}

zb_mode() { # bridge | vendor | none
  local head; head=$(rsh "head -c 300 $ZB_BIN 2>/dev/null" | tr -d '\0')
  if grep -q "$ZB_MARK" <<<"$head"; then echo bridge
  elif [[ -n "$head" ]]; then echo vendor
  else echo none; fi
}

zb_listening() { # порт 6638 (0x19EE) в LISTEN?
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; rsh 'cat /proc/net/tcp /proc/net/tcp6'; } 2>/dev/null \
    | awk '$4=="0A" && $2 ~ /:19EE$/ {f=1} END {exit !f}'
}

zb_status() {
  zb_need_root || return
  say "Состояние Zigbee"
  local ip; ip=$(panel_ip)
  echo "Служба zigbee:     $(ash getprop init.svc.zigbee)"
  echo "Режим:             $(case $(zb_mode) in bridge) echo 'мост для ZHA (шлюз производителя отключён)';; vendor) echo 'шлюз производителя (lmiot-efr32)';; *) echo 'файла шлюза нет';; esac)"
  echo "Процессы:          $(ash 'ps -A -o PID,ARGS' | grep -E 'lmiot|nc -L|zigbee' | grep -v grep | sed 's/^ *//' | tr '\n' ';')"
  if zb_listening; then ok "Порт $ZB_PORT слушается на панели"
    if timeout 3 bash -c "</dev/tcp/$ip/$ZB_PORT" 2>/dev/null; then ok "Порт $ip:$ZB_PORT доступен с этого ПК"
    else warn "С ПК порт $ip:$ZB_PORT не открывается (сеть/фаервол?)"; fi
  else echo "Порт $ZB_PORT: не слушается"; fi
  [[ -n "$(rsh "ls $ZB_BIN.orig 2>/dev/null")" ]] && echo "Резервная копия шлюза: $ZB_BIN.orig"
  echo "Скорость моста:    $(rsh "cat $ZB_DIR/bridge.conf 2>/dev/null" | sed -n 's/^BAUD=//p' | grep . || echo 115200)"
  echo "Клиентов на порту: $(zb_clients)"
}

zb_enable_bridge() {
  zb_need_root || return
  say "Мост Zigbee для ZHA: EFR32 $ZB_TTY ↔ TCP $ZB_PORT"
  if ! ash 'toybox nc --help 2>&1' | grep -q -- '-L'; then
    err "В toybox на панели нет nc с ключом -L — мост этим способом не поднять."; return 1; fi
  cat <<EOF
Что произойдёт:
  • шлюз производителя lmiot-efr32 будет остановлен и больше не запустится;
    его копия сохранится как $ZB_BIN.orig, оригинал в /system/xbin не трогается;
  • служба zigbee при каждой загрузке будет запускать мост $ZB_TTY ↔ TCP-порт $ZB_PORT;
  • устройства, сопряжённые с приложением производителя, скорее всего придётся сопрячь заново в ZHA;
  • порт $ZB_PORT открыт в локальной сети без пароля — держите панель в доверенной сети/VLAN.
Откат: меню 6 → 3.
EOF
  yes_no "Продолжить?" || return
  local bridge conn b1 b2
  bridge=$(cat <<EOF
#!/system/bin/sh
# $ZB_MARK — установлен smt156.sh $(date +%F)
# Мост Zigbee EFR32 ($ZB_TTY, 115200, ASH/XON-XOFF) ↔ TCP $ZB_PORT для ZHA (socket://IP:$ZB_PORT).
# Запускается службой init «zigbee» вместо lmiot-efr32. Откат: вернуть $ZB_BIN.orig.
rm -f $ZB_DIR/bridge-conn.pid
while :; do
  BAUD=115200; [ -f $ZB_DIR/bridge.conf ] && . $ZB_DIR/bridge.conf   # скорость меняет smt156.sh (меню 6 → 8)
  stty -F $ZB_TTY \$BAUD raw -echo -ixon -ixoff -crtscts 2>/dev/null
  echo "\$(date) bridge start baud=\$BAUD" >> $ZB_DIR/bridge.log
  toybox nc -L -p $ZB_PORT $ZB_DIR/zigbee-bridge-conn.sh >> $ZB_DIR/bridge.log 2>&1
  sleep 3
done
EOF
)
  conn=$(cat <<EOF
#!/system/bin/sh
# $ZB_MARK: обработчик одного TCP-соединения (stdin/stdout = сокет)
PF=$ZB_DIR/bridge-conn.pid
if [ -f \$PF ]; then                          # закрыть «зависшее» прежнее соединение,
  P=\$(cat \$PF)                                # только если это наш cat $ZB_TTY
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
  if zb_listening; then ok "Мост работает: порт $ZB_PORT"
  else err "Порт $ZB_PORT не слушается. Лог: adb shell su 0 cat $ZB_DIR/bridge.log"; return 1; fi
  local ip; ip=$(panel_ip)
  cat <<EOF

${B}Подключение в Home Assistant (ZHA):${N}
  Настройки → Устройства и службы → Добавить интеграцию → Zigbee Home Automation
  → «Ввести вручную» (Enter manually)
     Тип радио:            EZSP (Silicon Labs)
     Путь к порту:         socket://$ip:$ZB_PORT
     Скорость:             115200
     Управление потоком:   software
  Если ZHA найдёт сеть на модуле — можно оставить её или создать новую.
  Устройства из приложения производителя, скорее всего, придётся сопрячь заново.
  Совет: закрепите IP $ip за панелью в роутере и используйте Ethernet.
EOF
}

zb_restore_vendor() {
  zb_need_root || return
  local mode; mode=$(zb_mode)
  [[ "$mode" == vendor ]] && { ok "Уже стоит шлюз производителя"; return 0; }
  confirm_word "Вернуть заводской Zigbee-шлюз lmiot-efr32 (ZHA потеряет связь с модулем)?" || return
  rsh "
    setprop ctl.stop zigbee; sleep 1; pkill -f 'nc -L -p $ZB_PORT'; pkill -f zigbee-bridge-conn; pkill -f 'cat $ZB_TTY'
    if [ -f $ZB_BIN.orig ]; then mv -f $ZB_BIN.orig $ZB_BIN; else rm -f $ZB_BIN; fi
    rm -f $ZB_DIR/zigbee-bridge-conn.sh $ZB_DIR/bridge-conn.pid $ZB_DIR/bridge.conf
    setprop ctl.start zigbee
  " >/dev/null
  sleep 5
  if ash 'ps -A -o ARGS' | grep -q '[l]miot-efr32'; then ok "Шлюз производителя снова запущен"
  else warn "lmiot-efr32 пока не виден — подождите 10 с или перезагрузите панель."; fi
  echo "В Home Assistant удалите интеграцию ZHA, если она больше не нужна."
}

zb_mqtt_help() { # режим MQTT: оставить шлюз производителя
  local eui="" f
  f=$(ls -1t "$WORKDIR"/zigbee-*/mqtt-connect.bin "$WORKDIR"/diag-latest/zigbee/mqtt-connect.bin 2>/dev/null | head -1)
  [[ -n "$f" ]] && eui=$(strings -n 6 "$f" | grep -m1 -oE 'gw[0-9A-F]{16}' | cut -c3-)
  eui=${eui:-"<EUI64>"}
  cat <<EOF
${B}Режим MQTT (шлюз производителя остаётся):${N}
Шлюз lmiot-efr32 — MQTT-клиент: tcp://localhost:1883, логин lmiot / пароль lmiot-os3124,
client-id gw$eui, топики gw/$eui/… (commands, devices, devicejoined, deviceleft,
devicestatechange, zclresponse, heartbeat). Брокера на панели нет — его нужно поднять:

  1) На панели: Termux (F-Droid) → pkg install mosquitto
  2) ~/mosquitto.conf:
       listener 1883 127.0.0.1
       allow_anonymous true
       connection ha
       address <IP Home Assistant>:1883
       remote_username <MQTT-пользователь HA>
       remote_password <пароль>
       topic gw/# both 0
  3) mosquitto -c ~/mosquitto.conf  (автозапуск — Termux:Boot)
  4) В HA: Инструменты разработчика → MQTT → подписка gw/#; команды — mqtt.publish в
     gw/$eui/commands, например {"commands":[{"command":"plugin network-creator-security open-network"}]}

Это низкоуровневое управление без готовых сущностей. Для обычной работы с Zigbee в HA
рекомендуется режим ZHA (пункт 2).
EOF
}

# ---------------------------------------------------------- прошивка модуля EFR32
ZB_FW_DIR="$WORKDIR/zigbee-fw"

zb_set_baud() { # zb_set_baud <скорость> — скорость UART моста (перезапуск моста)
  local baud="$1"
  rsh "echo BAUD=$baud > $ZB_DIR/bridge.conf; pkill -f 'nc -L -p $ZB_PORT'; [ -f $ZB_DIR/bridge-conn.pid ] && kill \$(cat $ZB_DIR/bridge-conn.pid) 2>/dev/null; true" >/dev/null
  local i; for i in 1 2 3 4 5 6 7 8; do sleep 1; zb_listening && { ok "Мост: $ZB_TTY на $baud бод"; return 0; }; done
  err "Мост не поднялся после смены скорости"; return 1
}

zb_clients() { # число установленных TCP-соединений с портом 6638 (например, ZHA)
  { ash 'cat /proc/net/tcp /proc/net/tcp6'; rsh 'cat /proc/net/tcp /proc/net/tcp6'; } 2>/dev/null \
    | awk '$4=="01" && $2 ~ /:19EE$/ {print $3}' | sort -u | wc -l
}

usf_ensure() { # universal-silabs-flasher в изолированном окружении pipx
  [[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || PATH="$HOME/.local/bin:$PATH"   # сюда pipx кладёт команды
  have universal-silabs-flasher && return 0
  warn "universal-silabs-flasher не установлен."
  echo "  Он будет установлен через pipx — в отдельное виртуальное окружение Python"
  echo "  (~/.local/share/pipx/venvs/universal-silabs-flasher), без sudo и без изменения системного Python."
  if ! have pipx; then
    yes_no "pipx не найден. Установить его (sudo pacman -S python-pipx)?" || return 1
    sudo pacman -S --needed python-pipx || return 1
  fi
  yes_no "Установить universal-silabs-flasher через pipx?" || return 1
  pipx install universal-silabs-flasher || { err "Установка не удалась"; return 1; }
  hash -r
  have universal-silabs-flasher && ok "Установлено: $(command -v universal-silabs-flasher)" \
    || { err "Команда не найдена после установки — выполните «pipx ensurepath» и перезапустите терминал."; return 1; }
}

usf_has() { # usf_has <подкоманда|-> <ключ> — поддерживает ли установленная версия ключ
  local sub="$1"; [[ "$sub" == - ]] && sub=""
  universal-silabs-flasher $sub --help 2>&1 | grep -q -- "$2"
}
usf_global() { # глобальные ключи под установленную версию
  usf_has - --bootloader-baudrate && printf '%s\n' --bootloader-baudrate 115200
  return 0
}

zb_flash_ready() { # общие проверки перед probe/flash
  zb_need_root || return 1
  [[ "$(zb_mode)" == bridge ]] || { err "Сначала включите мост (меню 6 → 2): прошивка идёт через него."; return 1; }
  usf_ensure || return 1
  if (( $(zb_clients) > 0 )); then
    warn "К порту $ZB_PORT уже подключён клиент (скорее всего ZHA)."
    echo "  Отключите ZHA: Настройки → Устройства и службы → Zigbee Home Automation → ⋮ → Отключить."
    echo "  Иначе ZHA переподключится посреди прошивки и сорвёт её."
    yes_no "ZHA отключена, продолжить?" || return 1
  fi
  mkdir -p "$ZB_FW_DIR"
}

zb_probe() {
  zb_flash_ready || return
  local ip out; ip=$(panel_ip); out="$ZB_FW_DIR/probe-$(stamp).txt"
  zb_set_baud 115200 || return
  say "Определяю модуль и прошивку (universal-silabs-flasher probe)"
  mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" probe 2>&1 | tee "$out"
  say "Ищу на панели заводские образы прошивки модуля (.gbl/.ebl)"
  local files f
  files=$(rsh "find /system /vendor /odm /product /system_ext /data -maxdepth 6 -type f \( -iname '*.gbl' -o -iname '*.ebl' -o -iname '*efr32*.s37' -o -iname '*ncp*.hex' \) 2>/dev/null | head -40")
  if [[ -n "$files" ]]; then
    mkdir -p "$ZB_FW_DIR/vendor"
    for f in $files; do
      rexec_out "cat '$f'" > "$ZB_FW_DIR/vendor/$(basename "$f")" && ok "Сохранён заводской образ: $f"
    done
  else
    warn "Заводского образа прошивки модуля на панели не найдено."
    echo "    Считать прошивку из чипа через загрузчик нельзя — без заводского .gbl вернуть"
    echo "    исходную прошивку можно только у производителя (ELC/lmiot) или программатором SWD."
  fi
  echo
  echo "Что определилось:"; grep -iE 'detected|application|version|bootloader|ezsp|spinel|cpc' "$out" | sed 's/^/    /' | tail -8
  echo
  echo "Точный чип и модуль надёжнее всего определить по маркировке: снимите заднюю крышку и"
  echo "сфотографируйте радиомодуль (EFR32MG21/MG24/MG13…, производитель модуля)."
  ok "Отчёт: $out"
}

zb_fw_meta() { # zb_fw_meta <файл> → «тип скорость»
  local f="$1" meta type baud
  meta=$(universal-silabs-flasher dump-gbl-metadata --firmware "$f" 2>/dev/null)
  type=$(grep -oE 'ncp-uart-(hw|sw)|rcp-uart-802154|ot-rcp|zigbee-router|router|ncp-spi|rcp-spi' <<<"$meta $(basename "$f")" | head -1)
  baud=$(grep -oE "baudrate['\"]?[=:] *[0-9]+" <<<"$meta" | grep -oE '[0-9]+$' | head -1)
  [[ -z "$baud" ]] && baud=$(grep -oE '(57600|115200|230400|460800|921600)' <<<"$(basename "$f")" | head -1)
  echo "${type:-unknown} ${baud:-115200}"
  printf '%s\n' "$meta" > "$f.meta.txt"
}

zb_flash_file() { # zb_flash_file [файл .gbl]
  zb_flash_ready || return
  local f="${1:-}"; [[ -z "$f" ]] && f=$(ask "Путь к файлу прошивки .gbl")
  f="${f/#\~/$HOME}"; [[ -f "$f" ]] || { err "Файл не найден: $f"; return 1; }
  [[ "$f" == *.gbl ]] || { err "Нужен файл .gbl (образ для загрузчика Gecko)"; return 1; }
  local meta type baud flow extra=()
  meta=$(zb_fw_meta "$f"); type=${meta% *}; baud=${meta#* }
  say "Прошивка: $(basename "$f")"
  echo "Тип: $type, скорость UART приложения: $baud"
  sed 's/^/    /' "$f.meta.txt" | head -12

  # --- проверки и предупреждения
  local risky=0
  case "$type" in
    ncp-uart-sw) flow=software; ok "Zigbee NCP с программным управлением потоком — как у заводской прошивки" ;;
    ncp-uart-hw) flow=hardware; risky=1
      warn "Zigbee NCP с АППАРАТНЫМ управлением потоком (RTS/CTS). Заводская прошивка модуля работает с XON/XOFF:"
      warn "линии RTS/CTS между модулем и процессором, вероятно, не разведены. Тогда модуль замолчит,"
      warn "и вернуть его можно будет только программатором SWD." ;;
    ot-rcp|rcp-uart-802154) flow=hardware; risky=1
      warn "Прошивка Thread/Multi-PAN RCP: ZHA с ней работать не будет."
      warn "Для HA нужен OpenThread Border Router с network_device = IP:$ZB_PORT — для RCP по TCP"
      warn "это официально не поддерживаемый, нестабильный режим (задержки сети ломают протокол Spinel)."
      warn "Сборки RCP обычно требуют RTS/CTS — те же риски, что выше." ;;
    *) risky=1; warn "Тип прошивки не определён — убедитесь, что это образ именно для этого модуля." ;;
  esac
  local cross=0; [[ "$type" == ot-rcp || "$type" == rcp-uart-802154 ]] && cross=1
  if grep -qiE 'zbdongle|sonoff|skyconnect|yellow|slzb|zb-gw|ihost|mgm24|smlight|tubes' <<<"$(basename "$f")"; then
    risky=1; cross=1
    warn "Файл собран для ДРУГОГО устройства ($(grep -oiE 'zbdongle[a-z]*|sonoff[a-z0-9]*|skyconnect|yellow|slzb-[0-9a-z]+|zb-gw[0-9]+|ihost|mgm24[a-z0-9]*|smlight|tubes' <<<"$(basename "$f")" | head -1))."
    warn "Совпадения чипа (EFR32MG21/MG24…) недостаточно: важна разводка UART (TX/RX, RTS/CTS), кварц,"
    warn "усилитель. При несовпадении модуль перестанет отвечать — восстановление только через SWD."
  fi
  if (( cross )); then
    if usf_has flash --allow-cross-flashing; then extra+=(--allow-cross-flashing)
    else warn "Ваша версия universal-silabs-flasher не знает --allow-cross-flashing — смена типа прошивки может быть отклонена."; fi
  fi
  if ! ls "$ZB_FW_DIR"/vendor/*.gbl >/dev/null 2>&1; then
    warn "Заводского образа модуля нет (меню 6 → 5 его ищет): вернуть исходную прошивку будет нечем."
    [[ -n "$(zb_latest_profile)" ]] || warn "Профиль модуля не снят — сначала меню 6 → 5."
  fi
  echo "Если запись прервётся (обрыв сети), загрузчик Gecko останется — прошивку можно повторить."
  echo "Опасна не прерванная, а записанная НЕПОДХОДЯЩАЯ прошивка."
  (( risky )) && { yes_no "Я понимаю риск и знаю, что прошивка подходит к модулю панели. Продолжить?" || return; }
  if usf_has flash --allow-downgrades; then
    yes_no "Разрешить понижение версии (если прошивка старее текущей)?" && extra+=(--allow-downgrades)
  fi
  confirm_word "Записать $(basename "$f") в Zigbee-модуль панели?" || return

  local ip log; ip=$(panel_ip); log="$ZB_FW_DIR/flash-$(stamp).log"
  zb_set_baud 115200 || return
  say "Прошивка через socket://$ip:$ZB_PORT (не выключайте панель и сеть)"
  local g; mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" \
    flash --firmware "$f" "${extra[@]}" 2>&1 | tee "$log"
  local rc=${PIPESTATUS[0]}
  zb_set_baud "$baud"
  if (( rc == 0 )); then ok "Прошивка записана. Мост переключён на $baud бод."
  else
    err "universal-silabs-flasher завершился с ошибкой (лог: $log)."
    echo "  Если модуль остался в загрузчике — повторите прошивку (меню 6 → 6)."
    return 1
  fi
  case "$type" in
    ncp-uart-*) cat <<EOF

ZHA: Zigbee Home Automation → настроить заново / «Перенастроить радио»:
  EZSP, socket://$ip:$ZB_PORT, скорость $baud, управление потоком: $flow
Затем включите интеграцию ZHA обратно.
EOF
    ;;
    ot-rcp|rcp-uart-802154) cat <<EOF

Thread: в HAOS приложение OpenThread Border Router → Конфигурация:
  network_device: $ip:$ZB_PORT, device: /dev/ttyS3 (заглушка), baudrate: $baud, flow_control по прошивке.
Режим экспериментальный; при нестабильной работе используйте отдельный Thread-модуль у HAOS.
EOF
    ;;
  esac
}

zb_fw_catalog() { # скачать прошивку из релизов darkxst/silabs-firmware-builder
  need curl "sudo pacman -S curl" || return
  need python3 "sudo pacman -S python" || return
  local repo="darkxst/silabs-firmware-builder" kw list n sel url name
  kw=$(ask "Устройство (часть имени файла: zbdonglee — Sonoff ZBDongle-E MG21, mg24, skyconnect…)" "zbdonglee")
  say "Последний релиз $repo"
  list=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" | python3 -c '
import json,sys
d=json.load(sys.stdin); kw=sys.argv[1].lower()
print("#", d.get("tag_name",""))
for a in d.get("assets",[]):
    n=a["name"]
    if n.endswith(".gbl") and kw in n.lower(): print(n, a["browser_download_url"])' "$kw") \
    || { err "Не удалось получить список релизов (нет сети или лимит GitHub API)"; return 1; }
  echo "Релиз: $(head -1 <<<"$list" | cut -c3-)"
  mapfile -t rows < <(tail -n +2 <<<"$list")
  ((${#rows[@]})) || { err "Файлов с «$kw» нет. Список: https://github.com/$repo/releases"; return 1; }
  n=1; for r in "${rows[@]}"; do printf '  %2d) %s\n' "$n" "${r%% *}"; ((n++)); done
  echo "  ncp-uart-hw/sw — Zigbee (ZHA); ot-rcp — Thread; rcp-uart-802154 — Multi-PAN (не рекомендуется)"
  sel=$(ask "Номер файла")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#rows[@]} )) || { err "Неверный выбор"; return 1; }
  name=${rows[sel-1]%% *}; url=${rows[sel-1]#* }
  mkdir -p "$ZB_FW_DIR"
  curl -fL "$url" -o "$ZB_FW_DIR/$name" || { err "Загрузка не удалась"; return 1; }
  sha256sum "$ZB_FW_DIR/$name" | tee "$ZB_FW_DIR/$name.sha256"
  ok "Скачано: $ZB_FW_DIR/$name"
  warn "Это сборка для устройства «$kw», а не для модуля панели — она только сохраняется, не записывается."
  zb_fw_compare "$ZB_FW_DIR/$name"
  echo "Записать проверенный образ можно в меню 6 → 6 (свой файл .gbl)."
}

# ------------------------------------------- бэкап прошивки/параметров модуля EFR32
pyloop_cli() { # pyloop_cli <команда pipx> <аргументы> — запуск с обходом Python 3.14 (get_event_loop() без цикла — ошибка)
  local bin py; bin=$(command -v "$1") || return 127; shift
  py="$(dirname "$(readlink -f "$bin")")/python"                     # python окружения pipx
  [[ -x "$py" ]] || py=$(head -1 "$bin" | sed -n 's/^#! *\([^ ]*python[^ ]*\).*/\1/p')
  [[ -n "$py" && -x "$py" ]] || { "$bin" "$@"; return; }
  "$py" -c 'import asyncio, runpy, sys
asyncio.set_event_loop(asyncio.new_event_loop())   # Python 3.14+: цикл не создаётся сам
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$bin" "$@"
}
bellows_cli() { pyloop_cli bellows "$@"; }

bellows_failed() { # bellows_failed <лог> — объяснить типичные ошибки bellows
  grep -q 'no current event loop' "$1" && {
    warn "bellows не запускается на Python $("$(dirname "$(readlink -f "$(command -v bellows)")")/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null) даже с обходом."
    echo "  Поставьте его на Python 3.13: pipx reinstall --python python3.13 bellows  (python313 из AUR)"; return; }
  grep -qiE 'timeout|timed out|connection refused|no route' "$1" && warn "Нет связи с модулем: проверьте мост (меню 6 → 1) и что ZHA отключена."
}

zb_latest_profile() { ls -1dt "$ZB_FW_DIR"/module-* 2>/dev/null | head -1; }

zb_find_vendor_fw() { # zb_find_vendor_fw <папка отчёта> — искать заводской .gbl/.ebl на панели
  local d="$1" files f tmp found=0
  mkdir -p "$ZB_FW_DIR/vendor"
  echo "  а) по имени файла"
  files=$(rsh "find /system /vendor /odm /product /system_ext /data /sdcard -maxdepth 8 -type f \( -iname '*.gbl' -o -iname '*.ebl' -o -iname '*efr32*.s37' -o -iname '*efr32*.hex' -o -iname '*ncp*.hex' -o -iname '*ncp*.bin' \) 2>/dev/null | head -40")
  echo "  б) по сигнатуре в начале файла (GBL eb17a603, EBL 0000008c) — до минуты"
  files+=$'\n'$(rsh 'for f in $(find /system /vendor /odm /product /system_ext /data/vensi /data/local /sdcard -xdev -type f -size +20k -size -3000k 2>/dev/null); do h=$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d " \n"); case "$h" in eb17a603|0000008c) echo "$f";; esac; done | head -20')
  for f in $(sort -u <<<"$files"); do
    rexec_out "cat '$f'" > "$ZB_FW_DIR/vendor/$(basename "$f")" && { ok "Найден и сохранён: $f"; found=1; }
  done
  echo "  в) внутри APK приложений производителя"
  need unzip "sudo pacman -S unzip" || return
  tmp=$(mktemp -d)
  local line pkg apk
  while read -r line; do
    apk=${line#package:}; apk=${apk%=*}; pkg=${line##*=}
    [[ "$pkg" =~ vensi|lmiot|elc|zig|gateway|smart|home|panel ]] || ash pm list packages -3 | grep -qx "package:$pkg" || continue
    rexec_out "cat '$apk'" > "$tmp/a.apk" 2>/dev/null || continue
    unzip -l "$tmp/a.apk" 2>/dev/null | awk '{print $NF}' | grep -iE '\.(gbl|ebl|s37)$|(efr32|ncp|zigbee).*\.(bin|hex)$' | while read -r f; do
      unzip -p "$tmp/a.apk" "$f" > "$ZB_FW_DIR/vendor/${pkg}__$(basename "$f")" && echo "  ${G}найден${N} $f в $pkg"
    done && ls "$ZB_FW_DIR/vendor/${pkg}__"* >/dev/null 2>&1 && found=1
  done < <(ash pm list packages -f)
  rm -rf "$tmp"
  if (( found )); then ok "Образы сохранены в $ZB_FW_DIR/vendor/ — их можно записать обратно (меню 6 → 6)."
  else
    warn "Заводского образа прошивки модуля на панели нет (ни по имени, ни по сигнатуре, ни внутри APK)."
    echo "  Оставшиеся способы получить прошивку «как есть»: SWD-программатор (см. module-profile.md)"
    echo "  или запросить файл .gbl у производителя (ELC / разработчик шлюза lmiot)."
  fi
}

zb_fw_backup() { # всё, что можно снять с модуля без вскрытия панели
  zb_flash_ready || return
  local ip d; ip=$(panel_ip); d="$ZB_FW_DIR/module-$(stamp)"; mkdir -p "$d"
  zb_set_baud 115200 || return
  say "1/4 Прошивка и конфигурация стека (universal-silabs-flasher probe)"
  local g; mapfile -t g < <(usf_global)
  universal-silabs-flasher --device "socket://$ip:$ZB_PORT" "${g[@]}" probe 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | tee "$d/probe.txt"

  say "2/4 Сеть Zigbee: сведения (bellows) и бэкап сети (zigpy-cli)"
  if ! have bellows; then
    echo "  bellows показывает сведения о сети: роль, канал, PAN ID, EUI64 координатора."
    yes_no "Установить bellows через pipx (отдельное окружение, без sudo)?" && { have pipx || sudo pacman -S --needed python-pipx; pipx install bellows; hash -r; }
  fi
  if have bellows; then
    local bo=(-d "socket://$ip:$ZB_PORT" -b 115200)
    bellows_cli --help 2>&1 | grep -q -- '--flow-control' && bo+=(--flow-control software)
    if bellows_cli "${bo[@]}" info > "$d/bellows-info.txt" 2>&1; then ok "bellows info → bellows-info.txt"
    else warn "bellows info: см. bellows-info.txt"; bellows_failed "$d/bellows-info.txt"; fi
  else warn "bellows не установлен — пропускаю сведения о сети."; fi

  # бэкап сети: в новых bellows команда backup удалена — её делает zigpy-cli
  if ! have zigpy; then
    echo "  Бэкап сети Zigbee (PAN ID, ключи, счётчики) делает zigpy-cli — с ним сеть переносится в ZHA"
    echo "  или на новую прошивку без повторного сопряжения устройств."
    yes_no "Установить zigpy-cli через pipx (отдельное окружение, без sudo)?" && { have pipx || sudo pacman -S --needed python-pipx; pipx install zigpy-cli; hash -r; }
  fi
  if have zigpy; then
    local zo=(radio --baudrate 115200) nb="$d/zigbee-network-backup.json"
    pyloop_cli zigpy radio --help 2>&1 | grep -q -- '--flow-control' && zo+=(--flow-control software)
    pyloop_cli zigpy "${zo[@]}" ezsp "socket://$ip:$ZB_PORT" backup "$nb" > "$d/zigpy-backup.log" 2>&1
    if python3 -I -c 'import json,sys; j=json.load(open(sys.argv[1])); sys.exit(0 if "network_key" in j else 1)' "$nb" 2>/dev/null; then
      chmod 600 "$nb"; ok "Бэкап сети Zigbee → zigbee-network-backup.json (секретно: ключ сети! никому не отправляйте)"
      rm -f "$d/zigpy-backup.log"
    else
      rm -f "$nb"; warn "Бэкап сети не получился — см. zigpy-backup.log"; bellows_failed "$d/zigpy-backup.log"
    fi
  else warn "zigpy-cli не установлен — бэкап сети пропущен."; fi

  say "3/4 Заводской образ прошивки модуля на панели: по имени, по сигнатуре GBL/EBL и внутри APK"
  zb_find_vendor_fw "$d"

  say "4/4 Профиль модуля"
  local ver ctune txp eui
  ver=$(grep -oE "version '[^']+'" "$d/probe.txt" | head -1 | cut -d"'" -f2)
  ctune=$(sed -n 's/^CONFIG_CTUNE_VALUE=//p' "$d/probe.txt")
  txp=$(sed -n 's/^CONFIG_TX_POWER_MODE=//p' "$d/probe.txt")
  eui=$(grep -oiE '([0-9a-f]{2}:){7}[0-9a-f]{2}' "$d/bellows-info.txt" 2>/dev/null | head -1)
  [[ -z "$eui" ]] && eui=$(strings -n 6 "$WORKDIR"/zigbee-*/mqtt-connect.bin 2>/dev/null | grep -m1 -oE 'gw[0-9A-F]{16}' | cut -c3-)
  {
    echo "# Профиль Zigbee-модуля SMT156 — $(date '+%F %T')"
    echo
    echo "| Параметр | Значение | Откуда |"
    echo "| --- | --- | --- |"
    echo "| Прошивка | EZSP NCP, EmberZNet ${ver:-?} | probe |"
    echo "| UART | $ZB_TTY, 115200 бод, программное управление потоком (XON/XOFF) | lmiot-efr32 -n 1 -b 115200 |"
    echo "| CTUNE (подстройка кварца) | ${ctune:-?} | probe (CONFIG_CTUNE_VALUE) |"
    echo "| TX power mode | ${txp:-?} | probe |"
    echo "| EUI64 | ${eui:-?} | bellows / MQTT-пакет шлюза |"
    echo "| Загрузчик Gecko | $(grep -q 'GECKO_BOOTLOADER' "$d/probe.txt" && grep -qi 'Detected ApplicationType.GECKO' "$d/probe.txt" && echo 'отвечает' || echo 'не опрошен (работает приложение — это нормально)') | probe |"
    echo "| Чип и модуль | ? — по маркировке на модуле | фото |"
    echo "| Выводы UART TX/RX, RTS/CTS, PTI, LNA/PA | ? — нужен дамп через SWD или документация модуля | — |"
    echo
    echo "## Конфигурация стека EmberZNet"
    echo '```'; grep -E '^CONFIG_' "$d/probe.txt"; echo '```'
    cat <<'EOT'

## Чего не хватает для сборки «Sonoff-подобной» прошивки под этот модуль

Через UART прочитать прошивку из EFR32 нельзя (у загрузчика Gecko нет команды чтения).
Чтобы перенести параметры в сборку silabs-firmware-builder, кроме данных выше нужны:
1. Чип: маркировка на модуле (EFR32MG21A020F768IM32 и т. п.).
2. Выводы UART (TX/RX), наличие RTS/CTS, PTI, управление LNA/PA — из документации модуля или из дампа флеш-памяти.
3. Полный дамп флеш-памяти (бэкап «как есть», с токенами и загрузчиком) — только через SWD:
   программатор J-Link / ST-Link / CMSIS-DAP к контактам SWCLK, SWDIO, GND, 3V3 (и RESET) модуля, затем
     commander readmem --device <чип> --region @mainflash --outfile efr32-full.bin   (Series 2; плюс @userdata — токены)
   или OpenOCD:  openocd -f interface/cmsis-dap.cfg -f target/efm32s2.cfg -c "init; dump_image efr32-full.bin 0x0 0x100000; exit"
   (размер — по объёму флеш-памяти чипа; если включена защита от отладки, чтение невозможно).
С таким дампом прошивку можно восстановить один в один и выяснить настройку выводов.
EOT
  } > "$d/module-profile.md"
  ok "Профиль: $d/module-profile.md"
  sed -n '3,12p' "$d/module-profile.md"
}

zb_fw_compare() { # zb_fw_compare <файл .gbl> — сравнить образ с профилем модуля
  local f="$1" p meta type baud mver fver target
  p=$(zb_latest_profile)
  [[ -n "$p" ]] || { warn "Профиля модуля ещё нет — сначала меню 6 → 5."; return 1; }
  usf_ensure || return 1
  meta=$(zb_fw_meta "$f"); type=${meta% *}; baud=${meta#* }
  fver=$(grep -oE '"(ezsp_version|sdk_version)": *"[^"]*"' "$f.meta.txt" | head -1 | cut -d'"' -f4)
  [[ -z "$fver" ]] && fver=$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' <<<"$(basename "$f")" | head -1)
  mver=$(grep -oE 'EmberZNet [0-9.]+' "$p/module-profile.md" | head -1)
  target=$(grep -oiE 'zbdonglee|zbdonglem|mg24|skyconnect|zbt-?[12]|yellow|slzb-[0-9a-z]+' <<<"$(basename "$f")" | head -1)
  say "Сравнение: $(basename "$f") ↔ модуль панели"
  local ft="неизвестно"
  case "$type" in ncp-uart-sw) ft="программное (XON/XOFF)";; ncp-uart-hw|ot-rcp|rcp-uart-802154) ft="аппаратное (RTS/CTS)";; esac
  {
    echo "# Сравнение $(basename "$f") с модулем SMT156 — $(date '+%F %T')"
    echo
    echo "| Параметр | Модуль панели | Образ | Совместимо? |"
    echo "| --- | --- | --- | --- |"
    echo "| Тип | EZSP NCP (Zigbee) | $type | $([[ $type == ncp-uart-* ]] && echo да || echo 'нет — другой протокол (Thread/RCP)') |"
    echo "| Управление потоком | программное | $ft | $([[ $type == ncp-uart-sw ]] && echo да || echo 'нет — нужны RTS/CTS') |"
    echo "| Скорость | 115200 | $baud | $([[ $baud == 115200 ]] && echo да || echo 'другая — мост перенастраивается') |"
    local vnote="новее — ZHA/bellows поддерживает, сеть переносится через бэкап (меню 6 → 5)"
    [[ -z "$fver" ]] && vnote="версия образа не определена"
    [[ -n "$fver" && "${mver#EmberZNet }" == "${fver%.*}"* ]] && vnote="та же версия стека"
    echo "| Версия | ${mver:-?} | ${fver:-?} | $vnote |"
    echo "| Целевая плата | модуль панели (чип по маркировке) | ${target:-не указана} | не подтверждено — выводы UART/RF неизвестны |"
    echo "| CTUNE | $(sed -n 's/^CONFIG_CTUNE_VALUE=//p' "$p/probe.txt") | задаётся сборкой или токеном | при сборке под модуль укажите это значение |"
    echo
    echo "Вывод: образ $( [[ $type == ncp-uart-sw && $baud == 115200 ]] && echo 'по протоколу, скорости и управлению потоком совпадает с модулем' || echo 'по протоколу/управлению потоком НЕ совпадает с модулем' ). "
    echo "Записывать его можно только после подтверждения чипа и выводов UART (маркировка, документация или дамп SWD)."
    echo "Надёжный путь — собрать ncp-uart-sw свежей версии в silabs-firmware-builder с манифестом под этот модуль:"
    echo "чип по маркировке, USART на выводах модуля, 115200, без RTS/CTS, CTUNE из профиля."
  } | tee "$f.compare.md"
  ok "Сравнение сохранено: $f.compare.md"
}

zb_baud_menu() {
  zb_need_root || return
  [[ "$(zb_mode)" == bridge ]] || { err "Мост не включён (меню 6 → 2)"; return 1; }
  local cur; cur=$(rsh "cat $ZB_DIR/bridge.conf 2>/dev/null" | sed -n 's/^BAUD=//p')
  echo "Текущая скорость моста: ${cur:-115200}"
  local b; b=$(ask "Новая скорость (115200 — заводской NCP/загрузчик, 460800/230400 — RCP)" "${cur:-115200}")
  [[ "$b" =~ ^(57600|115200|230400|460800|921600)$ ]] || { err "Недопустимая скорость"; return 1; }
  zb_set_baud "$b"
}

menu_zigbee() {
  echo "${B}6. Zigbee → Home Assistant${N}  (модуль EFR32 на $ZB_TTY)"
  echo "  1) Состояние"
  echo "  2) Включить мост для ZHA (EZSP по TCP $ZB_PORT) — рекомендуется"
  echo "  3) Вернуть заводской шлюз lmiot-efr32"
  echo "  4) Режим MQTT (оставить шлюз производителя) — инструкция"
  echo "  ── Прошивка модуля EFR32 (через мост; нужен universal-silabs-flasher) ──"
  echo "  5) Бэкап прошивки и параметров модуля (версия, конфигурация, CTUNE, сеть Zigbee) → профиль"
  echo "  6) Прошить свой файл .gbl"
  echo "  7) Скачать прошивку (darkxst: Sonoff ZBDongle-E и др.) и сравнить с профилем модуля — без записи"
  echo "  8) Скорость моста (115200 / 230400 / 460800)"
  echo "  9) Сравнить любой .gbl с профилем модуля"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) zb_status ;; 2) zb_enable_bridge ;; 3) zb_restore_vendor ;; 4) zb_mqtt_help ;;
    5) zb_fw_backup ;; 6) zb_flash_file ;; 7) zb_fw_catalog ;; 8) zb_baud_menu ;;
    9) local gf; gf=$(ask "Путь к .gbl"); zb_fw_compare "${gf/#\~/$HOME}" ;;
    *) return ;;
  esac
}

# =============================================================================
#  5. README
# =============================================================================
menu_readme() {
  local src="$SCRIPT_DIR/README.ru.md" out="$WORKDIR/README.md" dev="$WORKDIR/README-device.md"
  if [[ -f "$src" ]]; then cp -f "$src" "$out"; else warn "README.ru.md не найден рядом со скриптом ($SCRIPT_DIR)."; fi
  {
    echo "# Моя панель SMT156 — данные последней диагностики"
    echo
    if [[ -f "$WORKDIR/diag-latest/summary.md" ]]; then sed '1d' "$WORKDIR/diag-latest/summary.md"
    else echo "Диагностика ещё не запускалась: меню 4 → 1."; fi
    echo
    echo "## Бэкапы"
    ls -1dt "$WORKDIR"/backup-* 2>/dev/null | while read -r b; do echo "- $(basename "$b") — $(du -sh "$b" | cut -f1)"; done
    echo
    echo "Конфигурация: PANEL_IP=${PANEL_IP:-?}, HA_URL=$HA_URL"
  } > "$dev"
  ok "Общий README: $out"; ok "README по вашей панели: $dev"
  yes_no "Открыть README сейчас?" && ${PAGER:-less} "$out" "$dev"
}

# =============================================================================
# =============================================================================
#  7. МОСТ РЕЛЕ / IO / ИК → HOME ASSISTANT (panel_bridge в Termux, MQTT)
# =============================================================================
TERMUX_HOME=/data/data/com.termux/files/home

BRIDGE_MIN="3.7"     # версия моста, которую ждёт эта версия скрипта

bridge_src() { # найти файлы моста рядом со скриптом и проверить их версию
  local d v
  for d in "$SCRIPT_DIR/bridge" "$SCRIPT_DIR" "$WORKDIR/bridge"; do
    [[ -f "$d/panel_bridge.py" && -f "$d/install-termux.sh" && -f "$d/cpp/panel_bridge.cpp" ]] || continue
    v=$(grep -m1 -oE '^VERSION = "[0-9.]+' "$d/panel_bridge.py" | grep -oE '[0-9.]+$')
    if [[ -z "$v" ]] || ! ver_ge "$v" "$BRIDGE_MIN"; then
      warn "В $d старая версия моста (${v:-до 3.2}), нужна $BRIDGE_MIN — обновите репозиторий целиком (git pull или новый архив)," >&2
      warn "иначе новые настройки (устройство Panel Assistant) мост не поймёт." >&2
      yes_no "Всё равно продолжить со старой версией?" >&2 || return 1
    fi
    echo "$d"; return 0
  done
  return 1
}

bridge_input_devs() { # eventN для ИК-приёмника и датчика климата
  ash cat /proc/bus/input/devices | awk '/^N: Name=/{n=tolower($0)} /^H: Handlers=/{ if (n ~ /pwm|sun-ths|sun-hum/ && match($0,/event[0-9]+/)) print substr($0,RSTART,RLENGTH) }' | sort -u
}

bridge_input_access() { # открыть /dev/input/eventN для ИК/климата (до перезагрузки, нужен root)
  local e perm closed=()
  for e in $(bridge_input_devs); do
    perm=$(ash ls -l "/dev/input/$e" | awk '{print $1}')
    [[ "${perm:7:1}" == r ]] || closed+=("$e")
  done
  ((${#closed[@]})) || { ok "ИК-приёмник и датчик климата доступны для чтения"; return 0; }
  warn "Нет доступа на чтение к /dev/input/{${closed[*]}}: без этого мост не увидит ИК-пульт и климат."
  [[ "$ROOT" != none ]] || { echo "  Root нет — ИК и климат через мост работать не будут (реле и IO — будут)."; return 0; }
  if yes_no "Открыть доступ сейчас (chmod 644 через root; после перезагрузки панели — повторить: меню 7 → 3)?"; then
    for e in "${closed[@]}"; do rsh "chmod 644 /dev/input/$e"; done; ok "Доступ открыт до перезагрузки"
  fi
}

bridge_link_json() { # bridge_link_json <файл> — реле в устройстве Panel Assistant? освещённость из моста?
  local out="$1" link=false light=false macs m
  if ash pm list packages | grep -qiE "$PA_PATTERN"; then
    echo "Реле, IO и ИК можно показать внутри устройства Panel Assistant, а не отдельным устройством MQTT."
    echo "  Home Assistant объединяет устройства с одинаковым MAC-адресом — мост сообщит MAC панели."
    yes_no "Показывать их в устройстве Panel Assistant?" && link=true
  fi
  echo "Датчик освещённости: Android сообщает только об изменениях, поэтому после перезапуска Panel Assistant"
  echo "  его «Illuminance» пуст, пока свет не изменится. Мост читает текущее значение сразу (8 ступеней, 10…10240 лк)."
  yes_no "Публиковать освещённость из моста (сенсор «Osveshchennost»)?" && light=true
  for m in eth0 wlan0; do macs+=" $(ash cat /sys/class/net/$m/address 2>/dev/null | tr -d '\r' | grep -iE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$')"; done
  python3 -I -c 'import json,sys; json.dump({"LINK_TO_PANEL": sys.argv[2] == "true", "MACS": sys.argv[3].split(), "ENABLE_LIGHT": sys.argv[4] == "true"}, open(sys.argv[1], "w"))' "$out" "$link" "$macs" "$light"
  [[ "$link" == true ]] && echo "  MAC панели: ${macs# } (если пусто — мост прочитает их сам)"
  [[ "$link" == true ]] && echo "  Если раньше было отдельное устройство «SMT156 …» в MQTT, после переноса удалите его, когда оно опустеет."
  [[ "$light" == true ]] && echo "  Panel Assistant → источник освещённости: выберите сенсор «Osveshchennost» моста (автояркость, тема Ambient)."
}

bridge_install() {
  say "Установка моста panel_bridge (реле, IO, ИК → MQTT → Home Assistant)"
  local src; src=$(bridge_src) || { err "Нет bridge/panel_bridge.py и bridge/install-termux.sh рядом со скриптом — скачайте репозиторий целиком."; return 1; }
  cat <<EOF
Что нужно заранее:
  • в Home Assistant — дополнение Mosquitto broker и интеграция MQTT;
  • пользователь для MQTT (можно пользователь панели из README 3.1 — брокер HA принимает пользователей HA);
  • на панели — Termux и Termux:Boot из F-Droid (не из Google Play), Termux открыть один раз.
EOF
  connect_panel || return
  detect_root
  local p miss=()
  for p in com.termux com.termux.boot; do ash pm list packages "$p" | grep -qx "package:$p" || miss+=("$p"); done
  if ((${#miss[@]})); then
    err "На панели нет: ${miss[*]}"
    if yes_no "Скачать и установить их из F-Droid сейчас?" && fdroid_install "${miss[@]}"; then
      warn "Откройте на панели Termux и Termux:Boot по одному разу (Termux — дождаться «~ \$»), затем повторите пункт 7 → 1."
      return 0
    fi
    echo "  Установите из F-Droid: https://f-droid.org/packages/com.termux/ и https://f-droid.org/packages/com.termux.boot/"
    echo "  (или скачайте APK на ПК и: adb install <файл.apk>), откройте Termux и Termux:Boot по одному разу, повторите пункт."
    return 1
  fi
  if [[ "$ROOT" != none ]] && [[ -z "$(rsh "ls /data/data/com.termux/files/usr/bin/bash 2>/dev/null")" ]]; then
    warn "Termux ещё не инициализирован: откройте его на панели и дождитесь приглашения «~ \$», затем нажмите Enter здесь."
    ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; pause
  fi

  local broker host user pass node name ir clim iomode
  host=$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")
  broker=$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}'); broker=${broker:-$host}
  broker=$(ask "Адрес MQTT-брокера (IP Home Assistant; .local на панели может не работать)" "$broker")
  user=$(ask "MQTT: пользователь" "panel")
  read -r -s -p "MQTT: пароль: " pass; echo
  node=$(ask "Идентификатор панели (латиница, без пробелов)" "smt156_${PANEL_IP##*.}")
  node=$(tr -cd 'A-Za-z0-9_-' <<<"$node"); node=${node:-smt156}
  name=$(ask "Имя устройства в HA" "SMT156 ${node#smt156_}")
  iomode=$(ask "Линии IO-1/IO-2: input — датчик (сухой контакт), output — выключатель" "input")
  yes_no "Передавать коды ИК-пульта в HA?" && ir=true || ir=false
  yes_no "Передавать температуру и влажность (только если Panel Assistant их не даёт)?" && clim=true || clim=false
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
    && ok "Файлы скопированы в /sdcard/panel_bridge/" || { rm -rf "$tmp"; err "adb push не удался"; return 1; }
  rm -rf "$tmp"
  ash pm grant com.termux android.permission.READ_EXTERNAL_STORAGE  >/dev/null 2>&1
  ash pm grant com.termux android.permission.WRITE_EXTERNAL_STORAGE >/dev/null 2>&1
  ash dumpsys deviceidle whitelist +com.termux >/dev/null 2>&1        # не усыплять Termux
  ash dumpsys deviceidle whitelist +com.termux.boot >/dev/null 2>&1
  [[ "$ir" == true || "$clim" == true ]] && bridge_input_access

  say "Запускаю установку в Termux на панели"
  ash input keyevent 224 >/dev/null 2>&1                              # разбудить экран
  ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; sleep 4
  ash input text "bash%s/sdcard/panel_bridge/install-termux.sh%s--$variant"; ash input keyevent 66
  echo "  На экране панели идёт установка ($([[ $variant == cpp ]] && echo "clang и сборка C++" || echo "Python, paho-mqtt")) — 2–5 минут. Если команда не напечаталась,"
  echo "  наберите в Termux вручную: bash /sdcard/panel_bridge/install-termux.sh --$variant"
  if [[ "$ROOT" != none ]]; then
    local i
    for i in $(seq 1 60); do
      rsh "grep -q '^config:' $TERMUX_HOME/panel_bridge/panel_bridge.log 2>/dev/null && echo y" | grep -q y && break
      (( i % 6 == 0 )) && echo "  …жду запуска моста ($((i*5)) с)"
      sleep 5
    done
    rsh "tail -n 5 $TERMUX_HOME/panel_bridge/panel_bridge.log 2>/dev/null" | sed 's/^/    /'
  else pause; fi
  if have mosquitto_sub && yes_no "Проверить, что мост на связи с брокером (mosquitto_sub, 20 с)?"; then
    local st; st=$(timeout 20 mosquitto_sub -h "$broker" -u "$user" -P "$pass" -t "panel/$node/status" -C 1 2>/dev/null)
    [[ "$st" == online ]] && ok "Мост на связи: panel/$node/status = online" || warn "Статус не получен — смотрите лог (меню 7 → 2)."
  fi
  cat <<EOF

В Home Assistant: Настройки → Устройства и службы → MQTT → устройство «$name»:
  переключатели «Rele 1/2»$([[ "$iomode" == output ]] && echo ", «IO-1/2»" || echo ", датчики «IO-1/2»")$([[ "$ir" == true ]] && echo ", датчик «IR kod»")$([[ "$clim" == true ]] && echo ", температура и влажность").
Мост стартует сам после перезагрузки панели (Termux:Boot). Проверьте, какое реле щёлкает, и подпишите клеммы.
EOF
}

bridge_variant_ask() { # bridge_variant_ask <python|keep> — Python или C++ → вывод: python, cpp или keep
  local def=1
  echo "Вариант моста:" >&2
  if [[ "$1" == keep ]]; then
    echo "  1) оставить установленный   2) Python   3) C++ (нативный)" >&2
    case "$(ask "Выбор" 1)" in 2) echo python ;; 3) echo cpp ;; *) echo keep ;; esac
    return
  fi
  echo "  1) Python — проще править прямо на панели; ставит Python и paho-mqtt (~150 МБ), ~25 МБ памяти" >&2
  echo "  2) C++ — нативный, ~2 МБ памяти; собирается на панели компилятором clang из Termux (временно," >&2
  echo "     пока реле нет в самом Panel Assistant). Настройки и сущности в HA те же." >&2
  case "$(ask "Выбор" "$def")" in 2) echo cpp ;; *) echo python ;; esac
}

bridge_update() { # обновить мост (Python или C++), настройки на панели остаются
  local src; src=$(bridge_src) || { err "Нет bridge/panel_bridge.py рядом со скриптом — скачайте репозиторий целиком."; return 1; }
  connect_panel || return
  detect_root
  local tmp variant flag=""; tmp=$(mktemp -d)
  bridge_link_json "$tmp/panel_bridge.link.json"
  variant=$(bridge_variant_ask keep)
  [[ "$variant" != keep ]] && flag="--$variant"
  a shell mkdir -p /sdcard/panel_bridge >/dev/null
  a push "$src/panel_bridge.py" "$src/cpp/panel_bridge.cpp" "$src/install-termux.sh" "$tmp/panel_bridge.link.json" /sdcard/panel_bridge/ >/dev/null || { rm -rf "$tmp"; err "adb push не удался"; return 1; }
  rm -rf "$tmp"
  ash input keyevent 224 >/dev/null 2>&1
  ash am start -n com.termux/.app.TermuxActivity >/dev/null 2>&1; sleep 4
  ash input text "bash%s/sdcard/panel_bridge/install-termux.sh%s--update${flag:+%s$flag}"; ash input keyevent 66
  ok "Обновление запущено в Termux на панели (настройки и пароль не меняются)"
  echo "  Если команда не напечаталась, наберите в Termux: bash /sdcard/panel_bridge/install-termux.sh --update${flag:+ $flag}"
  sleep 15; [[ "$ROOT" != none ]] && bridge_status
}

bridge_status() {
  connect_panel || return
  detect_root
  [[ "$ROOT" != none ]] || { warn "Без root лог Termux не прочитать: откройте Termux → cat ~/panel_bridge/panel_bridge.log"; return; }
  echo "Процесс: $(ash 'ps -A -o PID,ARGS' | grep -E '[p]anel_bridge\.py|[.]/panel_bridge$' | sed 's/^ *//' | head -2 | tr '\n' ';')"
  echo "Вариант: $(rsh "cat $TERMUX_HOME/panel_bridge/variant 2>/dev/null" || true)"
  echo "Автозапуск: $(rsh "ls $TERMUX_HOME/.termux/boot/panel_bridge.sh 2>/dev/null" | grep -q boot && echo есть || echo нет)"
  echo "Версия на панели: $(rsh "if [ \"\$(cat $TERMUX_HOME/panel_bridge/variant 2>/dev/null)\" = cpp ]; then $TERMUX_HOME/panel_bridge/panel_bridge --version; else grep -m1 -o '^VERSION = \"[0-9.]*' $TERMUX_HOME/panel_bridge/panel_bridge.py; fi 2>/dev/null" | grep -o '[0-9.]*\( (C++)\)\?$' || echo 'старше 3.2')"
  echo "Доп. настройки (panel_bridge.link.json): $(rsh "cat $TERMUX_HOME/panel_bridge/panel_bridge.link.json 2>/dev/null" || true)"
  echo "Лог после последнего запуска:"
  rsh "f=$TERMUX_HOME/panel_bridge/panel_bridge.log; n=\$(grep -n '^=====' \$f 2>/dev/null | tail -1 | cut -d: -f1); tail -n +\${n:-1} \$f 2>/dev/null | tail -n 25" | sed 's/^/    /'
}

bridge_remove() {
  connect_panel || return
  detect_root
  confirm_word "Удалить мост panel_bridge с панели (сущности в HA станут недоступны)?" || return
  if [[ "$ROOT" != none ]]; then
    rsh "pkill -f 'while true; do .*panel_bridge'; pkill -f panel_bridge.py; pkill -x panel_bridge; rm -rf $TERMUX_HOME/panel_bridge $TERMUX_HOME/.termux/boot/panel_bridge.sh"
    ok "Мост удалён. В HA удалите устройство в интеграции MQTT."
  else
    echo "В Termux выполните: pkill -f 'while true; do .*panel_bridge'; pkill -f panel_bridge.py; pkill -x panel_bridge; rm -rf ~/panel_bridge ~/.termux/boot/panel_bridge.sh"
  fi
  a shell rm -rf /sdcard/panel_bridge >/dev/null 2>&1
}

menu_bridge() {
  echo "${B}7. Мост реле / IO / ИК → Home Assistant (panel_bridge, MQTT)${N}"
  echo "  1) Установить или обновить"
  echo "  2) Состояние и лог"
  echo "  3) Открыть доступ к ИК-приёмнику и датчику климата (после каждой перезагрузки, нужен root)"
  echo "  4) Удалить"
  echo "  5) Обновить мост / Python или C++ / устройство Panel Assistant / освещённость (настройки MQTT сохраняются)"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) bridge_install ;;
    5) bridge_update ;;
    2) bridge_status ;;
    3) connect_panel && { detect_root; bridge_input_access; } ;;
    4) bridge_remove ;;
    *) return ;;
  esac
}

# =============================================================================
#  8. УСТАНОВКА APK
# =============================================================================
apk_explain() { # apk_explain <вывод adb install> — понятное объяснение ошибки
  case "$1" in
    *UPDATE_INCOMPATIBLE*)  echo "  Подпись не совпадает с уже установленным приложением: удалите старое (меню 8 → 4) и повторите." ;;
    *VERSION_DOWNGRADE*)    echo "  На панели версия новее. Понизить версию можно с ключом -d (скрипт предложит)." ;;
    *NO_MATCHING_ABIS*)     echo "  APK собран не для этого процессора. Панели нужен arm64-v8a или armeabi-v7a: $(ash getprop ro.product.cpu.abilist)." ;;
    *OLDER_SDK*)            echo "  Приложению нужна версия Android новее, чем Android $(ash getprop ro.build.version.release) на панели." ;;
    *INSUFFICIENT_STORAGE*) echo "  На панели не хватает места." ;;
    *INVALID_APK*|*PARSE_FAILED*) echo "  Файл повреждён или это не APK." ;;
    *MISSING_SPLIT*)        echo "  Это разделённое приложение: нужны все части (.apks/.xapk/.apkm или папка с base.apk и split_*.apk)." ;;
    *VERIFICATION_FAILURE*|*VERIFICATION_TIMEOUT*)
                            echo "  Установку отклонил верификатор пакетов (проверка приложений при установке через ADB)." ;;
  esac
}

apk_verify_off() { # отключить проверку установок через ADB (один раз за сеанс спрашивает)
  [[ "${APK_VERIFY_OFF:-}" == done ]] && return 1
  echo "  Верификаторы на панели: $(ash cmd package query-receivers --brief -a android.intent.action.PACKAGE_NEEDS_VERIFICATION 2>/dev/null | grep -v '^No' | awk -F/ 'NF>1{print $1}' | sort -u | tr '\n' ' ')"
  echo "  Сейчас: verifier_verify_adb_installs=$(ash settings get global verifier_verify_adb_installs), package_verifier_enable=$(ash settings get global package_verifier_enable)"
  yes_no "Отключить проверку приложений при установке через ADB и повторить? (вернуть: меню 8 → 6)" || return 1
  ash settings put global verifier_verify_adb_installs 0
  ash settings put global package_verifier_enable 0
  APK_VERIFY_OFF=done; ok "Проверка установок через ADB отключена"
}

apk_install_one() { # apk_install_one <файл.apk|.apks|.xapk|.apkm|папка> — с флагами из APK_FLAGS
  local f="$1" out tmp parts=()
  case "${f,,}" in
    *.apks|*.xapk|*.apkm)
      need unzip "sudo pacman -S unzip" || return 1
      tmp=$(mktemp -d); unzip -qo "$f" '*.apk' -d "$tmp" 2>/dev/null
      mapfile -t parts < <(find "$tmp" -name '*.apk' | sort)
      [[ "${f,,}" == *.xapk ]] && unzip -l "$f" 2>/dev/null | grep -qi '\.obb' && warn "В .xapk есть данные OBB — их скрипт не копирует (Android/obb/<пакет>/ вручную)."
      ;;
    *) if [[ -d "$f" ]]; then mapfile -t parts < <(find "$f" -maxdepth 1 -iname '*.apk' | sort); else parts=("$f"); fi ;;
  esac
  ((${#parts[@]})) || { err "Нет APK в $f"; [[ -n "${tmp:-}" ]] && rm -rf "$tmp"; return 1; }
  printf '  %-40s ' "$(basename "$f")$( ((${#parts[@]} > 1)) && echo " (частей: ${#parts[@]})")"
  if ((${#parts[@]} > 1)); then out=$(a install-multiple "${APK_FLAGS[@]}" "${parts[@]}" 2>&1)
  else out=$(a install "${APK_FLAGS[@]}" "${parts[0]}" 2>&1); fi
  [[ -n "${tmp:-}" ]] && rm -rf "$tmp"
  if grep -q Success <<<"$out"; then echo "${G}ok${N}"; return 0; fi
  echo "${R}ошибка${N}: $(grep -oE 'INSTALL_[A-Z_]+|Failure \[[^]]*\]' <<<"$out" | head -1)"
  apk_explain "$out"
  if [[ "$out" == *VERIFICATION_FAILURE* || "$out" == *VERIFICATION_TIMEOUT* ]]; then
    if apk_verify_off; then apk_install_one "$f"; return; fi
    [[ "${APK_VERIFY_OFF:-}" == done ]] && apk_verify_hint
    return 1
  fi
  if [[ "$out" == *VERSION_DOWNGRADE* ]] && yes_no "Установить с понижением версии (-d)?"; then
    APK_FLAGS+=(-d); apk_install_one "$f"; local rc=$?; unset 'APK_FLAGS[-1]'; return $rc
  fi
  return 1
}

apk_verify_hint() { # проверка уже отключена, а установку всё равно отклоняют
  warn "Проверка ADB уже отключена, но установку всё равно запрещают — ограничение прошивки производителя."
  echo "  Варианты: поставить APK на самой панели через файловый менеджер (разрешить «Установку неизвестных приложений»),"
  echo "  выяснить у продавца, как снять ограничение, или посмотреть верификаторы: adb shell dumpsys package | grep -A3 -i verifier"
}

apk_verify_restore() {
  connect_panel || return
  ash settings put global verifier_verify_adb_installs 1
  ash settings put global package_verifier_enable 1
  APK_VERIFY_OFF=""; ok "Проверка установок через ADB снова включена"
}

apk_install_files() {
  connect_panel || return
  local p f list=() bad=0
  p=$(ask "Путь к APK (.apk/.apks/.xapk/.apkm) или к папке с ними")
  p="${p/#\~/$HOME}"; [[ -e "$p" ]] || { err "Не найдено: $p"; return 1; }
  if [[ -d "$p" ]]; then
    if compgen -G "$p/base.apk" >/dev/null || compgen -G "$p/split_*.apk" >/dev/null; then list=("$p")   # одно разделённое приложение
    else mapfile -t list < <(find "$p" -maxdepth 1 -type f \( -iname '*.apk' -o -iname '*.apks' -o -iname '*.xapk' -o -iname '*.apkm' \) | sort); fi
  else list=("$p"); fi
  ((${#list[@]})) || { err "В $p нет APK"; return 1; }
  echo "К установке: ${#list[@]}"
  APK_FLAGS=(-r)
  yes_no "Сразу выдать приложениям все разрешения (-g; удобно для киоска, но приложение получит всё, что просит)?" && APK_FLAGS+=(-g)
  for f in "${list[@]}"; do apk_install_one "$f" || bad=$((bad+1)); done
  (( bad )) && warn "Не установлено: $bad из ${#list[@]}" || ok "Установлено: ${#list[@]}"
}

fdroid_install() { # fdroid_install <пакет…> — рекомендуемая версия с f-droid.org (с запасными вариантами)
  connect_panel || return
  need curl "sudo pacman -S curl" || return 1
  local pkg code codes d="$WORKDIR/apk" bad=0 done out
  mkdir -p "$d"; APK_FLAGS=(-r)
  for pkg in "$@"; do
    # suggestedVersionCode, затем все опубликованные versionCode (бывает, что рекомендуемой сборки ещё нет,
    # а у некоторых приложений отдельные сборки под разные процессоры)
    codes=$(curl -fsS -m 20 "https://f-droid.org/api/v1/packages/$pkg" | python3 -I -c 'import json,sys
j=json.load(sys.stdin); c=[j.get("suggestedVersionCode")]+[p["versionCode"] for p in j.get("packages",[])]
print(" ".join(dict.fromkeys(str(x) for x in c if x)))' 2>/dev/null)
    [[ -n "$codes" ]] || { err "$pkg: F-Droid не ответил или такого пакета нет"; bad=$((bad+1)); continue; }
    done=no; out=""
    for code in $codes; do
      if [[ ! -s "$d/${pkg}_$code.apk" ]]; then
        curl -fsL -m 300 --retry 2 -o "$d/${pkg}_$code.apk.part" "https://f-droid.org/repo/${pkg}_$code.apk" \
          && mv -f "$d/${pkg}_$code.apk.part" "$d/${pkg}_$code.apk" || { rm -f "$d/${pkg}_$code.apk.part"; continue; }
      fi
      out=$(a install "${APK_FLAGS[@]}" "$d/${pkg}_$code.apk" 2>&1)
      if grep -q Success <<<"$out"; then ok "$pkg (versionCode $code) установлен"; done=yes; break; fi
      grep -q NO_MATCHING_ABIS <<<"$out" && continue            # сборка под другой процессор — пробуем следующую
      if grep -qE 'VERIFICATION_(FAILURE|TIMEOUT)' <<<"$out" && apk_verify_off; then
        out=$(a install "${APK_FLAGS[@]}" "$d/${pkg}_$code.apk" 2>&1)
        if grep -q Success <<<"$out"; then ok "$pkg (versionCode $code) установлен"; done=yes; break; fi
      fi
      err "$pkg: $(grep -oE 'INSTALL_[A-Z_]+' <<<"$out" | head -1)"; apk_explain "$out"; break
    done
    [[ $done == yes ]] || { [[ -z "${out:-}" ]] && err "$pkg: ни одну сборку не удалось скачать"; bad=$((bad+1)); }
  done
  return $bad
}

apk_list() {
  connect_panel || return
  say "Сторонние приложения на панели"
  local p
  for p in $(ash pm list packages -3 | cut -d: -f2 | sort); do
    printf '  %-45s %s\n' "$p" "$(ash dumpsys package "$p" | grep -m1 versionName | sed 's/.*=//')"
  done
}

apk_uninstall() {
  connect_panel || return
  local pk sel
  mapfile -t pk < <(ash pm list packages -3 | cut -d: -f2 | sort)
  ((${#pk[@]})) || { warn "Сторонних приложений нет"; return; }
  local i; for i in "${!pk[@]}"; do printf '  %2d) %s\n' $((i+1)) "${pk[$i]}"; done
  sel=$(ask "Номер (или имя пакета)")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel>=1 && sel<=${#pk[@]} )) && sel=${pk[$((sel-1))]}
  [[ -n "$sel" ]] || return
  [[ "$sel" =~ $PA_PATTERN ]] && warn "Это Panel Assistant — удаляйте его через меню 2 → 1 (вернёт заводской лаунчер)."
  confirm_word "Удалить $sel с панели (данные приложения тоже удалятся)?" || return
  a uninstall "$sel" 2>&1 | grep -q Success && ok "Удалён $sel" || err "Не удалось удалить $sel"
}

webview_info() { # текущий WebView и допустимые варианты
  local d; d=$(ash dumpsys webviewupdate 2>/dev/null)
  echo "Текущий WebView: $(grep -m1 -i 'Current WebView package' <<<"$d" | sed -E 's/.*\): *//; s/.*package: *//')"
  echo "Варианты WebView в этой прошивке:"
  grep -iE 'Valid package|Invalid package|is installed|Package name' <<<"$d" | sed 's/^ */    /' | head -12
}

WEBVIEW_PAGE="https://www.apkmirror.com/apk/google-inc/android-system-webview/"

webview_find_file() { # самый свежий скачанный файл WebView в «Загрузках»
  find "$HOME/Загрузки" "$HOME/Downloads" "$WORKDIR/apk" -maxdepth 1 -type f \
       \( -iname '*webview*.apk' -o -iname '*webview*.apkm' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
}

webview_update() {
  connect_panel || return
  say "WebView: обновление"
  webview_info
  local cur_name cur_code
  cur_name=$(ash dumpsys package com.google.android.webview | grep -m1 versionName | sed 's/.*=//')
  cur_code=$(ash dumpsys package com.google.android.webview | grep -m1 -o 'versionCode=[0-9]*' | cut -d= -f2)
  cat <<EOF

Где взять новую версию: APKMirror → Android System WebView (страница откроется в браузере):
  $WEBVIEW_PAGE
Как выбрать:
  1. Последняя версия БЕЗ пометки «beta» (сейчас на панели ${cur_name:-?}).
  2. В таблице вариантов — «arm64-v8a + armeabi-v7a», «Android 10+» (или «12L+»), «nodpi», тип APK.
  3. В имени скачанного файла должно быть «arm64-v8a» (APKMirror пишет архитектуру в имени файла).
  4. Размер — около 90–250 МБ. Файл в 5 МБ НЕ подходит: это заготовка, которой нужна отдельная Trichrome Library.
  5. «Download APK» → файл сохранится в «Загрузки»; скрипт найдёт его сам.
EOF
  have xdg-open && yes_no "Открыть страницу в браузере?" && { xdg-open "$WEBVIEW_PAGE" >/dev/null 2>&1 & }
  local f; f=$(webview_find_file)
  f=$(ask "Путь к файлу WebView (.apk/.apkm), пусто — только выбрать реализацию" "$f")
  if [[ -n "$f" ]]; then
    f="${f/#\~/$HOME}"; [[ -e "$f" ]] || { err "Не найдено: $f"; return 1; }
    local code size
    code=$(basename "$f" | grep -oE -- '-[0-9]{9,}' | head -1 | tr -d -)
    size=$(( $(stat -c %s "$f") / 1048576 ))
    echo "Файл: $(basename "$f"), ${size} МиБ${code:+, versionCode $code}"
    (( size < 20 )) && { warn "Файл слишком маленький (${size} МиБ) — это заготовка Trichrome, ей нужна Trichrome Library. Скачайте полный вариант."; yes_no "Всё равно ставить?" || return 1; }
    [[ "$(basename "$f")" == *arm64* ]] || { warn "В имени файла нет «arm64-v8a» — возможно, это вариант не для этой панели (x86 или только armeabi-v7a)."; yes_no "Всё равно ставить?" || return 1; }
    [[ -n "$code" && -n "$cur_code" ]] && (( code <= cur_code )) && { warn "Версия файла не новее установленной ($code ≤ $cur_code)."; yes_no "Всё равно ставить?" || return 1; }
    APK_FLAGS=(-r); apk_install_one "$f" || return 1
  fi
  local pkg; pkg=$(ask "Какой пакет сделать WebView" "com.google.android.webview")
  ash cmd webviewupdate set-webview-implementation "$pkg" 2>&1 | sed 's/^/  /'
  webview_info
  local pa; pa=$(ash pm list packages | grep -iE "$PA_PATTERN" | head -1 | cut -d: -f2)
  [[ -n "$pa" ]] && yes_no "Перезапустить Panel Assistant ($pa), чтобы он взял новый WebView?" && { ash am force-stop "$pa"; ash monkey -p "$pa" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; ok "Panel Assistant перезапущен"; }
}

menu_apk() {
  echo "${B}8. Установка APK${N}"
  echo "  1) Установить с ПК: файл .apk / .apks / .xapk / .apkm или папку с APK"
  echo "  2) Установить из F-Droid: Termux + Termux:Boot (для моста, меню 7)"
  echo "  3) Установить из F-Droid по имени пакета"
  echo "  4) Удалить приложение"
  echo "  5) Список установленных приложений"
  echo "  6) Снова включить проверку установок через ADB (если отключали)"
  echo "  7) WebView: текущая версия, обновление из файла, выбор реализации"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) apk_install_files ;;
    2) fdroid_install com.termux com.termux.boot && echo "Откройте на панели Termux и Termux:Boot по одному разу." ;;
    3) local p; p=$(ask "Пакет(ы) через пробел, например com.termux.api"); [[ -n "$p" ]] && fdroid_install $p ;;
    4) apk_uninstall ;;
    5) apk_list ;;
    6) apk_verify_restore ;;
    7) webview_update ;;
    *) return ;;
  esac
}

# =============================================================================
#  9. КОНФИГУРАЦИЯ HOME ASSISTANT OS И PANEL ASSISTANT
# =============================================================================
pick_file() { # pick_file <папка> <шаблон> <подпись> → путь (по умолчанию самый новый файл)
  local last; last=$(find "$1" -type f -name "$2" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)
  ask "$3" "$last"
}

hacfg_target() { # SSH Home Assistant для tools/ha-config.sh → HACFG (команда) и HA_SSH_HOST
  HACFG_SH="$SCRIPT_DIR/tools/ha-config.sh"
  [[ -f "$HACFG_SH" ]] || { err "Нет $HACFG_SH — скачайте весь репозиторий (папка tools рядом со скриптом)."; return 1; }
  need ssh "sudo pacman -S openssh" || return 1
  HA_SSH_HOST=$(ask "SSH Home Assistant: адрес" "${HA_SSH_HOST:-$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")}")
  HA_SSH_PORT=$(ask "SSH: порт (дополнение Terminal & SSH — 22)" "$HA_SSH_PORT")
  HA_SSH_USER=$(ask "SSH: пользователь" "$HA_SSH_USER")
  if [[ ! -f "$HA_SSH_KEY" ]]; then
    local k; for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do [[ -f "$k" ]] && { HA_SSH_KEY="$k"; break; }; done
  fi
  HA_SSH_KEY=$(ask "SSH: закрытый ключ" "$HA_SSH_KEY")
  save_conf
  HACFG=(bash "$HACFG_SH" -u "$HA_SSH_USER" -p "$HA_SSH_PORT" -k "$HA_SSH_KEY")
  if [[ ! -f "$HA_SSH_KEY" ]]; then
    warn "Ключа $HA_SSH_KEY нет."
    yes_no "Создать ключ и показать, куда добавить его в Home Assistant?" || return 1
    "${HACFG[@]}" --setup; pause
  fi
  ssh -i "$HA_SSH_KEY" -p "$HA_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
    "$HA_SSH_USER@$HA_SSH_HOST" true 2>/dev/null && return 0
  err "Не удалось войти по SSH: ключ $HA_SSH_KEY, $HA_SSH_USER@$HA_SSH_HOST:$HA_SSH_PORT."
  echo "  В HA: Настройки → Дополнения → «Terminal & SSH» (или «Advanced SSH & Web Terminal») → Конфигурация →"
  echo "  authorized_keys — добавьте строку, сохраните и перезапустите дополнение:"
  echo "  $(cat "$HA_SSH_KEY.pub" 2>/dev/null || echo "(нет файла $HA_SSH_KEY.pub)")"
  return 1
}

ha_cfg_git_dir() { # папка git-репозитория с конфигурацией HA (в формате /config) → HA_GIT_DIR
  need git "sudo pacman -S git" || return 1
  local d top
  d=$(ask "Папка git-репозитория конфигурации HA" "${HA_GIT_DIR:-$HOME/home-assistant-config}")
  d="${d/#\~/$HOME}"
  top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) || { err "$d — не git-репозиторий (git clone … или git init)"; return 1; }
  [[ -f "$top/configuration.yaml" ]] || warn "В $top нет configuration.yaml — репозиторий должен повторять папку /config."
  HA_GIT_DIR="$top"; save_conf
}

ha_cfg_pull() {
  say "HAOS: скачать конфигурацию Home Assistant (пароли, токены и ключи заменяются на REDACTED ещё на сервере)"
  hacfg_target || return 1
  local out="$WORKDIR/ha-config/ha-config-$(stamp)" args=()
  echo "  1) Конфигурация HA и все дополнения (файлы addon_configs и вкладка «Конфигурация»)"
  echo "  2) Конфигурация HA и только некоторые дополнения"
  echo "  3) Только конфигурация HA"
  case "$(ask "Выбор" 1)" in
    2) args=(-a "$(ask "Дополнения: часть имени, несколько — через |" "asterisk|mosquitto")") ;;
    3) args=(-A) ;;
  esac
  mkdir -p "$WORKDIR/ha-config"
  "${HACFG[@]}" "${args[@]}" -o "$out" "$HA_SSH_HOST" || { err "Скачать не удалось"; return 1; }
  chmod -R go-rwx "$out" "$out.tar.gz" 2>/dev/null
  ok "Конфигурация: $out"
  yes_no "Разложить файлы по git-репозиторию конфигурации?" && ha_cfg_to_git "$out"
  return 0
}

ha_cfg_to_git() { # ha_cfg_to_git <скачанная папка> — обновить файлы git-репозитория (без commit, если не попросить)
  local src="$1/homeassistant" repo list n=0 f
  [[ -d "$src" ]] || { err "В $1 нет папки homeassistant"; return 1; }
  ha_cfg_git_dir || return 1; repo="$HA_GIT_DIR"
  list=$(mktemp)
  (cd "$src" && find . -type f -printf '%P\n' | LC_ALL=C sort) > "$list.all"
  git -C "$repo" check-ignore --stdin < "$list.all" | LC_ALL=C sort > "$list.ign"   # .gitignore репозитория
  LC_ALL=C comm -23 "$list.all" "$list.ign" > "$list"
  while IFS= read -r f; do
    mkdir -p "$repo/$(dirname "$f")" && cp -p "$src/$f" "$repo/$f" && n=$((n + 1))
  done < "$list"
  ok "Скопировано файлов: $n (пропущено по .gitignore: $(wc -l < "$list.ign"))"
  echo "Дополнения (addon_configs) в репозиторий не копируются: у них своя раскладка — см. $1/addon_configs."
  git -C "$repo" ls-files | LC_ALL=C sort | LC_ALL=C comm -23 - "$list.all" > "$list.only"
  [[ -s "$list.only" ]] && echo "Есть только в репозитории (на сервере нет, не удалялись): $(wc -l < "$list.only"), например: $(head -5 "$list.only" | paste -sd' ' -)"
  # файлы, где с сервера пришли пароли-заглушки REDACTED, не трогаем: в них остаётся версия репозитория
  git -C "$repo" -c core.quotePath=false diff -U0 | awk '/^\+\+\+ b\//{f=substr($0,7)} /^\+[^+]/ && /REDACTED/ && f!="" {print f; f=""}' > "$list.red"
  while IFS= read -r -d '' f; do grep -q REDACTED "$repo/$f" && printf '%s\n' "$f"; done \
    < <(git -C "$repo" ls-files -z --others --exclude-standard) >> "$list.red"
  if [[ -s "$list.red" ]]; then
    warn "В этих файлах с сервера пришли пароли, заменённые на REDACTED, — они оставлены как в репозитории:"
    while IFS= read -r f; do
      echo "    $f"
      if git -C "$repo" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then git -C "$repo" checkout -q -- "$f"; else rm -f "$repo/$f"; fi
    done < "$list.red"
    echo "  Чтобы и они обновлялись, вынесите пароли в secrets.yaml и пишите в файлах !secret <имя>."
  fi
  grep -vxF -f "$list.red" "$list" > "$list.ok" || true
  echo; git -C "$repo" status --short | head -40
  if git -C "$repo" status --porcelain | grep -q . && yes_no "Сделать commit этих файлов?"; then
    git -C "$repo" add --pathspec-from-file="$list.ok" && \
      git -C "$repo" commit -q -m "Home Assistant config from $HA_SSH_HOST $(date '+%Y-%m-%d %H:%M')" && \
      ok "Commit сделан. Отправить на GitHub: git -C \"$repo\" push"
  fi
  rm -f "$list" "$list.all" "$list.ign" "$list.only" "$list.red" "$list.ok"
}

ha_cfg_stage_git() { # отслеживаемые файлы репозитория в формате ha-config.sh (папка homeassistant/) → путь
  local st f
  mkdir -p "$WORKDIR/ha-config"; st=$(mktemp -d "$WORKDIR/ha-config/.stage-XXXXXX") || return 1
  mkdir -p "$st/homeassistant"
  while IFS= read -r -d '' f; do
    [[ -f "$HA_GIT_DIR/$f" && "$f" != .git* ]] || continue
    case "${f,,}" in *.mp4|*.mkv|*.mov|*.avi|*.mp3|*.wav|*.gsm|*.ulaw|*.alaw) continue ;; esac   # видео и звук не нужны в /config
    if (( $(stat -c %s "$HA_GIT_DIR/$f") > 5242880 )); then echo "  пропущен (больше 5 МБ): $f" >&2; continue; fi
    mkdir -p "$st/homeassistant/$(dirname "$f")" && cp -p "$HA_GIT_DIR/$f" "$st/homeassistant/$f"
  done < <(git -C "$HA_GIT_DIR" ls-files -z)
  echo "$st"
}

ha_cfg_restore() {
  say "HAOS: загрузить изменения конфигурации в Home Assistant"
  echo "Сначала показываются отличия. Перед записью на сервере делается копия, конфигурация проверяется"
  echo "(ha core check), при ошибке файлы возвращаются. Строки REDACTED на сервере остаются с настоящими значениями."
  local last src stage="" rc opts=()
  last=$(ls -1dt "$WORKDIR"/ha-config/ha-config-*/ 2>/dev/null | head -1); last=${last%/}
  echo "  1) Последняя скачанная папка${last:+: $last}"
  echo "  2) git-репозиторий конфигурации${HA_GIT_DIR:+: $HA_GIT_DIR}"
  echo "  3) Другая папка или архив .tar.gz от ha-config.sh"
  case "$(ask "Выбор" 1)" in
    1) [[ -n "$last" ]] || { err "Скачанных папок нет — сначала пункт 9 → 1"; return 1; }; src="$last" ;;
    2) ha_cfg_git_dir || return 1; stage=$(ha_cfg_stage_git) || return 1; src="$stage" ;;
    3) src=$(ask "Путь" ""); src="${src/#\~/$HOME}"; [[ -e "$src" ]] || { err "Нет $src"; return 1; } ;;
    *) return 0 ;;
  esac
  if hacfg_target; then
    [[ -d "$src/addon_options" ]] && yes_no "Загружать и настройки дополнений (вкладка «Конфигурация»)?" && opts+=(-O)
    yes_no "Перезапустить Home Assistant и изменённые дополнения после загрузки?" && opts+=(-R)
    "${HACFG[@]}" "${opts[@]}" --restore "$src" "$HA_SSH_HOST"; rc=$?
  else rc=1; fi
  [[ -n "$stage" ]] && rm -rf "$stage"
  return $rc
}

ha_cfg_undo() {
  say "HAOS: отменить последнюю загрузку конфигурации"
  hacfg_target || return 1
  local opts=()
  yes_no "Перезапустить Home Assistant и дополнения после отмены?" && opts+=(-R)
  "${HACFG[@]}" "${opts[@]}" --undo "$HA_SSH_HOST"
}

# ------------------------------------------------- Panel Assistant: HTTP-API ha-paneld на панели (порт 8888)
PA_HTTP_PORT=8888

pa_http_base() { # адрес API ha-paneld → PA_BASE
  need curl "sudo pacman -S curl" || return 1
  local ip="$PANEL_IP"
  [[ -z "$ip" ]] && adb_alive && ip=$(panel_ip)
  PANEL_IP=$(ask "IP панели" "$ip"); [[ -n "$PANEL_IP" ]] || return 1; save_conf
  PA_BASE="http://$PANEL_IP:$PA_HTTP_PORT/api/v1"
  curl -fsS -m 8 -o /dev/null "http://$PANEL_IP:$PA_HTTP_PORT/health" && return 0
  err "Панель не отвечает на http://$PANEL_IP:$PA_HTTP_PORT — Panel Assistant (ha-paneld) не запущен или IP другой."
  return 1
}

pa_req() { # pa_req <метод> <путь> <файл ответа> [аргументы curl…] → HTTP-код; ждёт подтверждения на панели
  local m="$1" p="$2" out="$3" code try; shift 3
  for try in 1 2 3 4; do
    code=$(curl -sS -m 300 -o "$out" -w '%{http_code}' -X "$m" "$PA_BASE$p" "$@") || code=000
    if [[ "$code" == 202 ]] && grep -q 'approval-required' "$out" 2>/dev/null; then
      warn "Панель просит подтверждения: разрешите запрос на экране панели (или в Home Assistant), затем нажмите Enter." >&2
      pause; continue
    fi
    break
  done
  echo "$code"
}

pa_cfg_export() {
  say "Panel Assistant: скачать настройки панели"
  pa_http_base || return 1
  local dir="$WORKDIR/pa-config" q="" f code
  mkdir -p "$dir"
  echo "Обычно — без паролей (MQTT, вход в HA и т. п.): так удобно хранить, сравнивать и переносить настройки."
  yes_no "Включить и пароли (панель попросит подтверждение, файл будет секретным)?" && q="?include_secrets=1"
  f="$dir/pa-config-${PANEL_IP//./-}-$(stamp)${q:+-secrets}.json"
  code=$(pa_req GET "/config/export$q" "$f")
  [[ "$code" == 200 ]] || { err "Панель ответила $code: $(head -c 300 "$f" 2>/dev/null)"; rm -f "$f"; return 1; }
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
  ok "Настройки панели: $f"
}

pa_cfg_import() {
  say "Panel Assistant: загрузить настройки на панель"
  pa_http_base || return 1
  local f mode="" out code exp
  f=$(pick_file "$WORKDIR/pa-config" '*.json' "Файл настроек"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "Нет файла $f"; return 1; }
  yes_no "Файл с другой панели (перенести только общие параметры, без паролей и того, что привязано к панели)?" && mode="mode=fleet"
  out=$(mktemp)
  code=$(pa_req POST "/config/import?dry_run=1${mode:+&$mode}" "$out" -H 'Content-Type: application/json' --data-binary "@$f")
  [[ "$code" == 200 ]] || { err "Панель не приняла файл ($code): $(head -c 400 "$out")"; rm -f "$out"; return 1; }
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
  if [[ "${exp%% *}" == 0 ]]; then ok "Изменений нет — на панели уже эти настройки."; rm -f "$out"; return 0; fi
  echo "Изменится параметров: ${exp%% *}"
  if yes_no "Применить на панели?"; then
    code=$(pa_req POST "/config/import?expected_cfg=${exp#* }${mode:+&$mode}" "$out" -H 'Content-Type: application/json' --data-binary "@$f")
    case "$code" in
      200) ok "Готово: $(head -c 300 "$out")"; echo "Вернуть как было: меню 9 → 7 (откат к прежней ревизии)." ;;
      409) err "Настройки на панели изменились после проверки — повторите." ;;
      *)   err "Панель ответила $code: $(head -c 400 "$out")" ;;
    esac
  fi
  rm -f "$out"
}

pa_cfg_revisions() {
  say "Panel Assistant: откат настроек к прежней ревизии"
  pa_http_base || return 1
  local out code id; out=$(mktemp)
  code=$(pa_req GET /config/revisions "$out")
  [[ "$code" == 200 ]] || { err "Панель ответила $code"; rm -f "$out"; return 1; }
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
  id=$(ask "Номер ревизии (пусто — отмена)" "")
  [[ "$id" =~ ^[0-9]+$ ]] || { rm -f "$out"; return 0; }
  code=$(pa_req POST "/config/revisions/$id/restore" "$out")
  [[ "$code" == 200 ]] && ok "Настройки возвращены: $(head -c 300 "$out")" || err "Панель ответила $code: $(head -c 300 "$out")"
  rm -f "$out"
}

pa_full_backup() {
  say "Panel Assistant: полный бэкап панели (зашифрованный .hpb)"
  pa_http_base || return 1
  local dir="$WORKDIR/pa-config" pw pw2 f code tmp comp=false
  echo "В архиве — все настройки ha-paneld, включая пароли; он шифруется паролем, который вы зададите."
  read -r -s -p "Пароль для архива: " pw; echo; read -r -s -p "Ещё раз: " pw2; echo
  [[ -n "$pw" && "$pw" == "$pw2" ]] || { err "Пароль пустой или не совпал"; return 1; }
  yes_no "Добавить вход приложения HA Companion (если оно стоит на панели)?" && comp=true
  mkdir -p "$dir"; tmp=$(mktemp); chmod 600 "$tmp"; printf '%s' "$pw" > "$tmp"; pw=""; pw2=""
  f="$dir/pa-backup-${PANEL_IP//./-}-$(stamp).hpb"
  code=$(pa_req POST /backup "$f" --data-urlencode "passphrase@$tmp" --data-urlencode "include_companion=$comp")
  rm -f "$tmp"
  [[ "$code" == 200 ]] || { err "Панель ответила $code: $(head -c 300 "$f" 2>/dev/null)"; rm -f "$f"; return 1; }
  chmod 600 "$f"; ok "Бэкап панели: $f ($(hbytes "$(stat -c %s "$f")"))"
  warn "Пароль архива нигде не сохраняется — без него восстановить нельзя. Архив не выкладывайте."
}

pa_full_restore() {
  say "Panel Assistant: восстановить панель из бэкапа .hpb"
  pa_http_base || return 1
  local f pw hdr out code
  f=$(pick_file "$WORKDIR/pa-config" '*.hpb' "Файл бэкапа"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "Нет файла $f"; return 1; }
  read -r -s -p "Пароль архива: " pw; echo
  hdr=$(mktemp); chmod 600 "$hdr"; printf 'X-Backup-Passphrase: %s\n' "$pw" > "$hdr"; pw=""; out=$(mktemp)
  code=$(pa_req POST "/restore?dry_run=1" "$out" -H "@$hdr" -H 'Content-Type: application/octet-stream' --data-binary "@$f")
  if [[ "$code" != 200 ]]; then
    err "Проверка архива не прошла ($code): $(head -c 400 "$out")"
  else
    echo "Архив: $(head -c 600 "$out")"
    if confirm_word "Восстановление перезапишет настройки Panel Assistant на панели (и вход HA Companion, если он есть в архиве)."; then
      code=$(pa_req POST /restore "$out" -H "@$hdr" -H 'Content-Type: application/octet-stream' --data-binary "@$f")
      [[ "$code" == 200 ]] && ok "Восстановлено: $(head -c 400 "$out")" || err "Панель ответила $code: $(head -c 400 "$out")"
    fi
  fi
  rm -f "$hdr" "$out"
}

menu_haconf() {
  echo "${B}9. Конфигурация Home Assistant OS и Panel Assistant${N}"
  echo "  Home Assistant OS — по SSH (tools/ha-config.sh), пароли не покидают сервер:"
  echo "  1) Скачать конфигурацию HA и дополнений на ПК (и в git-репозиторий)"
  echo "  2) Загрузить изменения в HA (отличия → копия на сервере → проверка → откат при ошибке)"
  echo "  3) Отменить последнюю загрузку"
  echo "  4) Указать git-репозиторий конфигурации${HA_GIT_DIR:+ (сейчас: $HA_GIT_DIR)}"
  echo "  Panel Assistant на панели — HTTP-API ha-paneld, порт $PA_HTTP_PORT:"
  echo "  5) Скачать настройки панели (JSON)"
  echo "  6) Загрузить настройки на панель (сначала показ изменений)"
  echo "  7) Откатить настройки панели к прежней ревизии"
  echo "  8) Полный бэкап панели (.hpb, зашифрованный)"
  echo "  9) Восстановить панель из .hpb"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) ha_cfg_pull ;;
    2) ha_cfg_restore ;;
    3) ha_cfg_undo ;;
    4) ha_cfg_git_dir && ok "Репозиторий: $HA_GIT_DIR" ;;
    5) pa_cfg_export ;;
    6) pa_cfg_import ;;
    7) pa_cfg_revisions ;;
    8) pa_full_backup ;;
    9) pa_full_restore ;;
    *) return ;;
  esac
}

# =============================================================================
#  10. ДАШБОРДЫ HOME ASSISTANT
# =============================================================================
DASH_DIR="$WORKDIR/dashboards"

dash_tool() { # tools/ha_dash.py, адрес HA и токен администратора (только в памяти)
  DASH_PY="$SCRIPT_DIR/tools/ha_dash.py"
  [[ -f "$DASH_PY" ]] || { err "Нет $DASH_PY — скачайте весь репозиторий (папка tools рядом со скриптом)."; return 1; }
  need python3 "sudo pacman -S python" || return 1
  HA_URL=$(ask "Адрес Home Assistant" "$HA_URL"); save_conf
  if [[ -z "$HA_TOKEN" ]]; then
    echo "Нужен долгосрочный токен пользователя-АДМИНИСТРАТОРА: профиль → Безопасность → Долгосрочные токены доступа."
    echo "Токен пользователя панели (без прав администратора) не подойдёт. На диск токен не сохраняется."
    read -r -s -p "Токен: " HA_TOKEN; echo
  fi
  [[ -n "$HA_TOKEN" ]]
}

dash_run() { # dash_run <команда ha_dash.py> …
  HA_URL="$HA_URL" HA_TOKEN="$HA_TOKEN" SMT156_LANG="$SMT156_LANG" python3 -I "$DASH_PY" "$@"
  local rc=$?
  [[ $rc == 4 ]] && HA_TOKEN=""      # токен не принят — спросить заново в следующий раз
  return $rc
}

dash_download() {
  say "Дашборды: скачать с Home Assistant в файлы YAML"
  dash_tool || return 1
  dash_run list || return 1
  local u d
  u=$(ask "Какой дашборд (адрес из списка; all — все)" all)
  if [[ "$u" == all ]]; then d="$DASH_DIR/$(stamp)"; dash_run get-all "$d" && ok "Папка: $d"
  else dash_run get "$u" "$DASH_DIR/$u-$(stamp).yaml"; fi
}

dash_upload() {
  say "Дашборды: загрузить файл в существующий дашборд"
  echo "Для дашбордов, созданных в интерфейсе HA. Текущая версия сначала сохраняется в $DASH_DIR/backup."
  echo "Дашборд в режиме YAML (configuration.yaml) — это файл конфигурации: меняйте его и загружайте пунктом 9 → 2."
  dash_tool || return 1
  dash_run list || return 1
  local u f
  u=$(ask "Адрес дашборда (lovelace — «Обзор»)" ""); [[ -n "$u" ]] || return 0
  f=$(pick_file "$DASH_DIR" '*.yaml' "Файл (.yaml или .json)"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "Нет файла $f"; return 1; }
  yes_no "Заменить дашборд «$u» содержимым $f?" || return 0
  dash_run put "$u" "$f" --backup-dir "$DASH_DIR/backup"
}

dash_install() {
  say "Дашборды: установить дашборд из файла как новый"
  echo "Создаётся дашборд в режиме интерфейса (потом его можно править в HA). Файл — YAML или JSON дашборда,"
  echo "например dashboards/panel_smt156.yaml из репозитория конфигурации. Если такой адрес уже есть — он заменяется"
  echo "(прежняя версия сохраняется в $DASH_DIR/backup)."
  dash_tool || return 1
  local f u title icon side=()
  f=$(ask "Файл дашборда" "${HA_GIT_DIR:+$HA_GIT_DIR/dashboards/panel_smt156.yaml}"); f="${f/#\~/$HOME}"
  [[ -f "$f" ]] || { err "Нет файла $f"; return 1; }
  u=$(ask "Адрес дашборда (строчная латиница, с дефисом)" "dashboard-smt156")
  title=$(ask "Название" "SMT156")
  icon=$(ask "Значок" "mdi:tablet-dashboard")
  yes_no "Скрыть из боковой панели HA?" && side=(--no-sidebar)
  dash_run put "$u" "$f" --create --title "$title" --icon "$icon" "${side[@]}" --backup-dir "$DASH_DIR/backup" || return 1
  open_url "${HA_URL%/}/$u"
  yes_no "Сделать его домашним экраном панели (Panel Assistant → Home dashboard)?" && dash_set_home "$u"
  return 0
}

dash_set_home() { # dash_set_home [адрес дашборда] — сущность Panel Assistant «Home dashboard»
  say "Дашборды: домашний экран панели"
  dash_tool || return 1
  local rows ent val
  rows=$(dash_run pa-home) || return 1
  awk -F'\t' '{printf "  %s = %s\n", $1, $2}' <<<"$rows"
  ent=$(ask "Сущность" "$(head -1 <<<"$rows" | cut -f1)")
  val=$(ask "Дашборд/вид, например dashboard-smt156/home" "${1:+$1/home}")
  [[ -n "$val" ]] || return 0
  dash_run set-home "$ent" "$val"
}

menu_dash() {
  echo "${B}10. Дашборды Home Assistant${N}"
  echo "  1) Список дашбордов"
  echo "  2) Скачать дашборд(ы) в файлы YAML"
  echo "  3) Загрузить файл в существующий дашборд"
  echo "  4) Установить дашборд из файла как новый (например, дашборд панели SMT156)"
  echo "  5) Домашний дашборд панели (Panel Assistant)"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) dash_tool && dash_run list ;;
    2) dash_download ;;
    3) dash_upload ;;
    4) dash_install ;;
    5) dash_set_home ;;
    *) return ;;
  esac
}

# =============================================================================
#  11. ДОМОФОН DAHUA: МЕЛОДИИ И LINPHONE
# =============================================================================
LIN_PKG=org.linphone

dahua_dir() { # папка проекта домофона (dahua-vto2311-home-assistant) → DAHUA_DIR
  local d
  d=$(ask "Папка проекта домофона (dahua-vto2311-home-assistant)" "${DAHUA_DIR:-$HOME/dahua-vto2311-home-assistant}")
  d="${d/#\~/$HOME}"
  [[ -d "$d/media/doorbell_sounds" || -d "$d/linphone" ]] || { err "В $d нет media/doorbell_sounds и linphone — это не тот проект"; return 1; }
  DAHUA_DIR="$d"; save_conf
}

ring_sources() { # ring_sources <файл|папка> → список аудиофайлов (по одному в строке)
  local s="$1"
  if [[ -d "$s" ]]; then
    find "$s" -maxdepth 1 -type f \( -iname '*.mp3' -o -iname '*.ogg' -o -iname '*.wav' -o -iname '*.m4a' \
      -o -iname '*.flac' -o -iname '*.opus' -o -iname '*.aac' \) | sort
  elif [[ -f "$s" ]]; then echo "$s"; fi
}

ring_name() { # безопасное имя файла: кириллица → латиница, остальное → «_» (только A-Z a-z 0-9 . _ -)
  python3 -I -c 'import re,sys
t=dict(zip("абвгдеёжзийклмнопрстуфхцчшщъыьэюя","a b v g d e e zh z i y k l m n o p r s t u f kh ts ch sh shch _ y _ e yu ya".split()))
n=sys.argv[1].rsplit("/",1)[-1]
n="".join(t.get(c.lower(),c).capitalize() if c.isupper() and c.lower() in t else t.get(c,c) for c in n)
n=re.sub(r"[^A-Za-z0-9._-]+","_",n).replace("_.",".").strip("_")
n="melody"+n if not n or n.startswith(".") else n
print(re.sub(r"_+","_",n))' "$1"
}

ring_ask_src() { # спросить файл или папку мелодий (по умолчанию звуки проекта домофона)
  local def=""
  [[ -n "$DAHUA_DIR" && -d "$DAHUA_DIR/media/doorbell_sounds" ]] && def="$DAHUA_DIR/media/doorbell_sounds"
  local s; s=$(ask "Файл мелодии или папка с мелодиями (mp3, ogg, wav, m4a, flac)" "$def"); echo "${s/#\~/$HOME}"
}

ring_query() { # ring_query <where> → строки «id|имя|папка» из медиатеки Android (внешняя память)
  ash "content query --uri content://media/external/audio/media --projection _id:_display_name:relative_path --where \"$1\"" |
    sed -n 's/^Row: [0-9]* _id=\([0-9]*\), _display_name=\(.*\), relative_path=\(.*\)$/\1|\2|\3/p'
}

ring_scan() { # ring_scan <имя> <папка> → content:// мелодии, когда медиатека её увидит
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
  [[ "$(ash "settings get system $1")" == "$2" ]] && ok "Android: $1 = $2" || err "Не удалось записать $1"
}

ring_upload() {
  say "Мелодия на панель — в список системных звуков Android"
  connect_panel || return 1
  local src dir kind f n uri cnt=0 last="" files
  src=$(ring_ask_src)
  files=$(ring_sources "$src"); [[ -n "$files" ]] || { err "Нет аудиофайлов: $src"; return 1; }
  echo "  1) Ringtones — мелодии вызова: рингтон Linphone, долгий звонок (рекомендуется для домофона)"
  echo "  2) Notifications — звуки уведомлений, короткий сигнал"
  echo "  3) Alarms — будильники и сирены"
  case "$(ask "Папка на панели" 1)" in
    2) dir=Notifications; kind=notification_sound ;;
    3) dir=Alarms; kind=alarm_alert ;;
    *) dir=Ringtones; kind=ringtone ;;
  esac
  ash "mkdir -p /sdcard/$dir" >/dev/null
  while IFS= read -r f; do
    n=$(ring_name "$f")
    adb -s "$SERIAL" push "$f" "/sdcard/$dir/$n" >/dev/null 2>&1 || { err "$n: не удалось скопировать"; continue; }
    if uri=$(ring_scan "$n" "$dir"); then ok "$dir/$n → $uri"; last="$uri"; cnt=$((cnt + 1))
    else warn "$dir/$n скопирован, но медиатека его пока не видит — перезагрузите панель, после этого он появится."; fi
  done <<<"$files"
  (( cnt > 0 )) || return 0
  if (( cnt == 1 )) && yes_no "Сделать её звуком Android по умолчанию ($kind)?"; then ring_set_default "$kind" "$last"; fi
  echo "Рингтон Linphone: пункт 11 → 4 предложит выбрать мелодию при создании конфига,"
  echo "или в Linphone на панели: Настройки → Вызовы → Мелодия звонка."
}

ring_manage() {
  say "Мелодии на панели"
  connect_panel || return 1
  local rows i=0 id name rel mark sel act cur_r cur_n cur_a
  rows=$(ring_query "relative_path IN ('Ringtones/','Notifications/','Alarms/')")
  [[ -n "$rows" ]] || { warn "Своих мелодий в Ringtones / Notifications / Alarms нет — пункт 11 → 1."; return 0; }
  cur_r=$(ash "settings get system ringtone"); cur_n=$(ash "settings get system notification_sound"); cur_a=$(ash "settings get system alarm_alert")
  while IFS='|' read -r id name rel; do
    i=$((i + 1)); mark=""
    [[ "${cur_r%%\?*}" == */$id ]] && mark+=" [звонок]"
    [[ "${cur_n%%\?*}" == */$id ]] && mark+=" [уведомления]"
    [[ "${cur_a%%\?*}" == */$id ]] && mark+=" [будильник]"
    printf '  %2d) %s%s%s\n' "$i" "$rel" "$name" "$mark"
  done <<<"$rows"
  sel=$(ask "Номер мелодии (пусто — выход)" "")
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= i )) || return 0
  IFS='|' read -r id name rel <<<"$(sed -n "${sel}p" <<<"$rows")"
  echo "  1) Мелодия звонка по умолчанию   2) Звук уведомлений   3) Будильник   4) Удалить с панели"
  act=$(ask "Действие" 1)
  case "$act" in
    1) ring_set_default ringtone "content://media/external/audio/media/$id" ;;
    2) ring_set_default notification_sound "content://media/external/audio/media/$id" ;;
    3) ring_set_default alarm_alert "content://media/external/audio/media/$id" ;;
    4) yes_no "Удалить $rel$name?" && { ash "content delete --uri content://media/external/audio/media/$id" >/dev/null
         ash "rm -f '/sdcard/$rel$name'" >/dev/null; ok "Удалено: $rel$name"; } ;;
  esac
}

ring_pick_panel() { # выбрать мелодию на панели для Linphone → content:// (пусто — системная)
  local rows i=0 id name rel sel
  rows=$(ring_query "relative_path IN ('Ringtones/','Notifications/','Alarms/')")
  [[ -n "$rows" ]] || return 0
  echo "Мелодия звонка Linphone на панели:" >&2
  echo "   0) системная мелодия звонка" >&2
  while IFS='|' read -r id name rel; do i=$((i + 1)); printf '  %2d) %s%s\n' "$i" "$rel" "$name" >&2; done <<<"$rows"
  sel=$(ask "Номер" 0)
  [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= i )) || return 0
  echo "content://media/external/audio/media/$(sed -n "${sel}p" <<<"$rows" | cut -d'|' -f1)"
}

ring_to_ha() {
  say "Мелодия в Home Assistant — для звонка домофона (динамик Raspberry Pi) и для панели по ссылке"
  local src files f n www=0 names=()
  src=$(ring_ask_src)
  files=$(ring_sources "$src"); [[ -n "$files" ]] || { err "Нет аудиофайлов: $src"; return 1; }
  hacfg_target || return 1
  yes_no "Также положить в /config/www/doorbell_sounds (панель проигрывает звонок по ссылке /local/…)?" && www=1
  local sshc=(ssh -i "$HA_SSH_KEY" -p "$HA_SSH_PORT" -o BatchMode=yes -o ConnectTimeout=10 "$HA_SSH_USER@$HA_SSH_HOST")
  while IFS= read -r f; do
    n=$(ring_name "$f")
    "${sshc[@]}" "mkdir -p /media/doorbell_sounds && cat > '/media/doorbell_sounds/$n'" < "$f" \
      && ok "/media/doorbell_sounds/$n" || { err "$n: не удалось скопировать"; continue; }
    (( www )) && "${sshc[@]}" "d=/homeassistant; [ -d \$d ] || d=/config; mkdir -p \$d/www/doorbell_sounds && cat > \$d/www/doorbell_sounds/'$n'" < "$f" \
      && ok "/config/www/doorbell_sounds/$n"
    names+=("$n")
  done <<<"$files"
  (( ${#names[@]} )) || return 1
  echo
  echo "Чтобы мелодию можно было выбрать на дашборде, добавьте её в packages/doorbell.yaml,"
  echo "в список input_select.doorbell_chime → options (перед «random»), затем Инструменты разработчика → YAML → «Выпадающие списки»:"
  printf '      - %s\n' "${names[@]}"
  echo "Проверка: Медиа → Мои медиа → doorbell_sounds."
}

lin_installed() { # Linphone на панели? если нет — предложить поставить из F-Droid
  ash "pm list packages $LIN_PKG" | grep -qx "package:$LIN_PKG" && return 0
  warn "Linphone ($LIN_PKG) на панели не установлен."
  yes_no "Установить из F-Droid?" || return 1
  fdroid_install "$LIN_PKG" || return 1
  lin_perms
  warn "Откройте Linphone на панели один раз, примите условия и вернитесь сюда."; pause
}

lin_perms() {
  say "Linphone на панели: права для вызова поверх всех окон"
  connect_panel || return 1
  ash "pm list packages $LIN_PKG" | grep -qx "package:$LIN_PKG" || { err "Linphone не установлен (пункт 11 → 5)"; return 1; }
  local p r
  for p in RECORD_AUDIO CAMERA POST_NOTIFICATIONS BLUETOOTH_CONNECT READ_PHONE_STATE; do
    r=$(ash "pm grant $LIN_PKG android.permission.$p 2>&1")
    [[ -z "$r" ]] && ok "разрешение $p" || echo "  — $p: не требуется этой версии"
  done
  for p in SYSTEM_ALERT_WINDOW USE_FULL_SCREEN_INTENT RUN_ANY_IN_BACKGROUND; do
    r=$(ash "appops set $LIN_PKG $p allow 2>&1")
    [[ -z "$r" ]] && ok "доступ $p" || echo "  — $p: нет в этой версии Android"
  done
  ash "dumpsys deviceidle whitelist +$LIN_PKG" >/dev/null && ok "без ограничений батареи (deviceidle)"
  echo "Остальное — вручную на панели (раздел 13 проекта домофона): канал уведомлений «входящие вызовы»"
  echo "→ «Всплывающие / срочные», показывать на заблокированном экране; «Не беспокоить» выключить."
}

lin_push() { # lin_push <xml> — в Linphone на панели через adb reverse: файл не выходит за пределы ADB
  local f="$1" log pid url port rc i
  connect_panel || return 1
  lin_installed || return 1
  log=$(mktemp)
  python3 -I "$LIN_PY" serve "$f" --host 127.0.0.1 --timeout 90 > "$log" 2>/dev/null & pid=$!
  for i in $(seq 1 50); do url=$(head -1 "$log" 2>/dev/null); [[ "$url" == http* ]] && break; sleep 0.1; done
  if [[ "$url" != http* ]]; then err "Не удалось запустить раздачу файла"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1; fi
  port=${url##*:}; port=${port%%/*}
  if ! adb -s "$SERIAL" reverse "tcp:$port" "tcp:$port" >/dev/null 2>&1; then
    err "adb reverse не сработал"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1
  fi
  ash "am start -a android.intent.action.VIEW -d 'linphone-config:$url' -p $LIN_PKG" >/dev/null
  echo "Linphone на панели забирает настройки (до 90 с)…"
  wait "$pid"; rc=$?
  adb -s "$SERIAL" reverse --remove "tcp:$port" >/dev/null 2>&1; rm -f "$log"
  if (( rc == 0 )); then
    ok "Linphone получил настройки. Через несколько секунд аккаунт должен стать «Подключён»."
    echo "Проверка: позвоните с телефона на этот номер или нажмите кнопку на вызывной панели."
  else
    err "Linphone не забрал файл за 90 с."
    echo "  Откройте Linphone на панели (при первом запуске — примите условия) и повторите 11 → 4."
    echo "  Если Linphone сообщит об ошибке настройки: Настройки → Дополнительно → «URL удалённой настройки» — очистите."
  fi
  return $rc
}

lin_serve_lan() { # lin_serve_lan <xml> — одноразовая ссылка в домашней сети (для телефона), 5 минут
  local f="$1" ip log pid url
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  ip=$(ask "IP этого ПК в домашней сети" "$ip"); [[ -n "$ip" ]] || return 1
  log=$(mktemp)
  python3 -I "$LIN_PY" serve "$f" --host "$ip" --timeout 300 > "$log" 2>/dev/null & pid=$!
  for _ in $(seq 1 50); do url=$(head -1 "$log" 2>/dev/null); [[ "$url" == http* ]] && break; sleep 0.1; done
  [[ "$url" == http* ]] || { err "Не удалось открыть порт на $ip"; kill "$pid" 2>/dev/null; rm -f "$log"; return 1; }
  echo "Одноразовая ссылка (5 минут, скачать можно один раз):"
  echo "  ${B}$url${N}"
  if command -v qrencode >/dev/null; then qrencode -t ansiutf8 "$url"
  else echo "  (QR-код в терминале: sudo pacman -S qrencode)"; fi
  echo "В Linphone на телефоне: помощник настройки → «Удалённая настройка» (Remote provisioning) → ссылка или QR-код."
  local port=${url##*:}; port=${port%%/*}
  echo "Если телефон не открывает ссылку — в брандмауэре ПК разрешите входящие на порт $port."
  wait "$pid" && ok "Телефон забрал настройки." || err "За 5 минут файл никто не забрал."
  rm -f "$log"
}

lin_config() {
  say "Linphone: конфиг SIP-аккаунта для звонков с вызывной панели Dahua"
  LIN_PY="$SCRIPT_DIR/tools/linphone_cfg.py"
  [[ -f "$LIN_PY" ]] || { err "Нет $LIN_PY — скачайте весь репозиторий (папка tools рядом со скриптом)."; return 1; }
  need python3 "sudo pacman -S python" || return 1
  local who user name srv port pass pass2 ring="" out extra=()
  echo "  1) Панель SMT156 (302)   2) Телефон (301)   3) Другой номер (например, второй телефон 303)"
  who=$(ask "Для кого" 1)
  case "$who" in
    1) user=302; name="SMT156 panel"; extra=(--panel) ;;
    2) user=301; name="Phone" ;;
    *) user=303; name="Phone 2" ;;
  esac
  user=$(ask "Номер SIP (как в pjsip_custom.conf)" "$user")
  name=$(ask "Имя в Linphone" "$name")
  SIP_SERVER=$(ask "Адрес SIP-сервера (Asterisk на Home Assistant)" "${SIP_SERVER:-$(sed -E 's#^https?://##; s#[:/].*##' <<<"$HA_URL")}")
  port=$(ask "Порт SIP" 5060)
  save_conf
  read -r -s -p "Пароль SIP-аккаунта $user (CHANGE_ME_… из pjsip_custom.conf; на диск не сохраняется): " pass; echo
  read -r -s -p "Ещё раз: " pass2; echo
  [[ -n "$pass" && "$pass" == "$pass2" ]] || { err "Пароль пустой или не совпал"; return 1; }
  [[ "$who" == 1 ]] && connect_panel && ring=$(ring_pick_panel)
  out="$WORKDIR/linphone/linphone-$user.xml"; mkdir -p "$WORKDIR/linphone"; chmod 700 "$WORKDIR/linphone"
  LINPHONE_PASS="$pass" python3 -I "$LIN_PY" make "$out" --server "$SIP_SERVER" --user "$user" --name "$name" \
    --port "$port" ${ring:+--ring "$ring"} "${extra[@]}" >/dev/null || { pass=""; pass2=""; return 1; }
  pass=""; pass2=""
  ok "Конфиг Linphone: $out${ring:+ (мелодия $ring)}"
  warn "В файле пароль SIP — не публикуйте и не кладите в /config/www."
  if [[ "$who" == 1 ]]; then
    yes_no "Загрузить его в Linphone на панели сейчас?" && lin_push "$out"
  else
    yes_no "Передать на телефон по Wi-Fi (одноразовая ссылка и QR-код)?" && lin_serve_lan "$out"
  fi
  return 0
}

menu_doorbell() {
  echo "${B}11. Домофон Dahua: мелодии и Linphone${N}"
  echo "  Мелодии:"
  echo "  1) Загрузить мелодию на панель (Ringtones / Notifications / Alarms) — видна в системных звуках"
  echo "  2) Мелодии на панели: список, звук по умолчанию, удалить"
  echo "  3) Загрузить мелодию в Home Assistant (звонок домофона, /media/doorbell_sounds)"
  echo "  Linphone:"
  echo "  4) Конфиг Linphone (панель 302 / телефон 301) — создать и загрузить"
  echo "  5) Установить Linphone на панель (F-Droid)"
  echo "  6) Права Linphone на панели: поверх окон, уведомления, микрофон, батарея"
  echo "  7) Папка проекта домофона${DAHUA_DIR:+ (сейчас: $DAHUA_DIR)}"
  echo "  0) Назад"
  case "$(ask "Выбор" 1)" in
    1) ring_upload ;;
    2) ring_manage ;;
    3) ring_to_ha ;;
    4) lin_config ;;
    5) connect_panel && { fdroid_install "$LIN_PKG" && lin_perms
         echo "Откройте Linphone на панели один раз и примите условия, затем 11 → 4."; } ;;
    6) lin_perms ;;
    7) dahua_dir && ok "Проект: $DAHUA_DIR" ;;
    *) return ;;
  esac
}

main_menu() {
  load_conf
  while true; do
    echo
    echo "${B}SMT156 сервис v$VERSION${N}   подключение: ${SERIAL:-нет}${LINK:+ ($LINK)}   папка: $WORKDIR"
    echo "  1) Бэкап (сеть Ethernet/Wi-Fi или USB)"
    echo "  2) Откат Panel Assistant"
    echo "  3) Прошивка новой версией + установка Panel Assistant"
    echo "  4) Диагностика SMT156"
    echo "  5) README по устройству"
    echo "  6) Zigbee → Home Assistant (ZHA или MQTT)"
    echo "  7) Мост реле / IO / ИК → Home Assistant (panel_bridge)"
    echo "  8) Установка APK (файлы с ПК, F-Droid), удаление приложений"
    echo "  9) Конфигурация HAOS и Panel Assistant: скачать / загрузить"
    echo " 10) Дашборды Home Assistant: скачать / загрузить / установить"
    echo " 11) Домофон Dahua: мелодии и Linphone на панели"
    echo "  c) Сменить подключение      q) Выход"
    local c; read -r -p "Выбор: " c || { echo; exit 0; }   # Ctrl+D — выход
    case "$c" in
      1) menu_backup ;; 2) menu_rollback ;; 3) menu_flash ;; 4) menu_diag ;; 5) menu_readme ;; 6) menu_zigbee ;; 7) menu_bridge ;; 8) menu_apk ;; 9) menu_haconf ;; 10) menu_dash ;; 11) menu_doorbell ;;
      c|C) SERIAL=""; LINK=""; ROOT=""; connect_panel ;;
      q|Q|0) exit 0 ;;
      *) warn "Неизвестный пункт" ;;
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
