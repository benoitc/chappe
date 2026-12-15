# Compliance catalogue

`requirements.tsv` lists the ITU-T telephony DSP rules `chappe_dsp` meets:
supervisory tones (ITU-T E.180 / ETSI ES 201 970), fax connect tones and Group 3
fax (ITU-T T.30), T.38 UDPTL framing and terminal termination (ITU-T T.38), and
legacy PSTN textphones (ITU-T V.18). See the shared
[compliance page](https://github.com/benoitc/chappe/blob/main/docs/contributing/compliance.md).

## What is specific here

- ids are `DSP-<n>`, stable; never renumber.
- `source` names the governing ITU-T or ETSI specification (`ITU-T T.30`,
  `ITU-T T.38`, `ITU-T V.18`, `ETSI ES 201 970`).
- `actor` is `dsp-worker` or `udptl`.
- Claims come from `chappe_dsp_tests` (EUnit on pure Erlang modules) and
  `chappe_dsp_SUITE` (Common Test driving real `priv/bin/chappe_dsp_port`
  against `libspandsp` and `libtiff`).
