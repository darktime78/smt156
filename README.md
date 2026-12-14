# ELC SMT156 — device README

[Русский](README.ru.md) | **English**

A 15.6" wall panel on Rockchip RK3566 running Android 13. This README collects everything needed to use it with Home Assistant OS: specifications, the vendor hardware API, HA integrations and the `smt156.sh` service script.

Sources: vendor documentation (`android13-Smart Home Interface Call.pdf`, the `smt-demo` demo project, `ZigBee_mqtt_broker_English_Version.doc` — not included in the repository, ask your seller), the ELC website, the Panel Assistant project. Items marked "verify" have not been confirmed on hardware.

### Repository contents

| File | Purpose |
| --- | --- |
| `smt156.sh` | Service script, English version — generated from `smt156.ru.sh` |
| `smt156.ru.sh` | The same script in Russian (source of truth) |
| `tools/rkunpack.py` | Rockchip firmware unpacker (the same one embedded in the script) |
| `tools/ha-config.sh` | Download and upload the Home Assistant OS configuration over SSH without passwords — menu 9, section 5.5 |
| `tools/ha_dash.py` | Home Assistant dashboards over the WebSocket API — menu 10, section 5.6 |
| `tools/linphone_cfg.py` | Linphone config for a doorbell SIP account and a one-time hand-over to the panel/phone — menu 11, section 5.7 |
| `bridge/cpp/panel_bridge.cpp` | The same bridge in C++ (native, built on the panel in Termux) — section 4.4 |
| `tools/zigbee-fw.sh` | Which firmware the Zigbee module runs, update to EmberZNet 7.4.x and Zigbee2MQTT settings — section 4.3.1 |
| `upstream/panel-assistant/` | Changes for Panel Assistant, one pull request per interface: relays, IO inputs (+ HA integration), IR keys; RS485 as a proposal; `apply.sh` (build, test, pull request), `setup-sdk.sh` |
| `bridge/panel_bridge.py`, `bridge/install-termux.sh` | MQTT bridge for Termux on the panel (relays, IO, IR, climate) and its installer — section 4.4 |
| `i18n/smt156.en.tsv`, `tools/i18n.py` | Script translation: line catalog and the `smt156.sh` build |
| `README.md`, `README.ru.md` | Documentation in English and Russian |

The script language follows the locale (`LANG=ru_RU…` → Russian, anything else → English) or is set explicitly: `./smt156.sh --lang ru`, `SMT156_LANG=en`. Keep both script files in the same folder.

---

## 1. Specifications

| Parameter | Value |
| --- | --- |
| SoC | Rockchip RK3566, 4× Cortex-A55 |
| RAM / storage | 2 GB (opt. 4 GB) / eMMC 32 GB (opt. 64 GB) |
| Screen | 15.6", 1920×1080, capacitive 10-point touch (goodix-ts controller) |
| OS | Android 13, model `rk3566_t`, build `ZX-SMT156-R128V1.2B-15.6-1920x1080-…` |
| Network | Ethernet (PoE+ on some versions), Wi-Fi 6E, Bluetooth |
| Smart home radio | 802.15.4 (Zigbee — Silicon Labs gateway; Thread — per the vendor) |
| Interfaces | 2 relays, 2 IO lines, 2× RS485, IR receiver, RGB light, temperature and humidity sensor, speaker, microphone |
| Power | 12 V / 2 A or PoE+ (802.3at) |
| Root | the stock firmware has `su` (vendor documentation: `adb shell` → `su`) |

## 2. Vendor hardware API

All devices are available to ordinary apps through `/dev` nodes (permissions `crwxrwxrwx`, SELinux Permissive); no root needed.

### 2.1. Summary

| Node / device | What it is | How to control it |
| --- | --- | --- |
| `/dev/gpio_control` | Relays and IO lines | `ioctl`, library `libgpio_control.so`, class `com.sys.gpio.gpioJni` |
| `/dev/ledjni` | RGB light | `ioctl`, library `libjnielc.so`, class `com.example.elcapi.jnielc` |
| input `sun-ths` | Temperature | `EV_ABS` event, axis `ABS_THROTTLE` (0x06) |
| input `sun-hum` | Humidity | `EV_ABS` event, axis 0x1d |
| input `fdd70030.pwm` | IR receiver | Android key events |
| input `adc-keys`, `rk805 pwrkey` | Buttons, power | Android key events |
| `/dev/ttyS5`, `/dev/ttyS9` | RS485 #1 (RS-1) and #2 (RS-2) | ordinary serial port |
| MQTT :1883, topics `gw/<EUI64>/…` | Silicon Labs Zigbee gateway | Z3Gateway JSON commands |

The Java package names (`com.sys.gpio`, `com.example.elcapi`) must not be changed — the JNI libraries look for exactly these.

### 2.2. Relays and IO — `/dev/gpio_control`

Java: `gpioJni.ioctl_gpio(int gpio, int cmd, int value)`

- `cmd = 0` — set level `value` (1 high, 0 low);
- `cmd = 1` — read the level, returns 0 or 1.

Internally the library opens `/dev/gpio_control` (O_RDWR) and calls `ioctl(fd, request, &gpio)`:

| Action | request | Argument |
| --- | --- | --- |
| On (high level) | `0x40000001` | pointer to `int gpio` |
| Off (low level) | `0x40000000` | pointer to `int gpio` |
| Read | `0x80000000` | pointer to `int gpio`; the result is the ioctl return value |

| GPIO | Purpose per the vendor PDF | In the smt-test demo app |
| --- | --- | --- |
| 0 | IO-1 (input/output) | IO-1 |
| 1 | IO-2 (input/output) | IO-2 |
| 2 | Relay 2 (IN2) | Relay-1 |
| 3 | Relay 1 (IN1) | Relay-2 |

The PDF and the demo app number the relays differently — check which relay clicks and label the terminals. Public sources list GPIO 4 and 5 for the related SMT97T; for the SMT156 use 2 and 3.

Python example (Termux on the panel):

```python
import fcntl, os, struct
fd = os.open("/dev/gpio_control", os.O_RDWR)
def gpio_set(g, on): fcntl.ioctl(fd, 0x40000000 | (1 if on else 0), bytearray(struct.pack("i", g)), True)
def gpio_get(g):     return fcntl.ioctl(fd, 0x80000000, bytearray(struct.pack("i", g)), True)
gpio_set(3, True); print(gpio_get(3))   # relay 1 on → 1
```

