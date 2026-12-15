# chappe_dsp

SIP-free telephony DSP leaf app for Erlang/OTP 29 wrapping `libspandsp` and
`libtiff` in an isolated per-session C port (`priv/bin/chappe_dsp_port`).

## What it provides

- **Fax connect tones:** CNG (1100 Hz), CED (2100 Hz), V.21 preamble, calling
  tone (1300 Hz), or combined `any` detection on 8/16/48 kHz signed 16-bit LE
  PCM.
- **Supervisory call-progress tones:** `super_tone_rx` with built-in European
  (`fr` French ARCEP 440 Hz, `etsi` 425 Hz, `uk` BT SIN 350) and North American
  (`us` NANP) cadence profiles plus custom descriptors.
- **ITU-T V.18 textphones:** bidirectional audio modem RX/TX supporting auto
  probing, French V.23/Minitel (`v23`), European EDT (`edt`), Nordic V.21
  (`v21`), EU DTMF text (`dtmf`), UK 50-baud Baudot (`baudot50`), US/CA
  45.45-baud Baudot (`baudot45`), Bell 103 (`bell103`), and V.18 (`v18`).
- **Softfax (`rxfax` / `txfax`):** Group 3 audio fax (V.27ter/V.29/V.17, T.4/T.6
  and ECM, reading/writing multi-page TIFF) and ITU-T T.38 terminal fax
  together with a pure-Erlang T.38 Annex A UDPTL PER codec (`chappe_dsp_udptl`).

## System requirements

`chappe_dsp` dynamically links `libspandsp` (LGPL-2.1) and `libtiff`:

- Debian/Ubuntu: `sudo apt-get install libspandsp-dev libtiff-dev`
- macOS: `brew install spandsp libtiff`

Set `SKIP_DSP_BUILD=1` (or `SKIP_ENGINE_BUILD=1`) to skip building the C port
during pure-Erlang static checks.

## Docs

- [Configuration](docs/configuration.md)
- [Features](docs/features.md)
- [Design overview](docs/design/overview.md)
- [Compliance matrix](docs/compliance.md)
