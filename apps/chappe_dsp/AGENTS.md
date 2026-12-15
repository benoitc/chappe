# chappe_dsp

Leaf app rules:
- Stay SIP-free and take no umbrella dependencies.
- Keep all `libspandsp` and `libtiff` calls inside `c_src/chappe_dsp_port.c`
  (an external OS port process), never inside the BEAM address space.
- Enforce strict bounds on every frame, tone table, PCM buffer, and path in C.
- Keep `c_src/chappe_dsp_compat.h` compatible with both `spandsp 0.0.6`
  (Debian/Ubuntu/Homebrew) and `freeswitch/spandsp 3.x`.
