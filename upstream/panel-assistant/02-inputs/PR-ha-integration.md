Catalogue: the `input` family (dry-contact inputs, binary sensors)

Panel Assistant for Android describes dry-contact inputs as the numbered family `input<N>` on the `binary_sensor` platform since panel-assistant/android#FILL (ZX-SMT156 IO-1/IO-2). This adds the family to the transport catalogue so those channels become entities.

**Change.**

- `panel_assistant_transport_v1.json`: family `input`, platform `binary_sensor`, translation key `input`, unique suffix `input{index}`, no attributes.
- `strings.json` and every translation: `binary_sensor.input` named "Input {index}" (cs, de, es, fr, it, nl, pl, pt-BR, uk, zh-Hans translated), with the same `unknown_reason` states as the other binary sensors.
- `tests/fixtures/android_producer_v1.json`: the producer fixture from panel-assistant/android at FILL (it describes `input1`), with the revision and hash pins in `test_transport_contract.py` updated.

**Testing.** `python -m pytest tests/test_transport_contract.py`: FILL. Full suite: FILL.
