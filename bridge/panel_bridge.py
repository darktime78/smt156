#!/data/data/com.termux/files/usr/bin/python
# panel_bridge.py v3.7 — MQTT bridge for the ELC SMT156 (rk3566_t), runs in Termux on the panel.
# Based on the vendor documentation (android13 Smart Home Interface Call):
#   /dev/gpio_control: GPIO0 = IO-1, GPIO1 = IO-2, GPIO2 = relay 2 (IN2), GPIO3 = relay 1 (IN1)
#   ioctl: write 0x40000000|value, read 0x80000000, argument — pointer to int gpio
#   The RGB light (/dev/ledjni) is left to Panel Assistant (its LED light entity: colour and brightness).
#   IR receiver: input «fdd70030.pwm»; climate: input «sun-ths» (ABS_THROTTLE) and «sun-hum» (axis 0x1d)
#   Light sensor: input «lightsensor-level», ABS_MISC = level 0..7; Android turns it into lux with the
#   table LIGHT_LUX (seen in dumpsys sensorservice) and reports only changes, so after an app restart
#   Panel Assistant has no value until the level changes. The bridge reads the current level at once.
import fcntl, json, os, select, struct, threading, time
import paho.mqtt.client as mqtt

# ---- settings ----------------------------------------------------------------
BROKER = "192.168.1.10"      # Home Assistant IP (Mosquitto broker app)
PORT = 1883
USER = "panel"
PASSWORD = "change-me"
NODE = "smt156_gostinaya"
NAME = "SMT156 Gostinaya"
RELAYS = {1: 3, 2: 2}        # relay -> GPIO (verify by the click; {} — disable)
IO_LINES = {1: 0, 2: 1}      # IO line -> GPIO; {} — disable
IO_MODE = "input"            # "input" — sensor (dry contact), "output" — switch
ENABLE_IR = True
ENABLE_CLIMATE = False       # True only if Panel Assistant does not provide temperature/humidity
ENABLE_LIGHT = False         # illuminance from the light sensor, available right after a start
TEMP_OFFSET = 0.0            # correction for case self-heating, °C
POLL = 1.0                   # IO input polling, seconds
LINK_TO_PANEL = False        # True: entities appear inside the Panel Assistant device (matched by MAC)
MACS = []                    # panel MAC addresses for that; empty — read from /sys/class/net
# -----------------------------------------------------------------------------
# The settings above can be overridden by a JSON file (written by smt156.sh, menu 7):
#   ~/panel_bridge/panel_bridge.json, or the path in $PANEL_BRIDGE_CONFIG
#   {"BROKER": "192.168.1.10", "USER": "panel", "PASSWORD": "...", "RELAYS": {"1": 3, "2": 2}, ...}
#   panel_bridge.link.json next to it (optional) adds {"LINK_TO_PANEL": true, "MACS": [...]}
_here = os.path.dirname(os.path.abspath(__file__))
for _cfg in (os.environ.get("PANEL_BRIDGE_CONFIG") or os.path.join(_here, "panel_bridge.json"),
             os.path.join(_here, "panel_bridge.link.json")):
    if not os.path.exists(_cfg):
        continue
    with open(_cfg) as _f:
        for _k, _v in json.load(_f).items():
            if _k in ("RELAYS", "IO_LINES") and isinstance(_v, dict):
                _v = {int(a) if str(a).isdigit() else a: int(b) for a, b in _v.items()}
            if _k.isupper() and _k in globals():
                globals()[_k] = _v
    print(f"config: {_cfg}")

GPIO_DEV = "/dev/gpio_control"
CMD_WRITE, CMD_READ = 0x40000000, 0x80000000
EV_KEY, EV_ABS = 1, 3
ABS_THROTTLE, ABS_HUM, ABS_MISC = 0x06, 0x1D, 0x28
LIGHT_LUX = [10, 160, 225, 320, 640, 1280, 2600, 10240]   # level -> lux, as the firmware's Android driver
EVIOCGABS_MISC = (2 << 30) | (24 << 16) | (ord("E") << 8) | (0x40 + ABS_MISC)   # _IOR('E', 0x40+abs, input_absinfo)
EVENT_FMT = "qqHHi"          # struct input_event on arm64
EVENT_SIZE = struct.calcsize(EVENT_FMT)
BASE = f"panel/{NODE}"
AVAIL = f"{BASE}/status"


def panel_macs():
    """MAC addresses Panel Assistant reports for this panel (the same /sys values)."""
    found = list(MACS)
    if not found:
        try:
            ifaces = sorted(os.listdir("/sys/class/net"))
        except OSError:
            ifaces = []
        for iface in ifaces:
            if not iface.startswith(("eth", "wlan")):
                continue
            try:
                with open(f"/sys/class/net/{iface}/address") as f:
                    found.append(f.read().strip())
            except OSError:
                pass
    return sorted({m.lower() for m in found if m and m.strip("0:")})


