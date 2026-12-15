# Configuration

`chappe_dsp` requires no application environment settings to boot. Every DSP
worker is configured at start time through the `chappe_dsp` API.

## Build environment variables

| Variable | Effect |
|---|---|
| `SKIP_DSP_BUILD=1` | Skip compiling `priv/bin/chappe_dsp_port` (also respected via `SKIP_ENGINE_BUILD=1`). |
| `SPANDSP_PREFIX` | Optional prefix prepended to `PKG_CONFIG_PATH` when linking a custom `spandsp` installation (for example `freeswitch/spandsp` 3.x). |
| `DSP_WERROR=1` | Treat C compiler warnings as errors (also set by `ENGINE_WERROR=1`). |
| `DSP_SANITIZE` | Set to `address` (ASan + UBSan) or `undefined` (UBSan) to instrument `chappe_dsp_port`. |
| `DSP_EXTRA_CFLAGS` | Additional compiler flags passed to `c_src/build.sh`. |

## Worker options

- `owner`: process receiving `{Tag, WorkerPid, Event}` notifications (default `self()`).
- `tag`: message tag atom (default `chappe_dsp`).
- `rate`: incoming PCM sample rate `8000 | 16000 | 48000` (default `8000`; 16 kHz and 48 kHz frames are decimated to 8 kHz before SpanDSP).
- Fax options (`start_rxfax/2`, `start_txfax/2`): `transport => audio | t38`, `ecm => boolean()`, `max_rate => 2400..14400`, `ident => binary()`, `header => binary()`.
- V.18 options (`start_v18/1`): `calling => boolean()`, `mode => auto | v23 | edt | v21 | dtmf | baudot50 | baudot45 | bell103 | v18`.
