# SMT156 in Panel Assistant itself

[Русский](README.ru.md)

Changes for Panel Assistant ([panel-assistant/android](https://github.com/panel-assistant/android), [panel-assistant/ha-integration](https://github.com/panel-assistant/ha-integration)) that bring the SMT156 interfaces into the Panel Assistant device in Home Assistant with no Termux bridge, split into one pull request per interface, plus the texts to send under your own name.

| Step | Folder | What it does | Where | Status |
| --- | --- | --- | --- | --- |
| 1 `relays` | `01-relays/` | Relays IN1/IN2 as switches | android | agreed in [#236](https://github.com/panel-assistant/android/issues/236), ready |
| 2 `inputs` | `02-inputs/` | IO-1/IO-2 dry contacts as binary sensors | android | welcomed in #236 as a separate PR; ready, after step 1 |
| 2b `ha-inputs` | `02-inputs/` | the `input` family in the HA catalogue, so step 2 becomes entities | ha-integration | after step 2 is merged |
| 3 `ir` | `03-ir/` | IR remote keys as the panel's button event | android | welcomed in #236; the keys are read from your panel |
| 4 RS485 | `04-rs485/` | RS-1/RS-2 to HA over the network | android | **proposal only** — needs the maintainer's agreement first |

## What Panel Assistant does, and what each step adds

| SMT156 feature | Panel Assistant 1.0.9 | After | How | Bridge from this repository |
| --- | --- | --- | --- | --- |
| RGB light (`/dev/ledjni`) | yes | — | app's JNI library, no root | leaves it alone |
| Relays IN1/IN2 (GPIO 3/2) | no (allowed only for the SMT97T, GPIO 4/5) | step 1 | `/dev/gpio_control` through the app's JNI, no root | yes |
| IO-1/IO-2 (GPIO 0/1) | no | steps 2 + 2b | same ioctl, read every 200 ms, no root | yes |
| IR receiver (`fdd70030.pwm`) | no (the profile declares no keys) | step 3 | Android key events through the accessibility service, no root | yes |
| RS485 RS-1/RS-2 (`ttyS5`/`ttyS9`) | no | step 4, if agreed | root helper (nodes belong to `system`) | no |
| Temperature, humidity | yes | — | helper or Shizuku | optional |
| Illuminance | yes | — | Android sensor | optional |

**hapaneld-helper** is the app's separate root service for what the app may not do. Steps 1–3 do not need it: `/dev/gpio_control` is world read-write on this firmware and the app already opens it through JNI, and the IR keys reach the app as ordinary Android key events. Only RS485 would need it.

## What each change does

**1 — relays** (`01-relays/zx-smt156-gpio-control-relays.diff`, 8 files). `GpioControlRelays` holds a list of reviewed boards: SMT97T `[4, 5]`, ZX-SMT156 `[3, 2]`. Each mapping works only on its own board (`Build.DEVICE` `rk3566_t` and a build string starting `zx-smt156-` / `zx-smt97-`; both boards report `rk3566_t`). The validator accepts both mappings in shipped profiles only. `zx-smt156.yaml` 3.2.0 declares two relays. Tests: `ZxSmt156RelayTest`, adjusted `ElectronSmt97RelayTest`.

**2 — inputs** (`02-inputs/zx-smt156-io-inputs.diff`, 19 files). New profile field `hardware.input_gpio_control` (ZX-SMT156 `[0, 1]`), with the same rules as the relays: reviewed mapping, shipped profiles, own board only, no GPIO both relay and input. `RelayController` reads the lines (never writes them). The state core registers `input1`/`input2` and samples them every 200 ms, reporting a change at once; the catalogue describes the family `input` as `binary_sensor`. Profile 3.3.0. Tests: `ZxSmt156InputTest` plus the catalogue and producer-fixture tests. The channel reports the line level as read (on = high) — check on your panel which level means "contact closed".

**2b — ha-integration** (`02-inputs/ha-integration-input-family.diff`, 13 files). Home Assistant creates entities only for channels in its catalogue, and ignores unknown ones without error. This adds the family `input` (binary sensor "Input {index}", in all 11 languages). Its tests use a copy of the Android producer fixture, which describes `input1` only after step 2 is merged; `apply.sh --step ha-inputs` copies it from Panel Assistant main and updates the two pins.

**3 — IR** (`03-ir/`). Profile only: the receiver's keys as named Android inputs (`device_name: fdd70030.pwm`, Linux code, Android `KEYCODE_` name), driver `input.android-keys`, as on the Shelly Wall Display XL. `ir-profile.sh` reads over adb which keys the receiver declares and the key layout Android uses for it, writes them into the profile (at most 32; with `--pressed 30` only the keys you press on your remote) and adds `ZxSmt156IrTest`. The keys appear as the panel's button event in Home Assistant while the accessibility service is enabled.

**4 — RS485** (`04-rs485/ISSUE.md`). A proposal to post as a new issue: a raw TCP bridge per port in the root helper, off by default, reviewed nodes only, allowed address = the paired HA. No code until the maintainer agrees; until then RS485 stays outside Panel Assistant.

The patches are made on Panel Assistant main `3cc43b5` and ha-integration main `46a2e2b` of 2026-12-14. The Kotlin and Python tests were not run where they were prepared (no Android SDK, no Home Assistant there); `apply.sh` runs them on your machine.

## Files

| File | What it is |
| --- | --- |
| `apply.sh` | Per step: clone → branch → apply → tests → APK → commit → fork, push, pull request |
| `setup-sdk.sh` | JDK 17 and the Android SDK on Arch, only for building without Docker |
| `01-relays/` | patch, `PR.md`, `ISSUE.md` (sent: #236) |
| `02-inputs/` | Android patch and `PR.md`; ha-integration patch and `PR-ha-integration.md` |
| `03-ir/` | `ir-profile.sh`, `ZxSmt156IrTest.kt`, `PR.md` |
| `04-rs485/` | `ISSUE.md` |

The `FILL` places in the texts are yours to fill in; `apply.sh --pr` refuses while one is left.

## Order

The maintainer wants one pull request at a time ("IO and IR as separate PRs after this one"). Each step is a branch on top of the previous step's branch, so you can build and test all of them now; you open a pull request only when the previous one is merged — `apply.sh --pr` checks that, and on the next run moves the branch onto main by itself.

1. `relays`: test, panel test, PR → wait for the merge.
2. `inputs`: PR → merge. Then `ha-inputs`: PR in ha-integration (it vendors the merged Android fixture).
3. `ir`: PR → merge.
4. RS485: post `04-rs485/ISSUE.md`, wait for the answer.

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

**ha-integration** needs Python 3.14.2 or later (`python -V`); `apply.sh` makes a `.venv` in that checkout.

### 2. Apply and test

```bash
cd smt156/upstream/panel-assistant
./apply.sh --step relays --commit           # ~/src/panel-assistant-android, branch zx-smt156-gpio-relays
./apply.sh --step inputs --commit           # branch zx-smt156-io-inputs, on top of the relays
adb connect <panel-ip>:5555
./apply.sh --step ir --commit               # reads the IR keys from the panel; or --pressed 30
./apply.sh --step relays --full             # any step: all unit tests and lint, as CI (several minutes)
```

`--commit` commits under your git identity (set it first, see step 4) — the next step needs the previous one committed. Without `--commit` the change stays staged for you to read (`git diff --cached`). Every step can be run again: what is applied is not applied twice. If main has moved on and a patch no longer applies, the script stops — `git status` shows the conflicts; send me the output. `BundledProfileParityTest` pins the hash of every profile; `apply.sh` recomputes the SMT156 one.

### 3. Debug APK and a test on the panel

```bash
./apply.sh --step ir --apk      # the APK of the newest branch holds all steps; or --step relays --apk for the first PR alone
```

The debug build has the same package name (`io.panelassistant.android`) as the released app but a different signature, so Android will not install it over the release: the release must be uninstalled, and uninstalling erases its settings. The order:

1. **Backups** with `smt156.sh`: menu 9 → 8 (full `.hpb`, remember its password) and menu 9 → 5 (settings JSON). The `.hpb` holds secrets — keep it on the PC, do not post it.
2. Note the current version and build: `adb shell dumpsys package io.panelassistant.android | grep versionName`, `adb shell getprop ro.build.display.id` (the build string goes into each `PR.md`).
3. Uninstall Panel Assistant: menu 8 → 4 (or `adb uninstall io.panelassistant.android`).
4. Install the debug APK: menu 8 → 1, path to the APK (or `./smt156.sh apk <file.apk>`).
5. Open the app, grant what it asks for, restore: menu 9 → 9 with the `.hpb`. If restore is refused (the debug build reports core version 1.0.0), set up the connection to Home Assistant by hand and load the JSON from menu 9 → 6.
6. In Home Assistant a new device may appear: Android gives a different `ANDROID_ID` to an app with a different signature. That is expected for the test.
7. Take the relays and IO lines away from the bridge so two programs do not use the same pins — in Termux on the panel:
   ```bash
   sed -i 's/"RELAYS": {[^}]*}/"RELAYS": {}/; s/"IO_LINES": {[^}]*}/"IO_LINES": {}/' ~/panel_bridge/panel_bridge.json && bash ~/.termux/boot/panel_bridge.sh
   ```
   (to give them back: `"RELAYS": {"1": 3, "2": 2}`, `"IO_LINES": {"1": 0, "2": 1}` and the same restart command).
8. Check:
   - **relays**: the profile is `zx-smt156` (app device page / `http://<panel>:8888/`); two relays on the Panel Assistant device in HA; relay 1 switches IN1, relay 2 IN2 (click, load); state follows; after an app restart.
   - **inputs**: HA shows them only with the step 2b integration (below). On the panel itself: `adb logcat -s ha-paneld/state | grep input` prints `input1 level=true/false` on every change — close and open each contact, note which level means "closed" (into `PR.md`).
   - **IR**: the accessibility service of Panel Assistant must be on (Android settings → Accessibility). In HA, the panel's button event entity changes on each remote key, with the key's code as its event type (see its history). `adb logcat -s ha-paneld/buttons` shows each key with `device=fdd70030.pwm`.
9. **Inputs in HA (optional, step 2b):** copy the patched integration over the installed one and restart HA:
   ```bash
   ./apply.sh --step ha-inputs                 # makes ~/src/panel-assistant-ha-integration (tests need Python 3.14)
   scp -r ~/src/panel-assistant-ha-integration/custom_components/panel_assistant root@<ha>:/config/custom_components/
   ```
   Then two binary sensors "Input 1/2" appear on the panel's device. Undo: reinstall Panel Assistant from HACS (Redownload).

**Back to the release** — after the test, or once the merged changes are released: back up the settings (9 → 5), uninstall the debug build, install the release from the usual place, restore 9 → 9 from the backup made in step 1. Remove the extra device from HA if one appeared. Until a release includes a change, keep that function in the bridge (give `RELAYS`/`IO_LINES` back, step 7).

No Linux build possible? Push the branch to your fork (`git push -u fork <branch>` after `gh repo fork panel-assistant/android --clone=false`), open **Actions → CI → Run workflow** on your fork with runner `hosted`, then download the artifact `ha-paneld-debug`. Actions must be enabled on the fork.

### 4. Commit, push, pull request

1. Your git identity and GitHub login:
   ```bash
   git config --global user.name  "Your Name"
   git config --global user.email "you@example.com"    # or your GitHub noreply address
   gh auth login
   ```
2. Fill in every `FILL` in the step's PR text: test results, build string, what you checked on the panel, links to the previous pull requests, what you could not check.
3. Read the change once more: `git -C ~/src/panel-assistant-android show`.
4. `./apply.sh --step <step> --pr` — forks the repository to your account, pushes the step's branch and opens the pull request against `main` with the step's text. It refuses while the previous step is not merged or a `FILL` is left.

Manually, the same (relays):
```bash
cd ~/src/panel-assistant-android
gh repo fork panel-assistant/android --clone=false
git remote add fork https://github.com/<you>/android.git
git push -u fork zx-smt156-gpio-relays
gh pr create --repo panel-assistant/android --base main --head <you>:zx-smt156-gpio-relays \
  --title "ZX-SMT156: drive the two relays through /dev/gpio_control" --body-file /path/to/01-relays/PR.md
```

The project's rules (CONTRIBUTING): one focused change per pull request; describe the problem, the behaviour and how it was tested, with device, firmware and Android version and anything not verified; follow the existing style; open an issue before a substantial change (hence RS485 as an issue); **no AI tools as authors or co-authors and no AI attribution in commits, pull-request text, code or documentation**. The commits and texts here contain none — keep it that way when editing.

### 5. After a pull request

- CI runs on it; if a check fails, fix it in the same branch (`git commit`, `git push`) — the pull request updates itself.
- Answer review comments the same way. If the maintainer asks to rebase: `git fetch origin && git rebase origin/main` (`origin` is panel-assistant/android in the checkout `apply.sh` made), `./apply.sh --step <step> --full`, `git push --force-with-lease`.
- After the merge, run the next step again: its branch moves onto main by itself.
- After the merge and a release: uninstall the debug build before installing the release (step 3, "Back to the release"), and take that function out of the bridge for good (step 7).
