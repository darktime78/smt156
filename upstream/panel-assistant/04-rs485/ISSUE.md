<!--
Before posting: run the commands below on a PC with the panel on adb and replace each FILL: with the
output. Post it as a new issue (Feature request) — this one needs the maintainer's agreement before any
code: it adds a network service and needs the root helper.

  adb shell ls -lZ /dev/ttyS5 /dev/ttyS9
  adb shell getprop ro.build.display.id
  adb shell 'su -c id' 2>&1 | head -1        # only to say whether your panel has root
-->
**ZX-SMT156: expose the two RS485 ports to Home Assistant (proposal, before any code)**

Follow-up to #236 (relays). After the relays, the dry-contact inputs and the IR receiver, the last
interface of the ZX-SMT156 that Panel Assistant does not cover is RS485. I would like to agree on the
approach before writing anything, since it means a new network-facing service.

**Hardware.** The board has two RS485 terminals: RS-1 on `/dev/ttyS5` and RS-2 on `/dev/ttyS9` (vendor
"Smart Home Interface Call" document). On my panel:

```
FILL: ls -lZ /dev/ttyS5 /dev/ttyS9
```

Build `FILL: ro.build.display.id`, Android 13. The nodes belong to `system`, so the app UID cannot open
them; only the root helper can.

**What owners do with it.** Modbus RTU devices (energy meters, HVAC, relay boards), and sometimes a second
Zigbee/serial adapter. Home Assistant reaches such a bus over the network with its Modbus integration
(`type: rtuovertcp`) or with any `socket://host:port` serial URL.

**Proposal.**

1. Profile: `hardware.serial_ports` with reviewed entries only, like `relay_gpio_control` — for the
   ZX-SMT156 `[{label: RS-1, node: /dev/ttyS5}, {label: RS-2, node: /dev/ttyS9}]`, bound to the
   `zx-smt156-` build string, shipped profiles only.
2. Helper: one fixed command that opens a reviewed node, sets the line (baud from a fixed list, 8 data
   bits, parity none/even/odd, 1 or 2 stop bits) and relays bytes between it and one TCP client — a raw
   transparent bridge, no protocol parsing. One client per port; a new connection replaces the old one.
3. App: per port a setting, off by default: enabled, TCP port (default 8899 / 8900), line settings, and
   the address allowed to connect (default: the Home Assistant host this panel is paired with). Shown on
   the panel's settings page and as diagnostics entities (connected, bytes in/out).
4. Nothing runs and nothing listens until the owner enables a port, and never on a panel without the
   root helper.

**Open questions for you.**

- Is a raw TCP bridge acceptable at all, given it is unauthenticated by nature? Would you rather have it
  bound to the paired HA address only, or not offered in Hardened mode?
- Helper or app: is a long-lived relay in the helper fine, or should the helper only open the node and
  hand the descriptor to the app?
- Should this be generic (other panels with RS485 terminals) from the start, or ZX-SMT156 only first?

I can implement it and test it on my panel (FILL: root yes/no) once the shape is agreed. Until then I use
a bridge outside Panel Assistant.
