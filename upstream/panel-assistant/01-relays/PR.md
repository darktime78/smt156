ZX-SMT156: drive the two relays through /dev/gpio_control

Closes #236.

**Problem.** The ZX-SMT156 profile has no relay path, so its two mains relays are not offered. The board uses the
same vendor `/dev/gpio_control` ioctl as the Electron SMT97T (already supported), on GPIO 3 (relay 1, IN1) and
GPIO 2 (relay 2, IN2). As agreed in #236, this PR is only the profile change and its tests; the IO-1/IO-2 dry
contacts and the IR receiver will follow as separate PRs.

**Change.**

- `GpioControlRelays`: a list of reviewed boards instead of the single SMT97T constant. Each mapping is honoured only
  on its own board (Build.DEVICE `rk3566_t` plus the build-string prefix `zx-smt97-` / `zx-smt156-`), so neither
  board can drive the other's pins. `REVIEWED_GPIOS` lists the mappings a shipped profile may declare.
- `ProfileValidator`: accepts the two reviewed mappings (still shipped profiles only); messages updated.
- `zx-smt156.yaml` 3.2.0: `relay_count: 2`, `relay_gpio_control: [3, 2]`, driver `relay.gpio-control`,
  `min_core_version: 1.0.0` as in the SMT97T profile; the limitation text now describes the relay path and
  notes that the IO-1/IO-2 inputs are not exposed yet.
- Comments in `RelayController` and `gpio_control_jni.c` name both boards; the JNI code itself is unchanged.
- Tests: `ZxSmt156RelayTest` (two relays on GPIO 3/2 with the SMT156 build string, none on other rk3566_t builds,
  mappings bound to their board, altered and imported mappings rejected); `ElectronSmt97RelayTest` keeps its checks
  (one test renamed, since the SMT156 profile now has relays of its own); the bundled profile hash is updated.

**Testing.**

- `./gradlew :app:testDebugUnitTest`: FILL: passed / N failures (and which)
- `./gradlew :app:lintDebug`: FILL: no new findings
- On the panel — ZX-SMT156, build `FILL: adb shell getprop ro.build.display.id`, Android 13, debug build of this
  branch: FILL: e.g. "profile zx-smt156 3.2.0 resolved; both relays appear on the Panel Assistant device in Home
  Assistant; relay 1 switches IN1 and relay 2 switches IN2, state follows; after a restart both come back off /
  as left"
- Pin mapping: from the vendor documentation for this board, confirmed on my panel by switching both relays
  directly through `/dev/gpio_control`.

**Not verified.** FILL: anything you could not check, e.g. "only one firmware build tested" — or delete this line.
