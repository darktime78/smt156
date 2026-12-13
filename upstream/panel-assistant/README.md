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

The patch is made on 1.0.8 (main of 2026-12-12). The Kotlin tests were not run here (no Android SDK); `apply.sh` runs them on your machine.

## How to send it

1. **Issue.** Open `ISSUE.md`, run the commands at its top on the PC with the panel connected and put the results in place of `<…>`. Create the issue at https://github.com/panel-assistant/android/issues → Feature request and paste the text. The project asks for no AI attribution in issues and pull requests — send the text as your own after reading and adjusting it.
2. **Check the patch.** JDK 17+ and the Android SDK (`ANDROID_HOME`) are needed:
   ```bash
   ./upstream/panel-assistant/apply.sh            # clones, applies, runs the tests
   ```
3. **Pull request** — once the maintainers agree with the approach: `apply.sh` prints the commands at the end (`gh repo fork`, `git push`, `gh pr create --body-file PR.md`). Fill the `<…>` in `PR.md`.

A debug build (`apply.sh --apk`) cannot be installed over the installed Panel Assistant: the signature differs, and uninstalling the app erases its settings. Make a full panel backup before any experiment (smt156.sh, menu 9 → 8).

Once the relays are in Panel Assistant, turn them off in the bridge (`RELAYS` = `{}` in its settings) and keep IO, IR and illuminance there.