# Home Assistant joins devices that share a connection: with the panel's MAC our MQTT entities
# land in the Panel Assistant device. No name/model here, so that device keeps Panel Assistant's.
# A new identifier (…_panel) avoids clashing with an older separate «SMT156» MQTT device.
_macs = panel_macs() if LINK_TO_PANEL else []
if _macs:
    DEVICE = {"identifiers": [f"{NODE}_panel"], "connections": [["mac", m] for m in _macs]}
    print(f"device: linked to the Panel Assistant device by MAC {', '.join(_macs)}")
else:
    DEVICE = {"identifiers": [NODE], "name": NAME, "manufacturer": "ELC", "model": "SMT156"}
    if LINK_TO_PANEL:
        print("device: LINK_TO_PANEL is on, but no MAC address was found — separate device")
gpio_lock = threading.Lock()
gpio_fd = os.open(GPIO_DEV, os.O_RDWR) if (RELAYS or IO_LINES) else None
OUTPUTS = dict(RELAYS)                                   # everything that can be controlled
if IO_MODE == "output":
    OUTPUTS.update({f"io{n}": g for n, g in IO_LINES.items()})


def gpio_set(gpio, on):
    with gpio_lock:
        fcntl.ioctl(gpio_fd, CMD_WRITE | (1 if on else 0), bytearray(struct.pack("i", gpio)), True)


def gpio_get(gpio):
    with gpio_lock:
        return fcntl.ioctl(gpio_fd, CMD_READ, bytearray(struct.pack("i", gpio)), True) == 1


def key(n):
    return f"relay{n}" if isinstance(n, int) else str(n)


def find_input(keywords):
    """{keyword: /dev/input/eventN} by input device name."""
    name, found = "", {}
    # device names may contain non-UTF-8 bytes (seen on SMT156) — decode leniently
    with open("/proc/bus/input/devices", encoding="utf-8", errors="replace") as f:
        for line in f:
            if line.startswith("N: Name="):
                name = line.split("=", 1)[1].strip().strip('"').lower()
            elif line.startswith("H: Handlers="):
                for h in line.split("=", 1)[1].split():
                    if h.startswith("event"):
                        for k in keywords:
                            if k in name and k not in found:
                                found[k] = f"/dev/input/{h}"
    return found


def climate_value(raw):
    """Vendor documentation: whole units; some firmware builds report hundredths."""
    return round(raw / 100, 1) if raw > 200 else float(raw)


def discovery(client):
    def pub(kind, obj, cfg):
        cfg.update({"availability_topic": AVAIL, "device": DEVICE, "unique_id": f"{NODE}_{obj}"})
        client.publish(f"homeassistant/{kind}/{NODE}_{obj}/config", json.dumps(cfg), retain=True)
    for n in OUTPUTS:
        label = f"Rele {n}" if isinstance(n, int) else f"IO-{str(n)[2:]}"
        pub("switch", key(n), {"name": label, "command_topic": f"{BASE}/{key(n)}/set",
                               "state_topic": f"{BASE}/{key(n)}"})
    if IO_MODE == "input":
        for n in IO_LINES:
            pub("binary_sensor", f"io{n}", {"name": f"IO-{n}", "state_topic": f"{BASE}/io{n}"})
    if ENABLE_IR:
        pub("sensor", "ir", {"name": "IR kod", "state_topic": f"{BASE}/ir",
                             "value_template": "{{ value_json.code }}", "icon": "mdi:remote"})
    if ENABLE_LIGHT:
        pub("sensor", "illuminance", {"name": "Osveshchennost", "state_topic": f"{BASE}/illuminance",
                                      "unit_of_measurement": "lx", "device_class": "illuminance",
                                      "state_class": "measurement", "json_attributes_topic": f"{BASE}/illuminance/attr"})
    if ENABLE_CLIMATE:
        for k, unit in (("temperature", "°C"), ("humidity", "%")):
            pub("sensor", k, {"name": k.capitalize(), "state_topic": f"{BASE}/{k}",
                              "unit_of_measurement": unit, "device_class": k,
                              "state_class": "measurement"})


def publish_outputs(client):
    for n, g in OUTPUTS.items():
        client.publish(f"{BASE}/{key(n)}", "ON" if gpio_get(g) else "OFF", retain=True)


