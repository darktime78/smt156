# Changelog / История изменений

## 1.9 — 2026-12-06
- EN: If the panel is already in Loader/MaskROM, the USB ADB connection no longer shows the "enable USB debugging" instructions and does not wait 90 s: it says ADB does not work in this mode and offers to reboot the panel into Android (rkdeveloptool rd) or use menu 1 → 2. A network ADB failure also mentions Loader mode.
- RU: Если панель уже в Loader/MaskROM, подключение по USB через ADB больше не выводит инструкцию про «Отладку по USB» и не ждёт 90 с: скрипт сообщает, что ADB в этом режиме не работает, и предлагает перезагрузить панель в Android (rkdeveloptool rd) или использовать меню 1 → 2. При ошибке сетевого ADB тоже подсказывает про Loader.

## 1.8 — 2026-12-06
- EN: "Switching the panel to Loader mode" no longer hangs: `adb reboot loader` (often stuck over network ADB) and `adb get-state` are time-limited; a reminder that Loader also needs a USB cable when the panel is connected over the network.
- RU: «Перевожу панель в режим Loader» больше не зависает: `adb reboot loader` (по сетевому ADB часто не возвращается) и `adb get-state` ограничены по времени; напоминание, что для Loader при подключении по сети нужен и USB-кабель.

## 1.7 — 2026-12-06
- EN: Fix: Loader detection. rkdeveloptool prints "… LocationID=303 Loader" (no "Mode="), so the script never saw the panel in Loader. Detection now accepts both formats and falls back to lsusb (2207:xxxx); if only lsusb sees the panel, the script checks rkdeveloptool under sudo and offers the udev rule.
- RU: Исправлено определение режима Loader. rkdeveloptool пишет «… LocationID=303 Loader» (без «Mode=»), поэтому скрипт не замечал панель в Loader. Теперь понимаются оба формата, есть запасная проверка через lsusb (2207:xxxx); если панель видит только lsusb, скрипт проверяет rkdeveloptool через sudo и предлагает правило udev.

## 1.6 — 2026-12-06
- EN: Loader-mode backup: works when the panel is already in Loader (stuck on the logo) without ADB; USB and permission checks (lsusb, "Creating Comm Object failed"); udev rule or sudo for rkdeveloptool; MaskROM with MiniLoaderAll.bin; sector count from "Flash Size: N MB"; menu 1 → 5 USB check with hints; retry instead of a hard 60 s timeout.
- RU: Бэкап в режиме Loader: работает, если панель уже в Loader (висит на логотипе) и ADB нет; проверка USB и прав (lsusb, «Creating Comm Object failed»); правило udev или sudo для rkdeveloptool; MaskROM с MiniLoaderAll.bin; число секторов из «Flash Size: N MB»; меню 1 → 5 — проверка USB с подсказками; повтор вместо жёсткого тайм-аута 60 с.

## 1.5 — 2026-12-06
- EN: bellows (Zigbee network backup, menu 6 → 5) works on Python 3.14: run through a wrapper that creates the asyncio event loop; hints for common bellows errors; empty backup files are removed.
- RU: bellows (бэкап сети Zigbee, меню 6 → 5) работает на Python 3.14: запуск через обёртку, создающую цикл событий asyncio; подсказки по типичным ошибкам bellows; пустые файлы бэкапа удаляются.

## 1.4 — 2026-12-06
- EN: Backup download progress: bar, percent, downloaded/total, current speed, time left; final line with time and average speed. Works for network/USB ADB backups (whole eMMC, boot0/1, each partition) and for Loader mode (rkdeveloptool rl). Without a terminal (log) — one line every 30 s.
- RU: Индикатор скачивания бэкапа: полоса, процент, скачано/всего, текущая скорость, оставшееся время; итоговая строка со временем и средней скоростью. Работает для бэкапа по сети/USB через ADB (весь eMMC, boot0/1, каждый раздел) и в режиме Loader (rkdeveloptool rl). Без терминала (лог) — строка раз в 30 с.

## 1.3 — 2026-12-06
- EN: Zigbee menu 6 → 5 backs up module firmware info, stack configuration, CTUNE and the Zigbee network (bellows) into a module profile; 7 downloads darkxst builds and only compares them with the profile; 9 compares any `.gbl`. English version of the script and README; language switch `--lang` / `SMT156_LANG` / locale.
- RU: Меню Zigbee 6 → 5 сохраняет данные прошивки модуля, конфигурацию стека, CTUNE и сеть Zigbee (bellows) в профиль модуля; 7 скачивает сборки darkxst и только сравнивает их с профилем; 9 сравнивает любой `.gbl`. Английская версия скрипта и README; выбор языка `--lang` / `SMT156_LANG` / локаль.

## 1.2
- EN: EFR32 flashing via universal-silabs-flasher (pipx), darkxst firmware catalog, bridge speed.
- RU: Прошивка EFR32 через universal-silabs-flasher (pipx), каталог прошивок darkxst, скорость моста.

## 1.1
- EN: Zigbee → ZHA bridge (TCP 6638), MQTT mode, network vs USB backup comparison.
- RU: Мост Zigbee → ZHA (TCP 6638), режим MQTT, сравнение бэкапа по сети и по USB.

## 1.0
- EN: Backup, Panel Assistant rollback, flashing, diagnostics, README.
- RU: Бэкап, откат Panel Assistant, прошивка, диагностика, README.
