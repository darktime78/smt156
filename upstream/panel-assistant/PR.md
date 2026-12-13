ZX-SMT156: drive the two relays through /dev/gpio_control

Closes #<issue number>.

**Problem.** The ZX-SMT156 profile has no relay path, so its two mains relays are not offered. The board uses the
same vendor `/dev/gpio_control` ioctl as the Electron SMT97T (already supported), on GPIO 3 (relay 1, IN1) and
GPIO 2 (relay 2, IN2).

**Change.**

- `GpioControlRelays`: a list of reviewed boards instead of the single SMT97T constant. Each mapping is honoured only
  on its own board (Build.DEVICE `rk3566_t` plus the build-string prefix `zx-smt97-` / `zx-smt156-`), so neither
  board can drive the other's pins. `REVIEWED_GPIOS` lists the mappings a shipped profile may declare.
- `ProfileValidator`: accepts the two reviewed mappings (still shipped profiles only); messages updated.
- `zx-smt156.yaml` 3.2.0: `relay_count: 2`, `relay_gpio_control: [3, 2]`, driver `relay.gpio-control`,
  `min_core_version: 1.0.0` as in the SMT97T profile; the limitation now notes that IO-1/IO-2 are not exposed.
- Comments in `RelayController` and `gpio_control_jni.c` name both boards; the JNI code itself is unchanged.
- Tests: `ZxSmt156RelayTest` (two relays on GPIO 3/2 on the SMT156 build string, none on other rk3566_t builds,
  mappings bound to their board, altered and imported mappings rejected); `ElectronSmt97RelayTest` keeps its checks
  (one test renamed, since the SMT156 profile now has relays of its own); the bundled profile hash is updated.

**Testing.**

- `./gradlew :app:testDebugUnitTest --tests '*ZxSmt156RelayTest' --tests '*ElectronSmt97RelayTest' --tests '*BundledProfileParityTest'`: <result>
- On the panel (ZX-SMT156, build `<ro.build.display.id>`, Android 13): <what you checked — both relays switch from
  Home Assistant and report their state; or "not yet tested on the device with this build">
- Pin mapping: from the vendor document for this board, confirmed on my panel by switching both relays from a
  separate tool (`ioctl` on `/dev/gpio_control`).
