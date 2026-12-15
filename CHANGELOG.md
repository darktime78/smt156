# Changelog / История изменений

## 3.14 — 2026-12-15
- EN: `03-ir/ir-profile.sh` leaves out the keys Android keeps for itself (POWER, WAKEUP, SLEEP): they never reach the accessibility service, so a profile mapping for them would never fire. `03-ir/PR.md` lists the receiver's 14 declared keys.
- RU: `03-ir/ir-profile.sh` пропускает кнопки, которые Android оставляет себе (POWER, WAKEUP, SLEEP): до службы специальных возможностей они не доходят, и сопоставление в профиле никогда бы не сработало. В `03-ir/PR.md` перечислены 14 кнопок, объявленных приёмником.

## 3.13 — 2026-12-14
- EN: `upstream/panel-assistant/` split into one pull request per interface: `01-relays/` (as before), `02-inputs/` — IO-1/IO-2 dry contacts as binary sensors (new `hardware.input_gpio_control`, read every 200 ms, reviewed mapping on the SMT156 build only) plus the matching ha-integration change (catalogue family `input`, names in 11 languages), `03-ir/` — `ir-profile.sh` reads the IR receiver's keys and Android key layout from the panel over adb and writes them into the profile as named Android inputs, with a test, `04-rs485/ISSUE.md` — a proposal to discuss before any code. `apply.sh --step relays|inputs|ha-inputs|ir` builds each step on top of the previous one, moves it onto main once the previous pull request is merged, and refuses `--pr` until then.
- RU: `upstream/panel-assistant/` разбит на pull request по интерфейсам: `01-relays/` (как было), `02-inputs/` — сухие контакты IO-1/IO-2 как бинарные датчики (новое `hardware.input_gpio_control`, опрос каждые 200 мс, проверенная разводка только на сборке SMT156) и соответствующее изменение ha-integration (семейство `input` в каталоге, названия на 11 языках), `03-ir/` — `ir-profile.sh` по adb читает с панели кнопки ИК-приёмника и раскладку Android и записывает их в профиль как именованные входы Android, с тестом, `04-rs485/ISSUE.md` — предложение для обсуждения до кода. `apply.sh --step relays|inputs|ha-inputs|ir` строит каждый шаг поверх предыдущего, переносит его на main после слияния предыдущего pull request и до этого не даёт `--pr`.

## 3.12 — 2026-12-14
- EN: `upstream/panel-assistant/` — ready for the pull request agreed in panel-assistant/android#236: the patch rebased onto main `3cc43b5`; `apply.sh` builds in the project's Docker toolchain image (or with `--local` and your own SDK), runs the relay/profile tests or everything with `--full`, builds the debug APK with `--apk`, commits under your git identity and opens the pull request with `--pr`; `setup-sdk.sh` installs JDK 17 and the Android SDK on Arch; `PR.md` closes #236 and marks the places to fill in with `FILL:`; the READMEs describe the whole procedure, including the test on the panel and the return to the released app.
- RU: `upstream/panel-assistant/` — всё для pull request, согласованного в panel-assistant/android#236: патч перенесён на main `3cc43b5`; `apply.sh` собирает в образе Docker проекта (или с `--local` на своём SDK), запускает тесты реле и профилей или все с `--full`, собирает отладочный APK с `--apk`, делает коммит от вашего имени и открывает pull request с `--pr`; `setup-sdk.sh` ставит JDK 17 и Android SDK на Arch; `PR.md` закрывает #236, места для заполнения помечены `FILL:`; в README весь порядок, включая проверку на панели и возврат к выпущенному приложению.

