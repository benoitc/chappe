# HD qualification against FreeSWITCH, level on the median clip (phase 6e)

The margins of the runs that qualify the native 16 kHz room against the
stock FreeSWITCH 16 kHz room on main, under clean links, jitter, loss and
a load of 40 background rooms. You need this directory to rerun or check
those runs. The margins are in [`margins.json`](margins.json), declared
before any run under them.

They are the 6b margins with one change: the level against the baseline
is gated on the median over clips of the per-clip difference, not on the
worst pair, so a FreeSWITCH room whose level breaks up on a few clips
cannot fail it. That needs taq at `fe5a1cc` or later
(`level_vs_baseline_gate`).

The runs use the conditions runner of 2026-12-01
([`../2026-12-01-conditions/`](../2026-12-01-conditions/README.md)), set
up the same way, with this file's margins and main on both sides:

```sh
cd ../2026-12-01-conditions
export MARGINS=$PWD/../2026-12-04-level/margins.json
export OLD_SHA=<main> NEW_SHA=<main>
./run-host.sh clean
./run-host.sh jitter
./run-host.sh loss
LOAD_ROOMS=40 ./run-host.sh load
```

- The gated question is the score `gated`: the native room against the
  FreeSWITCH room, per direction, and the two-party calls.
- `native` compares main with itself (A/A) and is reported, as is `old`.
- The results go to `../../QUALITY.md`.