### 2.3. RGB light — `/dev/ledjni`

```
seekstart()            → open("/dev/ledjni", O_RDONLY)
ledseek(0xA1, 0..15)   → red, brightness 0–15
ledseek(0xA2, 0..15)   → green
ledseek(0xA3, 0..15)   → blue
ledoff()               → ioctl(fd, 0x99, 0) — turn off
seekstop()             → close(fd)
```

The channels are independent: for a pure colour set the other channels to 0. Panel Assistant already exposes the light as a `light` entity — do not control it from two apps at once.

### 2.4. Temperature and humidity

The GXHT30 sensor shows up as two input devices: `sun-ths` (temperature, axis `ABS_THROTTLE`) and `sun-hum` (humidity, axis 0x1d). The `eventN` numbers differ between revisions (event4/event5; on versions with a light sensor event6/event7), so look the device up by name.

```bash
adb shell getevent -lt                  # event stream
adb shell getevent -p /dev/input/event5 # current axis value
#  /dev/input/event5: 0003 001d 0000002d   → 0x2d = 45 %
```

In the vendor documentation the values are whole degrees and percent in hex. If you see numbers around 2500, they are hundredths — divide by 100 (the diagnostics detects the scale itself). The case is warmed by the electronics: after an hour of operation compare with a reference thermometer and set an offset.

### 2.5. IR receiver

The external plug-in IR receiver (device `fdd70030.pwm`) delivers remote buttons as Android keys: 19 up, 20 down, 21 left, 22 right, 66 OK. There is no IR transmitter — to control appliances you need an external unit (Broadlink, ESPHome).

### 2.6. RS485

Two ports: RS-1 = `/dev/ttyS5`, RS-2 = `/dev/ttyS9`. The demo project uses `android_serialport_api` (default speed 115200) and the `libttyprint.so` test (`uart(5)`, `uart(9)`). By default the ports are `crw-rw---- system` — an ordinary app needs root or `chmod`. For Home Assistant: a `socat` bridge in Termux → the Modbus `rtuovertcp` integration (see section 4).

### 2.7. Zigbee — built-in Silicon Labs gateway (Z3Gateway + MQTT)

The 802.15.4 module is a Silicon Labs EFR32 acting as a Zigbee coordinator. On an SMT156 with firmware `ZX-SMT156-R128V1.2A-GG-15.6-J4.16-20240817` it is served by the init service `zigbee` (`/system/bin/zigbee.sh`), which starts the host program `lmiot-efr32 -n 1 -p /dev/ttyS6 -b 115200` — the module sits on **/dev/ttyS6, 115200 baud**. Detailed report: `./smt156.sh zigbee`. The gateway host program (based on Z3Gateway) talks MQTT: the vendor app runs an MQTT broker on port 1883 on the panel and the gateway connects to it. Commands go to the topic `gw/<gateway EUI64>/commands` as JSON:

```json
{"commands":[{"command":"plugin network-creator start 1","postDelayMs":0}]}
```

| Action | Commands |
| --- | --- |
| Form a Zigbee network | `plugin network-creator start 1` |
| Permit joining | `plugin network-creator-security open-network` |
| Light on | `zcl on-off on`, then `plugin device-table send {device_EUI64} <endpoint>` |
| Light off | `zcl on-off off`, then `plugin device-table send {device_EUI64} <endpoint>` |

In the vendor example the gateway EUI is `38398FFFFEBF0FA8`, the device `60A423FFFE0909BF`, endpoint `02`; your panel has its own EUI (the diagnostics looks for it in the `gw/…` topics). The gateway publishes replies and events to neighbouring `gw/<EUI64>/…` topics — watch them with `mosquitto_sub -h <panel IP> -t 'gw/#' -v`.

## 3. Panel Assistant on the SMT156

| Feature | Status |
| --- | --- |
| Dashboard, brightness, screen | Works without root |
| RGB light | Works (`/dev/ledjni`) |
| Proximity and light sensors | Confirmed |
| Temperature/humidity | Optional, not verified on hardware |
| Relays | Not in the SMT156 profile yet → the `bridge/panel_bridge.py` bridge; a patch for Panel Assistant — `upstream/panel-assistant/` |
| Voice (mic/speaker) | Enable manually: Configure → Voice |
| WebView | Google WebView, no replacement needed |

The Panel Assistant integration is not built into Home Assistant: first download it from a catalog — the Marketplace (HA 2026.11 and newer) or HACS (custom repository `https://github.com/panel-assistant/ha-integration`, type Integration), then restart HA. HA 2026.8.3 or newer is required. The script helps with this in menu 3 → 6: it checks the HA version and HACS over the API (with a long-lived token, never saved), opens the links, can download the latest release over SSH into `/config/custom_components/panel_assistant` (the «Terminal & SSH» add-on) or install HACS itself.

Installation: Home Assistant → Devices & services → Panel Assistant → "Add a panel on your network" (network ADB required) or "Install using USB" in Chrome/Edge. Script: menu 3 → 4.

### 3.1. A separate Home Assistant user for the panel

The panel can run under your own account, but a separate user without administrator rights is the better choice:

- anyone can walk up to a wall panel — with an admin account it opens HA settings and add-ons;
- the panel's sign-in can be revoked on its own, without touching phones and PCs;
- the logbook shows that an action came from the panel;
- Panel Assistant picks a dashboard this user can access: the one chosen manually → the user's default → the system default → the first available.

**How to create it** (as an administrator): Settings → People → «Add person»

| Field | Value |
| --- | --- |
| Name | e.g. «Kitchen panel» |
| Allow login | on |
| Username | e.g. `panel-kitchen` (one per panel) |
| Password | a separate, long one |
| Administrator | **off** |
| Can only log in from the local network | **on** |

