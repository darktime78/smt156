# Реле SMT156 в самом Panel Assistant

[English](README.md)

Здесь — патч для Panel Assistant ([panel-assistant/android](https://github.com/panel-assistant/android)), с которым два реле панели появляются прямо в устройстве Panel Assistant в Home Assistant, без моста в Termux, а также текст issue и описание pull request, чтобы вы могли отправить их от своего имени.

## Что уже умеет Panel Assistant и чего не хватает

| Возможность SMT156 | Panel Assistant 1.0.8 | Где делается | Мост из этого репозитория |
| --- | --- | --- | --- |
| RGB-подсветка (`/dev/ledjni`) | есть, цвет и яркость | нативная библиотека приложения (`libhapaneld_led`, JNI), без root | не трогает |
| Реле IN1/IN2 (`/dev/gpio_control`) | **нет** — код есть, но разрешён только для Electron SMT97T (GPIO 4/5) | та же библиотека (`gpio_control_jni.c`), без root | есть |
| Линии IO-1/IO-2 (GPIO 0/1) | нет | — | есть |
| ИК-приёмник (`fdd70030.pwm`) | нет | — | есть |
| Температура и влажность (`sun-ths`, `sun-hum`) | есть | помощник `hapaneld-helper` (root) или Shizuku | по желанию |
| Освещённость | есть, но после перезапуска пусто до смены света | датчик Android | по желанию, сразу после запуска |

**hapaneld-helper** — отдельная служба на C, которая работает с правами root и делает то, что приложению не разрешено: читает закрытые узлы sysfs (реле некоторых панелей в `/sys/class/relay…`), датчик климата, управляет экраном, вводом, ADB. Для реле SMT156 он **не нужен**: узел `/dev/gpio_control` на этой прошивке доступен всем на чтение и запись, и приложение уже открывает его само через JNI — так оно работает для SMT97T. Поэтому патч не содержит C/C++: нативный код в Panel Assistant уже есть, нужно лишь разрешить для SMT156 его выводы и описать их в профиле.

## Что меняет патч (`zx-smt156-gpio-control-relays.diff`)

- `GpioControlRelays.kt` — вместо одной константы SMT97T список проверенных плат: SMT97T `[4, 5]` и ZX-SMT156 `[3, 2]` (реле 1 = GPIO 3, реле 2 = GPIO 2). Каждая разводка работает только на своей плате: `Build.DEVICE` = `rk3566_t` и строка сборки начинается с `zx-smt156-` (или `zx-smt97-`). Обе платы сообщают `rk3566_t`, поэтому без этой проверки одна могла бы переключать выводы другой.
- `ProfileValidator.kt` — разрешены обе проверенные разводки (по-прежнему только во встроенных профилях).
- `zx-smt156.yaml` (версия 3.2.0) — `relay_count: 2`, `relay_gpio_control: [3, 2]`, драйвер `relay.gpio-control`.
- Тесты: новый `ZxSmt156RelayTest` и поправленный `ElectronSmt97RelayTest`, обновлён хеш профиля.

Патч сделан на main `3cc43b5` от 14.12.2026 (после 1.0.8). Тесты Kotlin там, где он готовился, не запускались (нет Android SDK); их запускает `apply.sh` у вас.

Автор согласился в [#236](https://github.com/panel-assistant/android/issues/236): разводку привязать к строке сборки `zx-smt156-` и открыть pull request в `main` с изменением профиля и тестами. IO-1/IO-2 и ИК-приёмник — потом, отдельными pull request.

## Файлы

| Файл | Что это |
| --- | --- |
| `zx-smt156-gpio-control-relays.diff` | Само изменение (8 файлов: Kotlin, YAML, тесты) |
| `apply.sh` | Клон → ветка → применение → тесты → APK → коммит → форк, push и pull request |
| `setup-sdk.sh` | JDK 17 и Android SDK на Arch — только для сборки без Docker |
| `PR.md` | Текст pull request (на английском); места `FILL:` заполняете вы |
| `ISSUE.md` | Текст issue (уже отправлен: #236) |

## По шагам

### 1. Инструменты сборки — один из вариантов

**Docker (проще всего).** У проекта есть свой образ с инструментами (`tools/build/Dockerfile`); `apply.sh` использует его и доставляет пакеты SDK, которые нужны текущей сборке. На ПК:

```bash
sudo pacman -S --needed docker git github-cli android-tools
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"     # затем выйти из сеанса и войти снова
```

Первая сборка скачивает несколько ГБ (образ, SDK, Gradle); следующие берут из кэша (том Docker `ha-paneld-gradle`).

**Без Docker.** `./setup-sdk.sh` ставит `jdk17-openjdk`, command-line tools от Google в `~/Android/Sdk` и пакеты, как в CI проекта: `platforms;android-37.0`, `build-tools;36.0.0`, `ndk;27.0.12077973`, `cmake;3.22.1`, `platform-tools` (около 3 ГБ; лицензии SDK принимаете вы). Добавьте выведенные строки в `~/.bashrc` и запускайте `apply.sh` с `--local`.

### 2. Применить и проверить

```bash
cd smt156/upstream/panel-assistant
./apply.sh                 # клонирует panel-assistant/android в ~/src/panel-assistant-android,
                           # ветка zx-smt156-gpio-relays от текущего main, патч, тесты реле и профилей
./apply.sh --full          # все unit-тесты и lint, как в CI (несколько минут)
```

`apply.sh` можно запускать повторно: применённый патч второй раз не накладывается. Если main ушёл вперёд и патч не ложится, скрипт остановится и скажет об этом — конфликты покажет `git status` в клоне. `BundledProfileParityTest` хранит хеш каждого профиля; хеш SMT156 `apply.sh` пересчитывает сам. Любой упавший тест нужно исправить до pull request — пришлите мне вывод, если что.

### 3. Отладочный APK и проверка на панели

```bash
./apply.sh --apk           # → ~/src/panel-assistant-android/app/build/outputs/apk/debug/*.apk
```

У отладочной сборки то же имя пакета (`io.panelassistant.android`), что у выпущенной, но другая подпись, поэтому Android не поставит её поверх: выпущенную придётся удалить, а удаление стирает её настройки. Порядок:

1. **Копии** через `smt156.sh`: меню 9 → 8 (полный `.hpb`, запомните пароль) и 9 → 5 (настройки JSON). В `.hpb` есть секреты — держите на ПК, никуда не выкладывайте.
2. Запишите версию и сборку: `adb shell dumpsys package io.panelassistant.android | grep versionName`, `adb shell getprop ro.build.display.id` (строка сборки пойдёт в `PR.md`).
3. Удалите Panel Assistant: меню 8 → 4 (или `adb uninstall io.panelassistant.android`).
4. Поставьте отладочный APK: меню 8 → путь к APK (или `./smt156.sh apk <файл.apk>`).
5. Откройте приложение, выдайте запрошенные разрешения, восстановите: меню 9 → 9 из `.hpb`. Если восстановление откажет (отладочная сборка сообщает версию ядра 1.0.0) — подключите Home Assistant вручную и загрузите JSON через 9 → 6.
6. В Home Assistant может появиться новое устройство: приложение с другой подписью получает другой `ANDROID_ID`. Для проверки это нормально.
7. Заберите реле у моста, чтобы две программы не управляли одними выводами — в Termux на панели:
   ```bash
   sed -i 's/"RELAYS": {[^}]*}/"RELAYS": {}/' ~/panel_bridge/panel_bridge.json && bash ~/.termux/boot/panel_bridge.sh
   ```
   (вернуть: `"RELAYS": {"1": 3, "2": 2}` и та же команда перезапуска).
8. Проверьте: профиль `zx-smt156` 3.2.0 (страница устройства в приложении / `http://<панель>:8888/`), у устройства Panel Assistant в HA два реле, реле 1 переключает IN1, реле 2 — IN2 (щелчок, нагрузка включается), состояние в HA совпадает, и что происходит после перезапуска приложения.

**Возврат к выпущенной версии** — после проверки или когда изменение выйдет в релизе: копия настроек (9 → 5), удалить отладочную сборку, поставить выпущенную оттуда же, откуда обычно, восстановить 9 → 9 из копии шага 1. Если в HA появилось лишнее устройство — удалить. Пока изменения нет в релизе, реле остаются в мосте (верните `RELAYS`, шаг 7).

Собрать на Linux не получается? Другой путь: отправьте ветку в свой форк (шаг 4 без `gh pr create`), в форке **Actions → CI → Run workflow**, runner `hosted`, затем скачайте артефакт `ha-paneld-debug`. Actions в форке должны быть включены.

### 4. Коммит, push, pull request

1. Заполните все `FILL:` в `PR.md`: результаты тестов, строку сборки, что проверили на панели, что проверить не удалось. Пока остался хоть один `FILL:`, `apply.sh --pr` откажется. Текст — на английском, как принято в проекте.
2. Ваше имя в git и вход в GitHub:
   ```bash
   git config --global user.name  "Ваше Имя"
   git config --global user.email "you@example.com"    # или ваш адрес GitHub noreply
   gh auth login
   ```
3. Ещё раз просмотрите изменение: `git -C ~/src/panel-assistant-android diff --cached`.
4. `./apply.sh --pr` — коммит от вашего имени (`Refs #236`), форк `panel-assistant/android` в ваш аккаунт, push ветки `zx-smt156-gpio-relays` и pull request в `main` с текстом из `PR.md` (`Closes #236`).

Вручную то же самое:
```bash
cd ~/src/panel-assistant-android
git commit                                   # сообщение как в apply.sh, без трейлеров
gh repo fork panel-assistant/android --clone=false
git remote add fork https://github.com/<вы>/android.git
git push -u fork zx-smt156-gpio-relays
gh pr create --repo panel-assistant/android --base main --head <вы>:zx-smt156-gpio-relays \
  --title "ZX-SMT156: drive the two relays through /dev/gpio_control" --body-file PR.md
```

Правила проекта (CONTRIBUTING): одно изменение на pull request; описать проблему, поведение и как проверено — устройство, прошивка, версия Android и что не проверено; держаться существующего стиля; **ИИ-инструменты не указываются авторами или соавторами, и никаких пометок об ИИ в коммитах, тексте pull request, коде и документации**. В коммите и текстах здесь их нет — не добавляйте при правке.

### 5. После pull request

- На pull request запустится CI; если проверка упала — исправьте в той же ветке (`git commit`, `git push`), pull request обновится сам.
- Замечания ревью — так же. Если попросят rebase: `git fetch origin && git rebase origin/main` (`origin` в клоне от `apply.sh` — это panel-assistant/android), снова `./apply.sh --full`, `git push --force-with-lease`.
- После слияния и релиза: поставить релиз, предварительно удалив отладочную сборку (шаг 3, «Возврат»), и окончательно `"RELAYS": {}` в мосте (шаг 7); IO, ИК и освещённость остаются в мосте до своих pull request.
