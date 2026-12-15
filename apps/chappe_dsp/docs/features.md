# Features

- **Isolated per-session C port:** each active DSP session owns one
  `priv/bin/chappe_dsp_port` OS process speaking `{packet, 4}` binary frames
  over `stdin`/`stdout`, isolating `libspandsp` and `libtiff` from the BEAM.
- **Fax connect tone detection:** CNG (1100 Hz), CED (2100 Hz), V.21 HDLC
  preamble, calling tone (1300 Hz), or combined `any`.
- **Supervisory call-progress tone detection:** `super_tone_rx` with built-in
  European (`fr`, `etsi`, `uk`) and North American (`us`) cadence profiles and
  custom multi-segment descriptors.
- **ITU-T V.18 textphones:** bidirectional audio modem RX/TX for auto probing,
  French V.23/Minitel (`v23`), European EDT (`edt`), Nordic V.21 (`v21`), EU
  DTMF text (`dtmf`), UK 50-baud Baudot (`baudot50`), US/CA 45.45-baud Baudot
  (`baudot45`), Bell 103 (`bell103`), and V.18 (`v18`).
- **Softfax (`rxfax` and `txfax`):** Group 3 G.711 audio fax and ITU-T T.38
  terminal fax with T.4/T.6/ECM and multi-page TIFF files, plus pure-Erlang
  ITU-T T.38 Annex A UDPTL PER encoding/decoding (`chappe_dsp_udptl`).
- **Wideband input support:** accepts 8 kHz, 16 kHz, or 48 kHz signed 16-bit LE
  PCM frames and decimates cleanly to SpanDSP's native 8 kHz clock.
