# Changelog

All notable changes to chappe_dsp, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Fixed

- `chappe_dsp_worker` now enforces configurable `max_pending` (default 64)
  for synchronous `tx_pcm`/`v18_send` calls, admission-checks real-time
  `rx_pcm`/`t38_rx`/`t38_tick` casts against `max_mailbox` (default 512)
  returning `{error, overloaded}`, rejects oversized payloads at the
  caller edge, uses non-blocking `port_command` (`nosuspend`), and reclaims
  abandoned or port-exit pending entries.

### New

- Initial DSP leaf app wrapping `libspandsp` and `libtiff` in an isolated
  per-session C port (`priv/bin/chappe_dsp_port`):
  - Fax connect tone detection (CNG 1100 Hz, CED 2100 Hz, V.21 preamble,
    calling tone 1300 Hz, or combined `any`).
  - Supervisory call-progress tone detection (`super_tone_rx`) with built-in
    European (`fr`, `etsi`, `uk`) and North American (`us`) cadence profiles
    and custom descriptors.
  - ITU-T V.18 textphone RX/TX (`auto`, `v23` Minitel/Videotex, `edt`,
    `v21`, `dtmf`, `baudot50`, `baudot45`, `bell103`, `v18`).
  - Group 3 G.711 audio softfax (`rxfax` and `txfax` over PCM/TIFF) and
    ITU-T T.38 terminal softfax (`rxfax` and `txfax` over IFP/UDPTL).
  - Pure-Erlang ITU-T T.38 Annex A UDPTL PER codec (`chappe_dsp_udptl`).
