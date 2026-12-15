ZX-SMT156: IR remote keys as named Android inputs

Follows #236 and the dry-contact pull request (FILL: #number). As agreed in #236, the IR receiver comes as its own pull request.

**Problem.** The ZX-SMT156 has an IR receiver (`fdd70030.pwm`, the Rockchip PWM remote driver). Its keys reach Android as key events, but the profile declares no keys (`evdev_buttons: []`), so the panel has no button event entity and the remote is invisible to Home Assistant.

**Change.** Profile only, no code:

- `zx-smt156.yaml` FILL (version): the receiver's keys as named Android inputs (`device_name: fdd70030.pwm`, Linux code, `KEYCODE_` name from the key layout Android uses for this device: `FILL: KeyLayoutFile from dumpsys input`), `grab: false`; driver `input.android-keys`. No helper and no root: the keys arrive through the accessibility key capture, as on the Shelly Wall Display XL.
- Limitation text: the keys reach Home Assistant only while the accessibility service is enabled.
- `ZxSmt156IrTest`: every key is a named input of `fdd70030.pwm` (no node, no grab, unique codes, at most 32), the profile validates, keys from the receiver reach the button bus once per press, and the same codes from another device do not. Profile hash pin updated.

**Keys.** FILL: every key the receiver declares (`getevent -p`: ENTER, HOME, UP, LEFT, RIGHT, DOWN, VOLUMEDOWN, VOLUMEUP, POWER, MENU, WAKEUP, BACK, PLAYPAUSE, TEXT) that the key layout names — N keys. POWER and WAKEUP are left out on purpose: the window policy consumes them before the accessibility service, so a mapping would never fire; Android keeps handling them as before. Keys the layout does not name (FILL, e.g. KEY_TEXT) are dropped by Android and cannot be mapped.

**Testing.**

- `./gradlew :app:testDebugUnitTest`: FILL
- On the panel — ZX-SMT156, build `FILL`, Android 13, debug build of this branch, accessibility service on: FILL (e.g. "each remote key fires the button event in Home Assistant with its keycode; keys of a USB keyboard are not reported as IR keys")

**Not verified.** FILL — or delete this line.