## 3.11 — 2026-12-13
- EN: `bridge/cpp/panel_bridge.cpp` — a native C++17 version of panel_bridge 3.7 (own MQTT 3.1.1 client and JSON reader, libc only; same settings, topics and entities), built on the panel with clang in Termux. `install-termux.sh` gets `--cpp` / `--python` and keeps the variant on `--update`; menu 7 asks for the variant on install and update, status shows it. `tools/zigbee-fw.sh` — standalone: which firmware the EFR32 module runs (EmberZNet/EZSP), network backup/restore, GBL suitability check, flash with safeguards, Zigbee2MQTT (ember over TCP) settings from the backup. `upstream/panel-assistant/` — a patch for Panel Assistant adding the ZX-SMT156 relays (GPIO 3/2 on /dev/gpio_control, bound to the SMT156 build string) with tests, plus issue and pull-request text and `apply.sh`.
- RU: `bridge/cpp/panel_bridge.cpp` — нативная версия panel_bridge 3.7 на C++17 (свой клиент MQTT 3.1.1 и разбор JSON, только libc; те же настройки, топики и сущности), собирается на панели компилятором clang в Termux. У `install-termux.sh` появились `--cpp` / `--python`, при `--update` вариант сохраняется; меню 7 спрашивает вариант при установке и обновлении, статус его показывает. `tools/zigbee-fw.sh` — отдельный скрипт: какая прошивка в модуле EFR32 (EmberZNet/EZSP), копия и восстановление сети, проверка образа GBL, прошивка с проверками, настройки Zigbee2MQTT (ember по TCP) из копии. `upstream/panel-assistant/` — патч для Panel Assistant с реле ZX-SMT156 (GPIO 3/2 на /dev/gpio_control, только на сборке SMT156) и тестами, текст issue и pull request, `apply.sh`.

## 3.10 — 2026-12-13
- EN: panel_bridge 3.7: optional illuminance (`ENABLE_LIGHT`) read straight from the «lightsensor-level» input — the current level via EVIOCGABS at start, then every change — published as an «Osveshchennost» sensor in the firmware's lux steps (10…10240). Works around Android's on-change light sensor leaving Panel Assistant's Illuminance empty after an app restart until the light level changes. The question is in menu 7 → 5; the script expects bridge 3.7.
- RU: panel_bridge 3.7: освещённость по желанию (`ENABLE_LIGHT`) прямо с устройства ввода «lightsensor-level» — текущий уровень через EVIOCGABS при запуске, затем каждое изменение — публикуется сенсором «Osveshchennost» в люксах по ступеням прошивки (10…10240). Обходит то, что датчик Android сообщает только об изменениях и после перезапуска Panel Assistant его Illuminance пуст, пока свет не изменится. Вопрос — в меню 7 → 5; скрипт ждёт мост 3.7.

## 3.9 — 2026-12-13
- EN: Menu 11 «Dahua doorbell: melodies and Linphone»: upload melodies to the panel into Ringtones/Notifications/Alarms with a media-library scan (cmd media_scanner → MEDIA_SCANNER_SCAN_FILE → scan_volume, checked through MediaStore), transliterated names, default ringtone/notification/alarm, list/delete; upload melodies to Home Assistant over SSH (/media/doorbell_sounds, optionally /config/www/doorbell_sounds); Linphone provisioning XML (`tools/linphone_cfg.py`) for 302/301/other with the doorbell project's settings, an optional ringtone (`sound/local_ring`) and an always-on service for the panel; loading it into Linphone on the panel through `adb reverse` + `linphone-config:` (served once on 127.0.0.1), or a one-time LAN link/QR for a phone; Linphone install from F-Droid and permissions.
- RU: Меню 11 «Домофон Dahua: мелодии и Linphone»: загрузка мелодий на панель в Ringtones/Notifications/Alarms с обновлением медиатеки (cmd media_scanner → MEDIA_SCANNER_SCAN_FILE → scan_volume, проверка через MediaStore), транслитерация имён, звук по умолчанию для звонка/уведомлений/будильника, список и удаление; загрузка мелодий в Home Assistant по SSH (/media/doorbell_sounds, по желанию /config/www/doorbell_sounds); XML удалённой настройки Linphone (`tools/linphone_cfg.py`) для 302/301/другого номера с настройками проекта домофона, мелодией звонка (`sound/local_ring`) и постоянной работой службы на панели; загрузка в Linphone на панели через `adb reverse` и `linphone-config:` (файл раздаётся один раз на 127.0.0.1) или одноразовая ссылка/QR в домашней сети для телефона; установка Linphone из F-Droid и выдача прав.

