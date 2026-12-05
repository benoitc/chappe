# HD Opus rate toward a 16 kHz room's Opus callers (phase 6f)

The margins of the runs that measure rtpengine asked for 48 kbit/s of Opus
toward the Opus callers of a 16 kHz room, where it used its own default of
about 12 to 16 kbit/s. You need this directory to rerun or check those
runs. The margins are in [`margins.json`](margins.json), declared before
any code of the change.

The runs use the conditions runner of 2026-12-01
([`../2026-12-01-conditions/`](../2026-12-01-conditions/README.md)), set
up the same way, with this file's margins:

```sh
cd ../2026-12-01-conditions
export MARGINS=$PWD/../2026-12-04-opus-rate/margins.json
export OLD_SHA=<main before the change> NEW_SHA=<the change>
./run-host.sh clean
./run-host.sh loss
LOAD_ROOMS=40 ./run-host.sh load
```

- The gated question is the score `native`: the old build's native room
  (baseline) against the new build's (candidate), per direction. The
  change merges only if it passes.
- `gated` (the native room against FreeSWITCH, and the calls old against
  new) is the qualification against FreeSWITCH, recorded either way.
- The margins are those of `../2026-12-04-level/`: the 6b values, the
  level gated on the median clip (taq `fe5a1cc` or later).
- The results go to `../../QUALITY.md`.