Then, when setting up the panel («Open the panel's setup page» → sign in), sign in as this user. The Panel Assistant integration is installed and configured by an administrator; the panel does not need those rights.

**A dashboard for the panel.** Settings → Dashboards → «Add dashboard», set who can see it, and choose it in Panel Assistant for this panel (or make it the panel user's default: sign in as that user → Profile → «Dashboard»).

**Limitation.** Home Assistant has no per-device permissions: a non-admin user can still control every entity (through the API or by opening other dashboards). A separate user protects the settings, not the devices. For locks, alarms and gates use cards with a confirmation or a PIN code.

**If the panel is removed or lost:** Settings → People → the panel user → turn off login (or that user's Profile → Refresh tokens → delete), then remove the panel in the Panel Assistant integration.

## 4. Connecting the features to Home Assistant

| Feature | Path into HA | Status |
| --- | --- | --- |
| Dashboard, light, brightness, sensors | Panel Assistant | ready |
| Relays, IO | WallPanelControl or `panel_bridge.py` (MQTT) | works without root |
| Temperature/humidity | Panel Assistant; fallback — `panel_bridge.py` | verify the scale |
| IR remote | `panel_bridge.py` → topic `panel/<node>/ir` | needs access to `/dev/input` |
| RS485 / Modbus | `socat` in Termux → Modbus `rtuovertcp` | needs root or `chmod` |
| Bluetooth proxy | Ava (ESPHome) → Bermuda | experimental |
| Zigbee (built-in) | ZHA via the `socket://IP:6638` bridge (menu 6) or MQTT mode | ZHA recommended |
| Matter / Thread | Matter Server on HAOS; Thread — separate module | recommended |

### 4.1. Built-in Zigbee in HA via ZHA (recommended)

The EFR32 module is on `/dev/ttyS6`, 115200 baud, ASH protocol with software flow control (`lmiot-efr32 -n 1` = XON/XOFF). It is a standard Silicon Labs (EZSP) module that ZHA works with.

The init service `zigbee` runs `/system/bin/zigbee.sh`, which starts the gateway copy `/data/vensi/lmiot-efr32` (if the copy is missing, it is created from `/system/xbin/lmiot-efr32`). `smt156.sh` (menu 6 → 2) replaces only this copy with a `ttyS6 ↔ TCP 6638` bridge (toybox `nc -L`) and keeps the original as `lmiot-efr32.orig`. The `/system` partition is not changed; the same service starts the bridge on every boot. Rollback — menu 6 → 3.

ZHA setup: Devices & services → Add integration → Zigbee Home Automation → enter manually:

| Parameter | Value |
| --- | --- |
| Radio type | EZSP |
| Port | `socket://<panel IP>:6638` |
| Speed | 115200 |
| Flow control | software |

Devices paired with the vendor app will most likely need to be paired again. Port 6638 is open on the LAN without a password — keep the panel on a trusted network. It works most reliably over Ethernet with a reserved IP.

### 4.2. MQTT mode (the vendor gateway stays, experimental)

The `lmiot-efr32` gateway is an MQTT client: `tcp://localhost:1883`, MQTT 3.1.1, login `lmiot`, password `lmiot-os3124`, client-id `gw<EUI64>` (`./smt156.sh zigbee` shows your panel's EUI64). Without the vendor app there is no broker on the panel. You can run one in Termux (`pkg install mosquitto`) bridged to the HA Mosquitto:

```
listener 1883 127.0.0.1
allow_anonymous true
connection ha
address <HA IP>:1883
remote_username <HA MQTT user>
remote_password <password>
topic gw/# both 0
```

Commands are sent from HA:

```yaml
action: mqtt.publish
data:
  topic: gw/<EUI64>/commands
  payload: '{"commands":[{"command":"plugin network-creator-security open-network","postDelayMs":0}]}'
```

This is low-level control without ready-made entities; for everyday use choose ZHA (4.1).

### 4.3. Reflashing the EFR32 Zigbee module (newer Zigbee NCP, Sonoff, Thread)

Flashing goes through the bridge (menu 6 → 2) with `universal-silabs-flasher` on the PC. If it is missing, the script offers to install it with pipx — into a separate Python virtual environment (`~/.local/share/pipx/venvs/universal-silabs-flasher`, command in `~/.local/bin`), without sudo and without touching the system Python; remove it with `pipx uninstall universal-silabs-flasher`. Over `socket://IP:6638` the tool switches the module into the Gecko bootloader and sends the `.gbl` image via XMODEM. The bridge runs without hardware flow control and passes XON/XOFF bytes through — XMODEM needs that.

| Menu 6 item | What it does |
| --- | --- |
| 5 | **Back up module firmware and parameters** → `~/smt156/zigbee-fw/module-<date>/`: `probe.txt` (EmberZNet version and full stack configuration dump), `bellows-info.txt` (role, channel, PAN ID), `zigbee-network-backup.json` (Zigbee network backup via zigpy-cli: PAN ID, keys, counters — secret), a search for the stock image on the panel — by name, by the GBL/EBL signature at the start of files and inside the vendor app APKs (`vendor/`), and the resulting `module-profile.md` |
| 6 | Flashes your own `.gbl`: reads the metadata (type, speed), warns about risks, switches the bridge speed after writing |
| 7 | Downloads an image from the latest darkxst/silabs-firmware-builder release (Sonoff ZBDongle-E by default) and **only compares** it with the module profile (`<file>.compare.md`). Writes nothing |
| 8 | Changes the bridge speed (115200 — stock NCP and bootloader; 230400/460800 — RCP) |
| 9 | Compares any `.gbl` with the module profile, e.g. the official Sonoff `ncp-uart-sw_EZNet6.10.3_V1.0.1.gbl` |

#### Module profile of a stock panel (from a probe report)

| Parameter | Value |
| --- | --- |
| Firmware | EZSP NCP, EmberZNet 6.10.3.0 build 297 |
| UART | `/dev/ttyS6`, 115200, software flow control (XON/XOFF) |
| CTUNE (crystal tuning) | 140 |
| TX power mode | 0 |
| Stack tables | PACKET_BUFFER_COUNT 250, NEIGHBOR_TABLE_SIZE 16, SOURCE_ROUTE_TABLE_SIZE 7, KEY_TABLE_SIZE 12, MAX_END_DEVICE_CHILDREN 32 |
| EUI64 | prefix `84:27:12` — a Silicon Laboratories OUI, i.e. the chip's factory EUI (not rewritten by the panel maker) |
| Gecko bootloader | did not answer the probe — normal while the application is running |
| Chip and UART/RF pins | unknown — from the module marking or an SWD dump |

**Can the Sonoff firmware be adapted?** The official ZBDongle-E `ncp-uart-sw` EmberZNet 6.10.3 firmware matches the panel module in protocol, version, speed and flow control. But it is built for the dongle board: the EFR32MG21 chip, its UART pins and crystal. Parameters inside a finished `.gbl` cannot be changed — it is signed and compressed. Adapting means a new `ncp-uart-sw` build in silabs-firmware-builder with a manifest for the panel module: chip per marking, USART on the module pins, 115200 without RTS/CTS, CTUNE 140, table sizes taken from the profile or increased. Two things are still missing for the manifest: the chip marking and the pin wiring. The wiring comes from the module documentation or an SWD flash dump.

**A full "as is" firmware backup** is only possible via SWD. The Gecko bootloader has no read command, so the firmware cannot be read over UART. You need a programmer (J-Link, ST-Link, CMSIS-DAP) on the module's SWCLK, SWDIO, GND and 3V3 pads:
```bash
commander readmem --device <chip> --region @mainflash --outfile efr32-full.bin    # Simplicity Commander, EFR32 Series 2
commander readmem --device <chip> --region @userdata  --outfile efr32-userdata.bin
openocd -f interface/cmsis-dap.cfg -f target/efm32s2.cfg -c "init; dump_image efr32-full.bin 0x0 0x100000; exit"
```
Take the size from the chip's flash size. If debug lock is enabled on the chip, reading will fail. Such a dump restores the module one-to-one, including the bootloader and tokens (EUI64, CTUNE).

**bellows and Python 3.14.** In Python 3.14 `asyncio.get_event_loop()` no longer creates an event loop implicitly, and `bellows` from pipx fails with `RuntimeError: There is no current event loop`. Since version 1.5 the script runs bellows through a wrapper that creates the loop first. If the error persists: `pipx reinstall --python python3.13 bellows`.

Disable the ZHA integration in HA before flashing, otherwise it will reconnect in the middle of writing.

**Risks — read before writing:**

- **Firmware is tied to hardware.** Not only the chip (EFR32MG21/MG24/MG13) matters, but also the UART wiring (TX/RX, RTS/CTS), the crystal and the module amplifier. Images for Sonoff ZBDongle-E, SkyConnect, SLZB are built for their boards. If such an image boots but listens on the wrong pins, the module goes silent and can only be recovered with an SWD programmer (opening the panel).
- **Flow control.** The stock module firmware uses software flow control (XON/XOFF, `lmiot-efr32 -n 1`). `ncp-uart-hw` builds and nearly all RCP builds require RTS/CTS — those lines are probably not wired on the panel. The safe option is an `ncp-uart-sw` built for this module.
- **There may be no way back.** Firmware cannot be read from the chip through the bootloader. If item 5 found no stock `.gbl` on the panel, the original firmware can only come from the vendor (ELC/lmiot) or via SWD.
- **An interrupted write is not fatal.** The Gecko bootloader stays; an incomplete flash can be repeated. The danger is a wrong firmware written completely.
- **Thread on this module.** After `ot-rcp` ZHA will not work. HA needs OpenThread Border Router with `network_device: IP:6638` — RCP over TCP is officially unsupported and unstable. For Thread a separate module on the HAOS host is more reliable.

The safest order: item 5 (backup and profile) → photograph the radio module marking → item 7 or 9 (comparison) → build an `ncp-uart-sw` for this module → an SWD dump if possible → item 6. To move the network to the new firmware, restore `zigbee-network-backup.json` (ZHA does this when migrating the radio).

### 4.3.1. Which firmware the module runs and moving to 7.4.x for Zigbee2MQTT — `tools/zigbee-fw.sh`

A standalone script working through the same bridge (menu 6, port 6638); it needs `pipx install universal-silabs-flasher zigpy-cli bellows`.

```bash
./tools/zigbee-fw.sh --host 192.168.1.50 info        # what runs: EmberZNet, EZSP, application type
./tools/zigbee-fw.sh backup                          # network backup (network key! — never publish)
./tools/zigbee-fw.sh check ncp-uart-sw-7.4.5….gbl    # is the image suitable: type, flow control, speed, version, board
./tools/zigbee-fw.sh flash ncp-uart-sw-7.4.5….gbl    # fresh backup → YES → write → version check
./tools/zigbee-fw.sh restore                         # put the network back if it is gone after the flash
./tools/zigbee-fw.sh z2m                             # Zigbee2MQTT settings (ember over TCP) with the network from the backup
```

**Where «6.10.3» comes from when the supplier says «3.0».** 6.10.3 is the firmware version — the Silicon Labs EmberZNet stack — reported by the module itself over EZSP (`info` shows «EmberZNet 6.10.3.0 build 297», EZSP v8). The supplier's «3.0» is almost certainly Zigbee 3.0, the standard's version: any EFR32MG21 with this firmware is «Zigbee 3.0».

**What Zigbee2MQTT needs.** The `ember` adapter works only with EmberZNet 7.4.x (EZSP 13) or newer. With 6.10.3 the module works in ZHA and in Zigbee2MQTT's deprecated `ezsp` adapter, kept only for older firmware. For `ember` the module has to be flashed.

**Where to get 7.4.x for this module.** An `ncp-uart-sw` build (software flow control, 115200) made for the panel's module is needed. Ready images for the Sonoff ZBDongle-E, SkyConnect, SLZB and others are built for their boards and can cut the link to the module (section 4.3). Options:
1. ask the supplier for EmberZNet 7.4.x `ncp-uart-sw` 115200 for this module — the safest;
2. build it yourself with silabs-firmware-builder (NabuCasa/darkxst, Docker) from a manifest for the module: the chip/module marking and the UART pins (TX/RX) are needed — from the module's documentation or an SWD dump.

`check` refuses non-coordinator images and warns about `ncp-uart-hw`, speeds other than 115200, versions below 7.4 and other boards' names. `flash` does not write without a fresh network backup.

**Moving from ZHA to Zigbee2MQTT.** `z2m` writes a settings file (mode 600) with the `serial` block (`tcp://IP:6638`, `adapter: ember`, `rtscts: false`) and the `advanced` block (channel, PAN ID, extended PAN ID, network key — from the backup). The network is the same, so devices stay in it and Zigbee2MQTT adds them as they talk; power cycle mains devices, press the button on battery ones. Watch the log on the first start: if Zigbee2MQTT says the network does not match and forms a new one — stop it and run `restore`.

### 4.4. The `panel_bridge` bridge: relays, IO, IR remote and climate in Home Assistant

`bridge/panel_bridge.py` runs in Termux on the panel and publishes the hardware over MQTT with Home Assistant discovery: switches «Rele 1/2», IO-1/IO-2 lines (dry-contact sensors or switches), IR remote codes and, optionally, temperature and humidity.

**What you need beforehand**

| Where | What |
| --- | --- |
| Home Assistant | the **Mosquitto broker** add-on and the **MQTT** integration |
| Home Assistant | a user for MQTT — the panel user from section 3.1 works (the HA broker accepts HA users) |
| Panel | **Termux** and **Termux:Boot** from F-Droid (not Google Play): `com.termux`, `com.termux.boot` — installed by menu 8 → 2 or by item 7 → 1 itself; open each once |
| PC | this whole repository — the script needs `bridge/panel_bridge.py` and `bridge/install-termux.sh` |

**Install with the script — menu 7 → 1**

1. The script checks that Termux and Termux:Boot are installed and asks for the broker address (Home Assistant IP — `.local` names often fail in Termux), the MQTT user and password, the panel id and name, the IO mode, and whether IR and climate are wanted.
2. It writes the settings to `panel_bridge.json`, copies the files to `/sdcard/panel_bridge/`, gives Termux storage access and exempts Termux from battery optimisation.
3. It opens Termux on the panel and types `bash /sdcard/panel_bridge/install-termux.sh` itself. The installer installs Python and `paho-mqtt`, puts the bridge into `~/panel_bridge/`, deletes the file with the password from shared storage, creates the autostart `~/.termux/boot/panel_bridge.sh` and starts the bridge (it restarts after 10 s if it exits).
4. With root the script waits for the start and shows the log; with `mosquitto_sub` it checks `panel/<id>/status = online`.

**Manually** (without the script): copy `panel_bridge.py`, `install-termux.sh` and your `panel_bridge.json` to `/sdcard/panel_bridge/`, run `termux-setup-storage` in Termux, then `bash /sdcard/panel_bridge/install-termux.sh`. Settings can also be set at the top of `panel_bridge.py`.

**C++ variant (temporary, until the relays are in Panel Assistant itself).** `bridge/cpp/panel_bridge.cpp` is the same bridge without Python: its own small MQTT 3.1.1 client and JSON reader, libc only. Settings files, MQTT topics and HA entities are the same, so the variants replace each other. About 2 MB of memory instead of ~25 MB; no Python or paho-mqtt. It is built on the panel itself: the installer puts `clang` into Termux (once) and compiles `~/panel_bridge/panel_bridge`; autostart is the same Termux:Boot. Choose it with the question in item 7 → 1, switch back and forth in 7 → 5 (the variant is kept in `~/panel_bridge/variant`). By hand: `bash /sdcard/panel_bridge/install-termux.sh --cpp` (or `--python`). On the PC the bridge is tested against a mock MQTT broker and faked hardware (gcc and clang, with ThreadSanitizer and UBSan); not yet on the panel.

To have the relays, the IO inputs and the IR keys right in Panel Assistant, `upstream/panel-assistant/` holds one change per pull request for the app (and the HA integration), the texts to send, and an RS485 proposal — see the README there.

```json
{"BROKER": "192.168.1.10", "PORT": 1883, "USER": "panel", "PASSWORD": "…",
 "NODE": "smt156_kitchen", "NAME": "SMT156 Kitchen",
 "RELAYS": {"1": 3, "2": 2}, "IO_LINES": {"1": 0, "2": 1}, "IO_MODE": "input",
 "ENABLE_IR": true, "ENABLE_CLIMATE": false}
```

**IR and climate.** The bridge needs read access to `/dev/input/eventN` of the IR receiver and the climate sensor. Without it relays and IO work, IR and climate do not. With root, menu 7 → 3 opens access, but only until the panel reboots. Enable temperature and humidity only if Panel Assistant does not provide them: two sources would conflict.

**Illuminance — optionally from the bridge.** The SMT156 light sensor gives the kernel a level 0…7; Android turns it into 10, 160, 225, 320, 640, 1280, 2600 or 10240 lx and reports only changes. So after a Panel Assistant restart (update, reboot) its «Illuminance» entity is empty («Unknown», «no reading yet» on the panel) until the level changes. Bridge 3.7 can read the current level from the kernel at once (`/dev/input/…` «lightsensor-level») and publish an «Osveshchennost» sensor in the same lux. Enable it with the question in item 7 → 5 (`ENABLE_LIGHT`). Then choose that sensor as Panel Assistant's ambient-light source — for auto-brightness and the Ambient theme.

**RGB light — through Panel Assistant.** Panel Assistant itself already handles the light's colour and brightness: its SMT156 profile drives `/dev/ledjni` (16 steps per channel), and in HA it is the «LED» light entity on the Panel Assistant device — pick the colour in its card. The bridge leaves the light alone so the two apps do not fight over it (bridges 3.4–3.5 could do it; since 3.6 the feature is removed and its old entity is deleted automatically).

**The panel's Bluetooth for BLE devices.** The bridge in Termux has no Bluetooth access: Android gives BLE only to regular apps. The panel can become a Bluetooth proxy for Home Assistant with an app that acts as an ESPHome device. To control lights the proxy must support **active connections** (GATT): Kiosk Satellite does, for example («Allow device connections» setting). Ava's documentation does not mention active connections — it describes forwarding BLE advertisements (sensors, presence). The lamp is controlled by the HA integration for that model, e.g. LED BLE or Philips Hue BLE; the panel only relays the commands.

**In one device with Panel Assistant.** By default the bridge creates a separate MQTT device. If Panel Assistant is installed on the panel, during installation or in menu 7 → 5 you can choose «Show them in the Panel Assistant device». The bridge then sends the panel's MAC addresses to MQTT instead of a device name (`connections: [["mac", …]]`). Panel Assistant registers its device with the same MACs, and Home Assistant merges devices that share `connections`: relays, IO and IR appear on the Panel Assistant device card, while the name, model and area stay Panel Assistant's. The script takes the MACs from the panel (`/sys/class/net/eth0|wlan0/address`); if they are not passed, the bridge reads them itself. After the move the old separate «SMT156 …» device in the MQTT integration stays empty — delete it. If the merge did not happen:
1. The bridge version on the panel must be 3.6 or newer (menu 7 → 2, line «Version on the panel»). If it is older, the `bridge/` folder on the PC has an old `panel_bridge.py`: update the whole repository and repeat 7 → 5 (script 3.6 warns about this itself).
2. The log (7 → 2) must contain `device: linked to the Panel Assistant device by MAC …`.
3. The Panel Assistant device card in HA («Device info») must show a MAC. Panel Assistant adds the MAC only if the panel app reports it. Without a MAC on the card there is nothing to merge by — give the bridge device the same area.
4. At least one MAC on the card must match `MACS` in `~/panel_bridge/panel_bridge.link.json`.

**Check and remove:** menu 7 → 2 — process, autostart and the last log lines (`~/panel_bridge/panel_bridge.log`); menu 7 → 4 — remove the bridge, then delete the device in HA's MQTT integration; menu 7 → 5 — update only the bridge program (settings and password on the panel are kept).

## 5. The `smt156.sh` service script

```bash
sudo pacman -S --needed android-tools android-udev gptfdisk zstd pv mosquitto curl python-pipx
yay -S rkdeveloptool-git
pipx install universal-silabs-flasher       # only for reflashing the Zigbee module
pipx install bellows zigpy-cli              # Zigbee network info and backup (menu 6 → 5), optional
sudo pacman -S --needed openssh git python-yaml   # menus 9 and 10 (HA configuration, dashboards)
sudo pacman -S --needed qrencode                  # menu 11: QR code of the Linphone config for a phone, optional
chmod +x smt156.sh smt156.ru.sh
./smt156.sh                                 # menu (English; with a Russian locale it opens smt156.ru.sh)
./smt156.sh --lang en diag                  # diagnostics right away, forced English
```

| Menu item | What it does |
| --- | --- |
| 1. Backup | Asks for the connection: network (panel IP, ADB 5555) or USB. Options: full over ADB with root (whole eMMC and/or partitions, SHA-256 check, data read live), full over USB in Loader mode (no root, fully consistent copy), light without root (properties, APKs, settings, launcher), comparison of methods. While downloading it shows percent, amount, current speed and time left (for the whole image and for each partition). Splits the image into partitions, writes `SHA256SUMS.txt` and `backup-method.txt` (see 5.1). |
| 2. Panel Assistant rollback | Removes PA (and optionally Termux/WallPanelControl/Ava), restores the stock launcher, reinstalls stock APKs; Android factory reset; restore partitions from a backup (Loader, `wlx`); write a full image (last resort, type `YES`). |
| 3. Firmware + PA | File check (RKFW/RKAF/GPT), unpacking with the built-in Python unpacker (`~/smt156/tools/rkunpack.py`, no external tools needed), `ZX-SMT156` string check, partition table comparison; per-partition flashing without the bootloader or a full flash via `upgrade_tool uf`, or, without it, via `rkdeveloptool` (`ul` loader → `gpt` partition table → `wlx` all images); PA install. |
| 4. Diagnostics | `summary.md` report + archive: firmware, root, network and MAC, partitions, apps, WebView, `/dev` nodes, temperature/humidity (with scale), IR, RS485, radio module processes and UART, open ports, Zigbee gateway EUI, OTBR. Installs the vendor test app `smt-demo.apk`, live `getevent` stream. |
| 5. README | Copies this file to the work folder and creates `README-device.md` with your panel's data from the last diagnostics. |
| 6. Zigbee → HA | Status; EFR32 bridge for ZHA (EZSP over TCP 6638, survives reboots, /system untouched); restore the stock gateway; MQTT mode instructions; module firmware and parameter backup, comparison with downloaded images, `.gbl` flashing, bridge speed (section 4.3). |
| 7. panel_bridge bridge | Install the relay/IO/IR bridge in Termux on the panel, status and log, IR/climate access, removal (section 4.4). |
| 8. APK installation | Files from the PC (.apk, .apks/.xapk/.apkm, folder), F-Droid (Termux etc.), removal, list (section 5.4). |
| 9. HAOS and Panel Assistant configuration | Download the HA and add-on configuration without passwords, put it into a git repository, upload changes back with a check and rollback; Panel Assistant settings on the panel: download, upload, roll back, full `.hpb` backup (section 5.5). |
| 10. Dashboards | List, download to YAML, upload into an existing dashboard, install a new one from a file, the panel's home dashboard (section 5.6). |
| 11. Dahua doorbell | Melodies to the panel (into the Android system sounds) and to Home Assistant, a Linphone config for the panel and phone loaded without publishing the password, Linphone install and permissions (section 5.7). |

### 5.1. Network vs USB backup — how complete are they

In scope both methods are equally complete: the whole eMMC is read from sector 0 to the end. The only difference is whether Android is running during the read.

| | Network / USB via ADB (menu 1 → 1) | USB in Loader mode (menu 1 → 2) |
| --- | --- | --- |
| What is read | whole eMMC (`/dev/block/mmcblk2`), sector 0 → end | whole eMMC, sector 0 → end |
| Bootloader, GPT, serial number and MAC | yes | yes |
| Hardware areas `mmcblk2boot0/1` | yes, as separate files | no |
| Android during the read | running | off |
| `boot`, `super`, `vbmeta`, `dtbo`, `recovery`, `uboot` | exact copy (mounted read-only) | exact copy |
| `userdata`, `metadata`, `cache`, `misc` | live snapshot, unfinished writes possible | exact copy |
| Root | required (`su` is in the firmware) | not required |
| Speed, ~29 GiB | Wi-Fi — an hour or more, Ethernet is faster | USB 2.0 — ~30–60 min |
| Verification | size + SHA-256 of small partitions | image size |

For a firmware rollback the network backup is complete: everything needed to boot is copied exactly. When `userdata` is restored from a live snapshot, the file system may need a check and the latest changes may be lost; a rollback usually wipes `userdata` with a factory reset anyway.

Recommendation: make one reference backup over USB in Loader mode (before any changes), then back up over the network before each step. Before a network backup the script offers to stop third-party apps and runs `sync`. Use Ethernet: if Wi-Fi drops, the image will be incomplete (the script checks the size).

Every backup gets a `backup-method.txt` file (`adb-live`, `loader` or `light`). The method is shown in the backup list, and when restoring `userdata`/`metadata` from `adb-live` the script warns and asks for confirmation. Comparison of the methods inside the script: menu 1 → 4.

Work folder `~/smt156` (variable `SMT156_DIR`): `backup-<date>/`, `diag-<date>/`, `fw-<name>/`, `smt156.conf` (panel IP, HA address).

### 5.3. Panel stuck on the logo, Loader-mode backup cannot read

After `reboot loader` the boot logo stays on the screen — that is what Loader mode looks like, the panel is not broken. To return to Android: `sudo rkdeveloptool rd` or power it off and on.

| Symptom | Cause | What to do |
| --- | --- | --- |
| `lsusb \| grep 2207` is empty | the PC does not see the panel on USB | USB-C data cable into the panel's USB-C port, directly into the PC, no hub |
| `2207:350a` present, `rkdeveloptool rfi` → `Creating Comm Object failed` | no permissions on the USB device | the script offers a udev rule `/etc/udev/rules.d/99-rk-rockusb.rules` or sudo; reconnect the cable after the rule |
| `2207:350a` present but the script says it «did not enter Loader mode» | before 1.7 the script looked for `Mode=` in `rkdeveloptool ld` output, while rkdeveloptool prints just `Loader` | update the script to 1.7 |
| the panel is already on the logo but menu 1 → 2 waits for ADB | older script versions looked for ADB first | since 1.6 the script detects that the panel is already in Loader and reads the memory right away |
| `lsusb` shows `2207:0017 … rk3566_t` | that is Android (ADB/MTP), not Loader; Loader is `2207:350a` | before 2.3 the script confused them; now it switches the panel to Loader itself |
| Android booted after `reboot loader` | the firmware does not support entering Loader | Recovery/Update button while applying power, or an ADB backup (menu 1 → 1) |

USB check with hints: menu 1 → 5.

### 5.2. Translating the script

`smt156.ru.sh` is the source. `tools/i18n.py build` replaces every line containing Cyrillic with its English counterpart from `i18n/smt156.en.tsv` (`russian<TAB>english`, leading spaces stripped) and writes `smt156.sh`; code lines stay byte-for-byte identical. After changing the Russian script:

```bash
python3 tools/i18n.py check     # lines without a translation
# add them to i18n/smt156.en.tsv
python3 tools/i18n.py build     # regenerate smt156.sh
bash -n smt156.sh
```

### 5.4. Installing APKs — menu 8

| Item | What it does |
| --- | --- |
| 8 → 1 | Installs from the PC a `.apk` file, a split app `.apks` / `.xapk` / `.apkm` (parts are installed together via `adb install-multiple`) or every APK in a folder; a folder with `base.apk` and `split_*.apk` counts as one app. Optionally grants all permissions at once (`-g`) |
| 8 → 2 | Downloads Termux and Termux:Boot from f-droid.org and installs them (needed for the bridge, section 4.4) |
| 8 → 3 | Downloads any packages from F-Droid by name (e.g. `com.termux.api`) and installs them |
| 8 → 4 | Removes a third-party app (Panel Assistant — via menu 2 → 1) |
| 8 → 5 | Lists third-party apps with versions |
| 8 → 6 | Turns ADB install verification back on |
| 8 → 7 | WebView: shows the current version and the allowed implementations, installs a new Google WebView from a file (`com.google.android.webview`, variant arm64-v8a + armeabi-v7a, Android 10+ or 12L+; the signature must match the installed one), selects the implementation and restarts Panel Assistant |

Without the menu: `./smt156.sh apk file1.apk folder/ bundle.apks`. The script explains install errors: a different signature (remove the old version), a downgrade (offers `-d`), a build for another CPU (the panel needs `arm64-v8a` or `armeabi-v7a`), a too-new Android version, missing parts of a split app. Files downloaded from F-Droid stay in `~/smt156/apk/`.

**Where to get a new WebView.** The panel has no Google Play, so the new version is downloaded by hand from APKMirror: https://www.apkmirror.com/apk/google-inc/android-system-webview/ (item 8 → 7 opens the page itself). Take the newest version without the «beta» label, variant «arm64-v8a + armeabi-v7a», «Android 10+» or «12L+», «nodpi», type APK, about 90–250 MB. A ~5 MB file does not fit — it is a stub that needs a separate Trichrome Library. The script finds the downloaded file in Downloads by itself and checks the architecture in the file name, the size and that the version is newer than the installed one.

**`INSTALL_FAILED_VERIFICATION_FAILURE: Install not allowed`** — the package verifier rejected the ADB install. The script shows which verifiers the panel has, offers to turn verification off (`settings put global verifier_verify_adb_installs 0` and `package_verifier_enable 0`) and retries. Turn it back on with menu 8 → 6. If the refusal remains after that, it is a firmware restriction: install the APK on the panel itself through a file manager or ask the seller.

### 5.5. Home Assistant OS and Panel Assistant configuration — menu 9

**Home Assistant OS (items 9 → 1…4)** work through `tools/ha-config.sh` over SSH. HA needs the «Terminal & SSH» add-on (or «Advanced SSH & Web Terminal») with your public key in `authorized_keys`. If you have no key, the script creates `~/.ssh/haos_ed25519` and shows the line to paste there. The address, port, user and key path are remembered in `~/smt156/smt156.conf`.

| Item | What it does |
| --- | --- |
| 9 → 1 | Downloads `/config` and (optionally) the add-on files and settings to `~/smt156/ha-config/ha-config-<date>/`, with a `.tar.gz` next to it. Passwords, tokens and keys become `REDACTED` on the server itself; `secrets.yaml`, `.storage`, databases and logs are never downloaded. The files can go straight into the configuration git repository (see below) |
| 9 → 2 | Uploads changes back: from the latest downloaded folder, from the git repository, or from any `ha-config.sh` folder/archive. Shows the differences first and asks for confirmation. The server keeps a copy of the changed files, then runs `ha core check`; if the check fails, the files are put back. `REDACTED` lines keep their real values on the server. Optionally add-on settings and an HA restart |
| 9 → 3 | Undoes the last upload (puts the files back from the copy on the server) |
| 9 → 4 | The git repository folder with the configuration in the `/config` layout (e.g. your `home-assistant-config`) |

**Configuration git repository.** On download only the files not excluded by the repository's `.gitignore` are copied into it; add-ons (`addon_configs`) are not copied, they have their own layout. Files that came from the server with `REDACTED` password placeholders (e.g. examples with a password) keep the repository version — to have them updated too, keep the passwords in `secrets.yaml` and write `!secret <name>` in the files. The script then shows `git status` and offers a commit; you run `git push` yourself. On upload from the repository the server gets the files tracked by git, except the `.git*` files, video and sound, and files over 5 MB.

**Panel Assistant (items 9 → 5…9)** talk to the panel itself through the ha-paneld app's HTTP API on port 8888 (`http://panel-IP:8888`); no ADB needed. If the panel is in hardened mode it asks to approve the request on its screen (or in Home Assistant) — approve it and press Enter in the script.

| Item | What it does |
| --- | --- |
| 9 → 5 | Downloads the panel settings to `~/smt156/pa-config/*.json` (`/api/v1/config/export`). Without passwords by default; with passwords only after approval on the panel, and the file gets mode 600 |
| 9 → 6 | Uploads a settings file: a dry run with the list of changes first, then the apply, guarded against concurrent edits. To copy settings to another panel choose «file from another panel» — only the common settings are applied then |
| 9 → 7 | The settings history on the panel itself: roll back to any earlier revision (this also undoes 9 → 6) |
| 9 → 8 | Full panel backup into an encrypted `.hpb` file (all ha-paneld settings, optionally the HA Companion login). The archive password is not stored anywhere |
| 9 → 9 | Restore from `.hpb`: the archive and password are checked first, then, after typing `YES`, written |

The Panel Assistant integration also keeps a panel backup in `/config/panel_assistant/backups` before it updates the app — it is included in the downloaded configuration (9 → 1).

Without the menu: `./smt156.sh haconf`.

### 5.6. Home Assistant dashboards — menu 10

They use the Home Assistant WebSocket API (`tools/ha_dash.py`, standard Python only; reading YAML files needs `python-yaml`). A long-lived token of an **admin** is needed — the panel user's token (section 3.1) will not do. The token is kept in the script's memory only.

| Item | What it does |
| --- | --- |
| 10 → 1 | Lists dashboards: address, mode (`storage` — created in the UI, `yaml` — a file in `configuration.yaml`), title |
| 10 → 2 | Downloads one or all dashboards to `~/smt156/dashboards/` as YAML (ready for «Edit → Raw configuration editor») |
| 10 → 3 | Replaces an existing dashboard with a YAML/JSON file; the previous version is saved to `~/smt156/dashboards/backup/` |
| 10 → 4 | Creates a new dashboard from a file (address with a hyphen, e.g. `dashboard-smt156`, title, icon) and optionally makes it the panel's home screen |
| 10 → 5 | The panel's home dashboard: the Panel Assistant «Home dashboard» entity (`text.…_home_dashboard`), value `address/view-path`, e.g. `dashboard-smt156/home` |

YAML-mode dashboards (e.g. `dashboard-panel` from `configuration.yaml`) cannot be changed over WebSocket — they are configuration files: edit the file and upload it with item 9 → 2. A file with `!include` or `!secret` tags works only in YAML mode. Without the menu: `./smt156.sh dash`.

### 5.7. Dahua doorbell: melodies and Linphone — menu 11

The menu is made for the `dahua-vto2311-home-assistant` project (Dahua VTO2311R-WP door station, Asterisk on Home Assistant, Linphone on the panel and phone). Set the project folder once with item 11 → 7 — melodies then default to its `media/doorbell_sounds`.

| Item | What it does |
| --- | --- |
| 11 → 1 | Copies a melody (or every one in a folder) to the panel into `/sdcard/Ringtones`, `Notifications` or `Alarms` and adds it to the Android media library — so it appears in the system sound list without a reboot. Cyrillic names and spaces are transliterated. A single melody can be made the default sound right away |
| 11 → 2 | Your melodies on the panel (default sounds are marked): make one the ringtone, notification or alarm sound, delete |
| 11 → 3 | Copies a melody to Home Assistant over SSH (settings from menu 9): to `/media/doorbell_sounds` (the bell on the Raspberry Pi speaker) and optionally to `/config/www/doorbell_sounds` (playback on the panel by link). Shows the line for `input_select.doorbell_chime` in `packages/doorbell.yaml` |
| 11 → 4 | Creates a Linphone remote-provisioning XML for number 302 (panel), 301 (phone) or another: SIP server, port, password, G.711A/H.264 codecs like the door station, no STUN/ICE/SRTP, applied once. For the panel — a ringtone picked from the uploaded melodies and an always-running Linphone service. The password is typed hidden and not stored; the file `~/smt156/linphone/linphone-<number>.xml` gets mode 600 |
| 11 → 5 | Installs Linphone (`org.linphone`) from F-Droid and grants its permissions |
| 11 → 6 | Linphone permissions for a call above all windows: microphone, camera, notifications, «display over other apps», background work, no battery restrictions |
| 11 → 7 | The doorbell project folder |

**How the config reaches Linphone.** To the panel — via `adb reverse`: the script serves the file only on the PC's `127.0.0.1`, at a random path and once, and Linphone on the panel opens `linphone-config:http://127.0.0.1:…` (ADB carries it to the PC). The file never goes onto the network or into `/config/www`, where `/local/` is readable without login. To a phone — a one-time link on the home network for 5 minutes (plus a QR code if `qrencode` is installed): in Linphone on the phone open the assistant → «Remote provisioning». Linphone must be opened once and its terms accepted first.

**Linphone ringtone.** Linphone plays the ringtone stored in its own settings (without one — the system ringtone). Item 11 → 4 writes the chosen melody into the config; you can change it later in Linphone too: Settings → Calls → Ringtone. Panel Assistant does not pick system sounds itself — a chime on the panel from Home Assistant is played by its media player (`media_player.play_media` with a `/local/doorbell_sounds/…` link).

Without the menu: `./smt156.sh doorbell`.

## 6. Safety

- Always make a full backup before flashing (reference one — menu 1 → 2, USB in Loader mode) and verify `SHA256SUMS.txt`.
- Never run `rkdeveloptool ef` or `upgrade_tool lf` — they erase the whole memory, including the serial number and MAC.
- Flash only files with the `ZX-SMT156` string for your board revision.
- Backups contain personal data and Wi-Fi passwords — do not publish them. The same goes for `zigbee-network-backup.json` (network keys).
- Do not control one device (light, relays) from two apps at the same time.
- The downloaded HA configuration has no passwords but still holds addresses and device names; never publish a full `.hpb` panel backup, settings exported «with passwords», or the HA token.

## 7. Links

- Panel Assistant: https://panel-assistant.io/ and the SMT156 page: https://panel-assistant.io/hardware/panels/electron/smt156/
- ELC SMT156: https://www.elclcd.com/products/15-6-smart-home-panel-smt156
- rkdeveloptool (AUR): https://aur.archlinux.org/packages/rkdeveloptool-git
- WallPanelControl: https://github.com/AlessandroTischer/WallPanelControl
- Ava (Bluetooth proxy): https://github.com/knoop7/Ava
- silabs-firmware-builder (darkxst): https://github.com/darkxst/silabs-firmware-builder
- universal-silabs-flasher: https://github.com/NabuCasa/universal-silabs-flasher