## 3.8 — 2026-12-12
- EN: Menu 9 «HAOS and Panel Assistant configuration»: download/upload/undo of the Home Assistant OS configuration over SSH via `tools/ha-config.sh` (passwords redacted on the server, backup + `ha core check` + rollback on upload), sync into a git repository of the configuration (respects `.gitignore`, keeps files with REDACTED placeholders at the repository version, optional commit) and upload from it; Panel Assistant settings over the ha-paneld HTTP API (`:8888`): export JSON, import with dry run and concurrency guard, roll back to a revision, encrypted full backup `.hpb` and restore; on-panel approval is waited for. Menu 10 «Dashboards» (`tools/ha_dash.py`, WebSocket API, stdlib only): list, download to YAML, upload into an existing dashboard with a backup, install a new dashboard from a file, set the Panel Assistant home dashboard. ha-config.sh: redaction keeps file modes (+x).
- RU: Меню 9 «Конфигурация HAOS и Panel Assistant»: скачивание/загрузка/отмена конфигурации Home Assistant OS по SSH через `tools/ha-config.sh` (пароли вырезаются на сервере, при загрузке — копия, `ha core check` и откат), раскладка по git-репозиторию конфигурации (с учётом `.gitignore`, файлы с заглушками REDACTED остаются в версии репозитория, commit по желанию) и загрузка из него; настройки Panel Assistant через HTTP-API ha-paneld (`:8888`): экспорт JSON, импорт с пробным прогоном и защитой от одновременных правок, откат к ревизии, зашифрованный полный бэкап `.hpb` и восстановление; подтверждение на панели скрипт дожидается. Меню 10 «Дашборды» (`tools/ha_dash.py`, WebSocket API, только стандартный Python): список, скачивание в YAML, загрузка в существующий дашборд с резервной копией, установка нового дашборда из файла, домашний дашборд Panel Assistant. ha-config.sh: при вырезании паролей сохраняются права файлов (+x).

## 3.7 — 2026-12-12
- EN: RGB light control removed from panel_bridge (3.6) and the script: Panel Assistant already drives /dev/ledjni with colour and brightness (its SMT156 profile, «LED» light entity), so two apps would fight over the light. Bridge 3.6 deletes the old «Podsvetka» entity and never opens /dev/ledjni; ENABLE_LED in old configs is ignored.
- RU: Управление RGB-подсветкой убрано из panel_bridge (3.6) и скрипта: Panel Assistant уже управляет /dev/ledjni с цветом и яркостью (профиль SMT156, сущность-светильник «LED»), и два приложения спорили бы за подсветку. Мост 3.6 удаляет старую сущность «Podsvetka» и не открывает /dev/ledjni; ENABLE_LED в старых настройках игнорируется.

## 3.6 — 2026-12-08
- EN: panel_bridge 3.5: IO-1/IO-2 were «Unknown» after a start (states published before the MQTT connection were lost) — IO states are republished on every (re)connect. Script: warns when bridge/panel_bridge.py next to it is older than the script expects (the usual reason why device linking and the RGB light did not appear); 7 → 2 shows the extra settings.
- RU: panel_bridge 3.5: IO-1/IO-2 были «Unknown» после запуска (состояния, отправленные до подключения к MQTT, терялись) — теперь они отправляются при каждом (пере)подключении. Скрипт предупреждает, если bridge/panel_bridge.py рядом с ним старее, чем нужно (обычная причина, почему не появились объединение с устройством и RGB-подсветка); 7 → 2 показывает доп. настройки.

