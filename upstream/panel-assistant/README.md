# SMT156 relays in Panel Assistant itself

[Русский](README.ru.md)

A patch for Panel Assistant ([panel-assistant/android](https://github.com/panel-assistant/android)) that makes the panel's two relays appear right inside the Panel Assistant device in Home Assistant, with no Termux bridge, plus the issue text and pull-request description to send under your own name.

## What Panel Assistant already does and what is missing

| SMT156 feature | Panel Assistant 1.0.8 | Done by | Bridge from this repository |
| --- | --- | --- | --- |
| RGB light (`/dev/ledjni`) | yes, colour and brightness | the app's native library (`libhapaneld_led`, JNI), no root | leaves it alone |
| Relays IN1/IN2 (`/dev/gpio_control`) | **no** — the code exists but is allowed only for the Electron SMT97T (GPIO 4/5) | the same library (`gpio_control_jni.c`), no root | yes |
| IO-1/IO-2 lines (GPIO 0/1) | no | — | yes |
| IR receiver (`fdd70030.pwm`) | no | — | yes |
| Temperature and humidity (`sun-ths`, `sun-hum`) | yes | `hapaneld-helper` (root) or Shizuku | optional |
| Illuminance | yes, but empty after a restart until the light changes | Android sensor | optional, right after a start |

**hapaneld-helper** is a separate C service running as root for what the app may not do: private sysfs nodes (some panels' relays under `/sys/class/relay…`), the climate sensor, screen, input, ADB. The SMT156 relays do **not** need it: `/dev/gpio_control` is world read-write on this firmware and the app already opens it itself through JNI — that is how it works for the SMT97T. So the patch has no C/C++: Panel Assistant's native code is already there; it only has to allow the SMT156's pins and declare them in the profile.

## What the patch changes (`zx-smt156-gpio-control-relays.diff`)

- `GpioControlRelays.kt` — a list of reviewed boards instead of the single SMT97T constant: SMT97T `[4, 5]` and ZX-SMT156 `[3, 2]` (relay 1 = GPIO 3, relay 2 = GPIO 2). Each mapping works only on its own board: `Build.DEVICE` = `rk3566_t` and a build string starting with `zx-smt156-` (or `zx-smt97-`). Both boards report `rk3566_t`, so without that check one could switch the other's pins.
- `ProfileValidator.kt` — both reviewed mappings are accepted (still in shipped profiles only).
- `zx-smt156.yaml` (version 3.2.0) — `relay_count: 2`, `relay_gpio_control: [3, 2]`, driver `relay.gpio-control`.
- Tests: a new `ZxSmt156RelayTest` and an adjusted `ElectronSmt97RelayTest`; the profile hash is updated.

The patch is made on main `3cc43b5` of 2026-12-14 (after 1.0.8). The Kotlin tests were not run where it was prepared (no Android SDK there); `apply.sh` runs them on your machine.

The maintainer agreed in [#236](https://github.com/panel-assistant/android/issues/236): bind the mapping to the `zx-smt156-` build string and open the pull request against `main` with the profile change and the tests. IO-1/IO-2 and the IR receiver go in separate pull requests later.

## Files

| File | What it is |
| --- | --- |
| `zx-smt156-gpio-control-relays.diff` | The change itself (8 files, Kotlin, YAML, tests) |
| `apply.sh` | Clone → branch → apply → tests → APK → commit → fork, push and pull request |
| `setup-sdk.sh` | JDK 17 and the Android SDK on Arch, only for building without Docker |
| `PR.md` | Pull-request text; the `FILL:` places are yours to fill in |
| `ISSUE.md` | The issue text (already sent: #236) |

## Step by step

### 1. Build tools — pick one

**Docker (simplest).** The project has its own toolchain image (`tools/build/Dockerfile`); `apply.sh` uses it and adds the SDK packages the current build needs. On the PC:

```bash
sudo pacman -S --needed docker git github-cli android-tools
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"     # then log out and in again
```

The first build downloads several GB (image, SDK, Gradle); later builds reuse the cache (Docker volume `ha-paneld-gradle`).

**Without Docker.** `./setup-sdk.sh` installs `jdk17-openjdk`, Google's command-line tools in `~/Android/Sdk` and the packages the project's CI uses: `platforms;android-37.0`, `build-tools;36.0.0`, `ndk;27.0.12077973`, `cmake;3.22.1`, `platform-tools` (about 3 GB; you accept the SDK licences). Add the lines it prints to `~/.bashrc`, then run `apply.sh` with `--local`.

### 2. Apply and test

```bash
cd smt156/upstream/panel-assistant
./apply.sh                 # clones panel-assistant/android into ~/src/panel-assistant-android,
                           # branch zx-smt156-gpio-relays from the current main, applies, relay/profile tests
./apply.sh --full          # all unit tests and lint, as CI does (several minutes)
```

`apply.sh` can be run again: an applied patch is not applied twice. If main has moved on and the patch no longer applies, it stops and says so — `git status` in the checkout shows the conflicts. `BundledProfileParityTest` pins the hash of every profile; `apply.sh` recomputes the SMT156 one. Each test failure must be fixed before the pull request — send me the output if needed.

### 3. Debug APK and a test on the panel

```bash
./apply.sh --apk           # → ~/src/panel-assistant-android/app/build/outputs/apk/debug/*.apk
```

The debug build has the same package name (`io.panelassistant.android`) as the released app but a different signature, so Android will not install it over the release: the release must be uninstalled, and uninstalling erases its settings. The order:

1. **Backups** with `smt156.sh`: menu 9 → 8 (full `.hpb`, remember its password) and menu 9 → 5 (settings JSON). The `.hpb` holds secrets — keep it on the PC, do not post it.
2. Note the current version and build: `adb shell dumpsys package io.panelassistant.android | grep versionName`, `adb shell getprop ro.build.display.id` (the build string goes into `PR.md`).
3. Uninstall Panel Assistant: menu 8 → 4 (or `adb uninstall io.panelassistant.android`).
4. Install the debug APK: menu 8 → path to the APK (or `./smt156.sh apk <file.apk>`).
5. Open the app, grant what it asks for, restore: menu 9 → 9 with the `.hpb`. If restore is refused (the debug build reports core version 1.0.0), set up the connection to Home Assistant by hand and load the JSON from menu 9 → 6.
6. In Home Assistant a new device may appear: Android gives a different `ANDROID_ID` to an app with a different signature. That is expected for the test.
7. Take the relays away from the bridge so two programs do not drive the same pins — in Termux on the panel:
   ```bash
   sed -i 's/"RELAYS": {[^}]*}/"RELAYS": {}/' ~/panel_bridge/panel_bridge.json && bash ~/.termux/boot/panel_bridge.sh
   ```
   (to give them back: `"RELAYS": {"1": 3, "2": 2}` and the same restart command).
8. Check: the profile is `zx-smt156` 3.2.0 (the app's device page / `http://<panel>:8888/`), two relays appear on the Panel Assistant device in HA, relay 1 switches IN1 and relay 2 switches IN2 (you hear the click, the load switches), the state in HA follows, and what happens after the app restarts.

**Back to the release** — after the test, or once the merged change is released: back up the settings (9 → 5), uninstall the debug build, install the release from the usual place, restore 9 → 9 from the backup made in step 1. Remove the extra device from HA if one appeared. Until a release includes the change, keep the relays in the bridge (give `RELAYS` back, step 7).

No Linux build possible? Alternative: push the branch to your fork (step 4 without `gh pr create`), open **Actions → CI → Run workflow** on your fork with runner `hosted`, then download the artifact `ha-paneld-debug`. Actions must be enabled on the fork.

### 4. Commit, push, pull request

1. Fill in every `FILL:` in `PR.md`: test results, the build string, what you checked on the panel, what you could not check. `apply.sh --pr` refuses while a `FILL:` is left.
2. Your git identity and GitHub login:
   ```bash
   git config --global user.name  "Your Name"
   git config --global user.email "you@example.com"    # or your GitHub noreply address
   gh auth login
   ```
3. Read the change once more: `git -C ~/src/panel-assistant-android diff --cached`.
4. `./apply.sh --pr` — commits under your name (`Refs #236`), forks `panel-assistant/android` to your account, pushes branch `zx-smt156-gpio-relays` and opens the pull request against `main` with `PR.md` as its text (`Closes #236`).

Manually, the same:
```bash
cd ~/src/panel-assistant-android
git commit                                   # message as in apply.sh, no trailers
gh repo fork panel-assistant/android --clone=false
git remote add fork https://github.com/<you>/android.git
git push -u fork zx-smt156-gpio-relays
gh pr create --repo panel-assistant/android --base main --head <you>:zx-smt156-gpio-relays \
  --title "ZX-SMT156: drive the two relays through /dev/gpio_control" --body-file PR.md
```

The project's rules (CONTRIBUTING): one focused change per pull request; describe the problem, the behaviour and how it was tested, with device, firmware and Android version and anything not verified; follow the existing style; **no AI tools as authors or co-authors and no AI attribution in commits, pull-request text, code or documentation**. The commit and the text here contain none — keep it that way when editing.

### 5. After the pull request

- CI runs on the pull request; if a check fails, fix it in the same branch (`git commit`, `git push`) — the pull request updates itself.
- Answer review comments the same way. If the maintainer asks to rebase: `git fetch origin && git rebase origin/main` (`origin` is panel-assistant/android in the checkout `apply.sh` made), run `./apply.sh --full` again, `git push --force-with-lease`.
- After the merge and a release: install the release over the debug build only after uninstalling it (step 3, "Back to the release"), then `"RELAYS": {}` in the bridge for good (step 7); IO, IR and illuminance stay in the bridge until their own pull requests.
