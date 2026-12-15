# Design overview

`chappe_dsp` is a SIP-free leaf app
([ADR 0018](https://github.com/benoitc/chappe/blob/main/docs/decisions/0018-native-media-endpoints.md))
that isolates `libspandsp` and `libtiff` inside a per-session OS port process.

## Supervision tree

- `chappe_dsp_app` starts `chappe_dsp_sup` (`one_for_one`).
- `chappe_dsp_sup` supervises `chappe_dsp_worker_sup` (`simple_one_for_one`).
- `chappe_dsp_worker_sup` spawns temporary `chappe_dsp_worker` processes, one
  per active DSP session (tone detector, fax detector, V.18 textphone, or
  audio/T.38 softfax). Each worker monitors its owning process and closes its
  OS port when the owner exits.

## Modules

- `chappe_dsp`: public API facade for starting, feeding, querying, and stopping
  DSP workers.
- `chappe_dsp_tones`: built-in European (`fr`, `etsi`, `uk`) and North American
  (`us`) call-progress tone descriptors and custom spec validation.
- `chappe_dsp_udptl`: pure-Erlang ITU-T T.38 Annex A UDPTL (Basic Aligned PER)
  encoder, decoder, and redundancy recovery helper.
- `chappe_dsp_worker`: supervised `gen_server` owning one `chappe_dsp_port` OS
  port process and forwarding decoded DSP events to its owner.
- `chappe_dsp_proto`: binary command/event framing codec for `chappe_dsp_port`
  and 16/48 kHz to 8 kHz linear decimation.
- `c_src/chappe_dsp_port.c` and `c_src/chappe_dsp_compat.h`: bounded C17 port
  executable dynamically linked against `libspandsp` and `libtiff`.