## 3.5 — 2026-12-08
- EN: panel_bridge 3.4: ENABLE_LED — RGB light entity with colour and brightness via /dev/ledjni (vendor ioctls 0xA1/0xA2/0xA3 with 0..15 per channel, 0x99 off), state saved and restored. Menu 7 → 1 / 7 → 5 asks. README: RGB light, BLE proxy options for controlling BLE lights.
- RU: panel_bridge 3.4: ENABLE_LED — сущность RGB-подсветки с цветом и яркостью через /dev/ledjni (ioctl производителя 0xA1/0xA2/0xA3, 0..15 на канал, 0x99 — выкл.), состояние сохраняется и восстанавливается. Меню 7 → 1 / 7 → 5 спрашивает. README: RGB-подсветка, варианты BLE-прокси для управления BLE-светом.

## 3.4 — 2026-12-08
- EN: panel_bridge 3.3: LINK_TO_PANEL / MACS — MQTT discovery uses the panel's MAC addresses as device `connections` (no name/model, new identifier `<node>_panel`), so Home Assistant shows relays, IO and IR inside the Panel Assistant device, which registers the same MACs. Optional `panel_bridge.link.json` overlay; menu 7 → 1 and 7 → 5 ask and push it.
- RU: panel_bridge 3.3: LINK_TO_PANEL / MACS — в MQTT discovery мост передаёт MAC-адреса панели как `connections` устройства (без имени и модели, новый идентификатор `<node>_panel`), и Home Assistant показывает реле, IO и ИК внутри устройства Panel Assistant, которое регистрирует те же MAC. Дополнительный файл `panel_bridge.link.json`; меню 7 → 1 и 7 → 5 спрашивают и копируют его.

## 3.3 — 2026-12-08
- EN: Zigbee network backup now uses zigpy-cli (`zigpy radio --baudrate 115200 ezsp socket://… backup`): newer bellows removed its backup command and the old code saved that message as the "backup". The result is validated as JSON with a network key and set to 0600. The stock-firmware search on the panel also checks GBL/EBL signatures at the start of files and the vendor app APKs. `pyloop_cli` wraps any pipx tool for Python 3.14.
- RU: Бэкап сети Zigbee теперь делает zigpy-cli (`zigpy radio --baudrate 115200 ezsp socket://… backup`): в новых bellows команду backup убрали, а старый код сохранял это сообщение вместо бэкапа. Результат проверяется (JSON с ключом сети) и получает права 0600. Поиск заводской прошивки на панели проверяет и сигнатуры GBL/EBL в начале файлов, и APK приложений производителя. `pyloop_cli` запускает любую программу из pipx с обходом Python 3.14.

## 3.2 — 2026-12-06
- EN: WebView (menu 8 → 7): where and what to download (APKMirror page opened in the browser, variant rules), the newest downloaded WebView file in Downloads is offered automatically; checks the architecture in the file name, the size (rejects ~5 MB Trichrome stubs) and that the version is newer.
- RU: WebView (меню 8 → 7): где и что скачать (страница APKMirror открывается в браузере, правила выбора варианта); самый свежий скачанный файл WebView из «Загрузок» подставляется сам; проверка архитектуры по имени файла, размера (заготовки Trichrome ~5 МБ отклоняются) и что версия новее.

## 3.1 — 2026-12-06
- EN: Menu 8 → 7 — WebView: current provider and allowed packages (dumpsys webviewupdate), install a newer Google WebView from a .apk/.apkm, set-webview-implementation, restart Panel Assistant.
- RU: Меню 8 → 7 — WebView: текущая реализация и допустимые пакеты (dumpsys webviewupdate), установка новой версии Google WebView из .apk/.apkm, set-webview-implementation, перезапуск Panel Assistant.

## 3.0 — 2026-12-06
- EN: panel_bridge 3.2 prints its version at start; the autostart writes a «===== date start» marker and runs Python unbuffered; menu 7 → 2 shows the bridge version on the panel and only the log since the last start (old errors no longer look current).
- RU: panel_bridge 3.2 пишет версию при запуске; автозапуск ставит в лог отметку «===== дата start» и запускает Python без буферизации; меню 7 → 2 показывает версию моста на панели и только лог после последнего запуска (старые ошибки больше не выглядят текущими).