def on_connect(client, userdata, flags, reason_code, properties):
    print(f"mqtt: connected ({reason_code})", flush=True)
    io_last.clear()                  # republish IO states (they were «Unknown» after a start)
    client.publish(AVAIL, "online", retain=True)
    discovery(client)
    for n in OUTPUTS:
        client.subscribe(f"{BASE}/{key(n)}/set")
    publish_outputs(client)
    publish_light(client)
    client.publish(f"homeassistant/light/{NODE}_led/config", "", retain=True)   # remove the RGB entity of bridge 3.4/3.5


def on_message(client, userdata, msg):
    for n, g in OUTPUTS.items():
        if msg.topic == f"{BASE}/{key(n)}/set":
            gpio_set(g, msg.payload.decode().upper() == "ON")
            time.sleep(0.05)
            publish_outputs(client)


io_last = {}                     # last published IO state; cleared on (re)connect
light_level = None               # last light sensor level (0..7), None until read


def publish_light(client):
    if ENABLE_LIGHT and light_level is not None and client.is_connected():
        lvl = max(0, min(light_level, len(LIGHT_LUX) - 1))
        client.publish(f"{BASE}/illuminance", LIGHT_LUX[lvl], retain=True)
        client.publish(f"{BASE}/illuminance/attr", json.dumps({"level": light_level}), retain=True)


def light_read_now(fd):
    """Current ABS_MISC value of the light input (the kernel keeps it even when nothing changes)."""
    buf = bytearray(24)
    fcntl.ioctl(fd, EVIOCGABS_MISC, buf, True)
    return struct.unpack("i", bytes(buf[:4]))[0]


def io_loop(client):
    while True:
        for n, g in IO_LINES.items():
            v = "ON" if gpio_get(g) else "OFF"
            if io_last.get(n) != v and client.is_connected():   # a publish while offline is lost
                client.publish(f"{BASE}/io{n}", v, retain=True)
                io_last[n] = v
        time.sleep(POLL)


def input_loop(client):
    while True:                  # never let one error stop IR/climate for good
        try:
            _input_loop(client)
            return               # nothing to read (no devices or no access)
        except Exception as e:
            print(f"input_loop error: {e!r}, retry in 30 s")
            time.sleep(30)


def _input_loop(client):
    global light_level
    wanted = ((["pwm"] if ENABLE_IR else []) + (["sun-ths", "sun-hum"] if ENABLE_CLIMATE else [])
              + (["lightsensor"] if ENABLE_LIGHT else []))
    fds = {}
    for k, path in find_input(wanted).items():
        try:
            fd = os.open(path, os.O_RDONLY)
        except PermissionError:
            print(f"no access to {path} ({k})")
            continue
        fds[fd] = k
        print(f"reading {k}: {path}")
        if k == "lightsensor":
            try:
                light_level = light_read_now(fd)
                print(f"light: level {light_level}")
                publish_light(client)
            except OSError as e:
                print(f"light: current level not readable ({e}), waiting for a change")
    while fds:
        ready, _, _ = select.select(list(fds), [], [])
        for fd in ready:
            data = os.read(fd, EVENT_SIZE * 16)
            for i in range(0, len(data) - EVENT_SIZE + 1, EVENT_SIZE):
                _, _, etype, code, value = struct.unpack(EVENT_FMT, data[i:i + EVENT_SIZE])
                kind = fds[fd]
                if kind == "pwm" and etype == EV_KEY and value == 1:
                    client.publish(f"{BASE}/ir", json.dumps({"code": code, "ts": time.time()}))
                elif kind == "sun-ths" and etype == EV_ABS and code == ABS_THROTTLE:
                    client.publish(f"{BASE}/temperature", round(climate_value(value) + TEMP_OFFSET, 1), retain=True)
                elif kind == "sun-hum" and etype == EV_ABS and code == ABS_HUM:
                    client.publish(f"{BASE}/humidity", climate_value(value), retain=True)
                elif kind == "lightsensor" and etype == EV_ABS and code == ABS_MISC:
                    light_level = value
                    publish_light(client)


VERSION = "3.7"


def main():
    print(f"panel_bridge {VERSION} start, broker {BROKER}:{PORT}, node {NODE}", flush=True)
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=NODE)
    client.username_pw_set(USER, PASSWORD)
    client.will_set(AVAIL, "offline", retain=True)
    client.on_connect = on_connect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=2, max_delay=60)
    client.connect_async(BROKER, PORT, keepalive=30)   # retries until the broker is reachable (e.g. after boot)
    threading.Thread(target=input_loop, args=(client,), daemon=True).start()
    if IO_MODE == "input" and IO_LINES:
        threading.Thread(target=io_loop, args=(client,), daemon=True).start()
    client.loop_start()
    while True:                  # every 30 s re-sync outputs (switching from other apps)
        time.sleep(30)
        if client.is_connected() and OUTPUTS:
            publish_outputs(client)


if __name__ == "__main__":
    main()
