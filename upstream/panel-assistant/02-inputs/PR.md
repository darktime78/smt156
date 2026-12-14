ZX-SMT156: report the IO-1/IO-2 dry-contact inputs as binary sensors

Follows #236 / the relay pull request (FILL: #number). As agreed there, the IO-1/IO-2 dry contacts come as their own pull request.

**Problem.** The ZX-SMT156 has two dry-contact inputs, IO-1 and IO-2, on GPIO 0 and GPIO 1 of the same vendor `/dev/gpio_control` ioctl that switches its relays. Panel Assistant does not read them, so a door contact or a push button wired to the panel is invisible to Home Assistant.

**Change.**

- Profile field `hardware.input_gpio_control` (input 1 first), parsed, written back and documented next to `relay_gpio_control`. Like the relays: reviewed mappings only (`GpioControlRelays.REVIEWED_INPUT_GPIOS`, ZX-SMT156 `[0, 1]`), shipped profiles only, honoured only on the board whose live build string names it (`zx-smt156-`), and a GPIO cannot be both a relay and an input. It uses the existing `relay.gpio-control` driver, since it is the same ioctl.
- `RelayController.inputCount()` / `inputRead(n)`: read only, never written; offered only once the node is usable and both lines read a level (fail closed, as for the gpio_control relays).
- `PanelStateCore`: channels `input1`, `input2` (capability-gated like `relay<N>`), and a sampler thread, started only on a board with reviewed inputs, that reads the lines every 200 ms and reconciles a channel when its level changes (the ioctl has no notification). It stops with the state core.
- Channel catalogue: family `input` → `binary_sensor`, translation key `input`, unique suffix `input<N>`. Not commandable.
- `zx-smt156.yaml` 3.3.0: `input_gpio_control: [0, 1]`; limitation text updated.
- Tests: `ZxSmt156InputTest` (two inputs on GPIO 0/1 on the SMT156 build string, none and no reads on other rk3566_t builds, fail-closed until both lines read, mapping bound to its board, altered and imported mappings rejected, YAML round trip); catalogue and fixture tests cover the `input` family; the runtime rig registers two inputs; the profile hash pin is updated.

**Home Assistant side.** The integration only creates entities for catalogue channels, so until it knows the `input` family these channels are reported as unknown and ignored (no error). The integration change (catalogue entry, names in every language) is ready as a separate pull request against panel-assistant/ha-integration once this one is merged, since its test fixture vendors this repository's producer fixture. I added `input1` to `android_producer_v1.json` by hand in the recorder's format; please re-stamp `sourceRevision` the way you do for producer changes.

**Testing.**

- `./gradlew :app:testDebugUnitTest`: FILL
- `./gradlew :app:lintDebug`: FILL
- On the panel — ZX-SMT156, build `FILL`, Android 13, debug build of this branch: FILL (e.g. "both inputs follow a contact closed/open within a fraction of a second in Panel Assistant's state API; level when open: FILL")
- Polarity: the channel reports the line level as read (on = high). With nothing connected IO-1/IO-2 read FILL.

**Not verified.** FILL — or delete this line.