## 2.9 — 2026-12-06
- EN: panel_bridge 3.1: fix UnicodeDecodeError on non-UTF-8 input device names in /proc/bus/input/devices (seen on SMT156); the IR/climate thread restarts after errors instead of dying. Menu 7 → 5 and `install-termux.sh --update`: update only the bridge program, keeping settings.
- RU: panel_bridge 3.1: исправлена ошибка UnicodeDecodeError из-за имён устройств ввода не в UTF-8 в /proc/bus/input/devices (встречается на SMT156); поток ИК/климата перезапускается после ошибок, а не останавливается. Меню 7 → 5 и `install-termux.sh --update`: обновить только программу моста с сохранением настроек.

## 2.8 — 2026-12-06
- EN: APK install: on INSTALL_FAILED_VERIFICATION_FAILURE/TIMEOUT the script lists the package verifiers, offers to turn off ADB install verification (verifier_verify_adb_installs=0, package_verifier_enable=0) and retries (also for F-Droid downloads); menu 8 → 6 turns it back on; a hint if the firmware still refuses.
- RU: Установка APK: при INSTALL_FAILED_VERIFICATION_FAILURE/TIMEOUT скрипт показывает верификаторы пакетов, предлагает отключить проверку установок через ADB (verifier_verify_adb_installs=0, package_verifier_enable=0) и повторяет установку (в том числе из F-Droid); меню 8 → 6 включает проверку обратно; подсказка, если прошивка всё равно запрещает.

## 2.7 — 2026-12-06
- EN: Menu 8 — APK installation: files from the PC (.apk, split .apks/.xapk/.apkm via install-multiple, folders), optional -g, explained install errors and an offered downgrade; F-Droid downloads (Termux + Termux:Boot preset or any package; suggested version with fallbacks to other published builds); app removal and list. CLI: `smt156.sh apk <files…>`. Menu 7 offers to install missing Termux apps from F-Droid. README 5.4.
- RU: Меню 8 — установка APK: файлы с ПК (.apk, разделённые .apks/.xapk/.apkm через install-multiple, папки), по желанию -g, понятные ошибки установки и предложение понизить версию; загрузка из F-Droid (готовый набор Termux + Termux:Boot или любой пакет; рекомендуемая версия с запасными вариантами); удаление и список приложений. Командная строка: `smt156.sh apk <файлы…>`. Меню 7 предлагает поставить недостающие приложения Termux из F-Droid. README 5.4.

## 2.6 — 2026-12-06
- EN: Menu 7 — panel_bridge installer: checks Termux/Termux:Boot, asks the MQTT settings, writes panel_bridge.json, pushes the files, types the install command into Termux, waits for the start, checks MQTT status; status/log, IR/climate access (root, until reboot), removal. New bridge/install-termux.sh (Python + paho-mqtt, autostart via Termux:Boot with restart loop). panel_bridge.py v3: JSON config file, connect_async with reconnects. README 4.4.
- RU: Меню 7 — установщик panel_bridge: проверка Termux/Termux:Boot, вопросы о настройках MQTT, запись panel_bridge.json, копирование файлов, набор команды установки в Termux, ожидание запуска, проверка статуса MQTT; состояние и лог, доступ к ИК/климату (root, до перезагрузки), удаление. Новый bridge/install-termux.sh (Python + paho-mqtt, автозапуск через Termux:Boot с перезапуском). panel_bridge.py v3: файл настроек JSON, connect_async с переподключением. README 4.4.

## 2.5 — 2026-12-06
- EN: README 3.1 — a separate non-admin Home Assistant user for the panel (fields, dashboard, limits, revoking access); the Panel Assistant install steps in the script remind to sign in as that user.
- RU: README 3.1 — отдельный пользователь Home Assistant без прав администратора для панели (поля, дашборд, ограничения, отзыв доступа); в шагах установки Panel Assistant скрипт напоминает входить под этим пользователем.

