# Issue for panel-assistant/android (post it under your own name)

Where: https://github.com/panel-assistant/android/issues/new/choose → **Feature request**.
Fill the `<…>` places from your panel first (commands below). The project asks that issues and pull requests carry
no AI attribution, so post the text as your own after reading it through; change anything you would say differently.

Commands for the placeholders (PC with adb connected to the panel):

```bash
adb shell getprop ro.product.device         # expected: rk3566_t
adb shell getprop ro.product.model
adb shell getprop ro.build.display.id       # the build string, e.g. ZX-SMT156-R128V1.2B…
adb shell ls -l /dev/gpio_control           # expected: crw-rw-rw- … (world read-write)
adb shell dumpsys package io.panelassistant.android | grep -m1 versionName
```

---

**Title:** ZX-SMT156: switch the two relays through /dev/gpio_control (GPIO 3 / 2) — same ioctl as the SMT97T

**What problem would this solve?**

The ZX-SMT156 has two mains relays (terminals IN1/IN2) and two dry-contact lines (IO-1/IO-2), but its profile says
"The relay control path is not established", so Panel Assistant shows no relay entities on this panel. Today I drive
them from a separate MQTT bridge in Termux, which means a second app, a separate Home Assistant device and the
relays living outside the Panel Assistant device.

**Proposed solution**

The panel uses the same vendor `/dev/gpio_control` ioctl that ha-paneld already supports for the Electron SMT97T
(`gpio_control_jni.c`), only with different pins. Adding the reviewed ZX-SMT156 mapping next to the SMT97T one would
be enough:

- relay 1 (IN1) = GPIO 3, relay 2 (IN2) = GPIO 2 → `hardware.relay_count: 2`, `hardware.relay_gpio_control: [3, 2]`
  in `zx-smt156.yaml`;
- bound to the live ZX-SMT156 build string (`zx-smt156-` prefix), like the SMT97T is bound to `zx-smt97-`, since
  both boards report `rk3566_t`.

I have a small patch with tests ready (GpioControlRelays gets a list of reviewed boards; the validator accepts the
two reviewed mappings; the profile declares the relays; a ZxSmt156RelayTest next to ElectronSmt97RelayTest) and can
open a pull request if this approach is fine.

Follow-ups that the same node and the panel's input devices would allow, if you are interested:

- IO-1 / IO-2 (GPIO 0 / 1) read with the same read ioctl, as binary sensors (dry contacts);
- the IR receiver, input device `fdd70030.pwm` (EV_KEY codes), as an event entity.

**Panel hardware:** ZX-SMT156 / RK3566_T (rk3566 / arm64)

**Hardware control path**

```text
Node:    /dev/gpio_control   <paste the ls -l line>  — world read-write, no root or helper needed
Write:   ioctl(fd, 0x40000000 | value, &gpio)        value 0 or 1, gpio as int
Read:    ioctl(fd, 0x80000000, &gpio)                the return value is the state (0/1)
Mapping (vendor "android13 Smart Home Interface Call" document for this board, checked on my panel):
  GPIO 0 = IO-1, GPIO 1 = IO-2, GPIO 2 = relay 2 (IN2), GPIO 3 = relay 1 (IN1)
Tested:  both relays switch (audible click, load on/off) and read back correctly; IO-1/IO-2 read as inputs.
         <how long, e.g. "in daily use for N weeks through a Termux MQTT bridge">

ro.product.device   = <rk3566_t>
ro.product.model    = <…>
ro.build.display.id = <ZX-SMT156-…>
Panel Assistant     = <version>
Android             = 13
```