## 2.4 — 2026-12-06
- EN: Menu 3 → 6 (also offered from 3 → 4): installing the Panel Assistant integration into Home Assistant when it is missing from «Add integration». Optional API check (version ≥ 2026.8.3, HACS present, integration set up) with a long-lived token kept in memory only; Marketplace (HA 2026.11+) or HACS custom repository with my.home-assistant.io links; install of the latest release over SSH into /config/custom_components/panel_assistant; HACS install over SSH (get.hacs.xyz); optional `ha core restart`.
- RU: Меню 3 → 6 (предлагается и из 3 → 4): установка интеграции Panel Assistant в Home Assistant, если её нет в «Добавить интеграцию». Проверка по API (версия ≥ 2026.8.3, есть ли HACS, настроена ли интеграция) с долгосрочным токеном, который хранится только в памяти; Marketplace (HA 2026.11+) или пользовательский репозиторий HACS со ссылками my.home-assistant.io; установка последнего релиза по SSH в /config/custom_components/panel_assistant; установка HACS по SSH (get.hacs.xyz); по желанию `ha core restart`.

## 2.3 — 2026-12-06
- EN: Fix: the panel running Android (USB ID 2207:0017, "rk3566_t") was taken for Loader mode, so flashing did not switch it to Loader. Only rockusb IDs (2207:3xxa…f, e.g. 350a) now count as Loader/MaskROM. Menu 3 → 3 can download upgrade_tool from the third-party GitHub mirror vicharak-in/Linux_Upgrade_Tool (with a warning, ELF check, SHA-256 and missing-library check).
- RU: Исправлено: панель в Android (USB ID 2207:0017, «rk3566_t») принималась за режим Loader, и перед прошивкой скрипт не переводил её в Loader. Теперь Loader/MaskROM — только ID rockusb (2207:3xxa…f, например 350a). Меню 3 → 3 может скачать upgrade_tool из стороннего зеркала GitHub vicharak-in/Linux_Upgrade_Tool (с предупреждением, проверкой ELF, SHA-256 и недостающих библиотек).

## 2.2 — 2026-12-06
- EN: Menu 3 → 3 (full flash) works without upgrade_tool: the same steps through rkdeveloptool — `ul` MiniLoaderAll.bin, `gpt` parameter.txt, `wlx` every partition image (names from parameter.txt, files from package-file); stops before writing images if the loader or GPT fails, does not reboot if an image fails. upgrade_tool path may be a folder; a lost exec bit is fixed.
- RU: Меню 3 → 3 (полная прошивка) работает без upgrade_tool: те же шаги через rkdeveloptool — `ul` MiniLoaderAll.bin, `gpt` parameter.txt, `wlx` всех образов разделов (имена из parameter.txt, файлы из package-file); при ошибке загрузчика или GPT образы не пишутся, при ошибке образа панель не перезагружается. Путь к upgrade_tool можно указать папкой; потерянный бит запуска восстанавливается.

## 2.1 — 2026-12-06
- EN: Menu 3: the SMT156 model check (searching all images incl. super.img for the model string) can be skipped with a question, if you are sure about the file; the default is to check. The partition table comparison still runs.
- RU: Меню 3: проверку модели SMT156 (поиск строки модели во всех образах, включая super.img) можно пропустить по вопросу, если вы уверены в файле; по умолчанию проверка выполняется. Сравнение таблицы разделов остаётся.

## 2.0 — 2026-12-06
- EN: Firmware unpacking no longer depends on rk2918_tools (the TeeFirefly/rk2918_tools GitHub repository is gone, git asked for a login). The script now carries its own Python unpacker `rkunpack.py` (RKFW → loader + embedded RKAF → partition files, PARM header stripped from parameter.txt, optional MD5 check of firmware.img); it is written to `~/smt156/tools/rkunpack.py` on first use.
- RU: Распаковка прошивки больше не зависит от rk2918_tools (репозитория TeeFirefly/rk2918_tools на GitHub нет, git просил логин). В скрипт встроен свой распаковщик на Python `rkunpack.py` (RKFW → загрузчик и вложенный RKAF → файлы разделов, заголовок PARM снимается с parameter.txt, по желанию проверка MD5 firmware.img); при первом запуске он записывается в `~/smt156/tools/rkunpack.py`.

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
