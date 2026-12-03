# HD prefill shrink in 16 kHz rooms (phase 6d)

The margins of the runs that measure a 16 kHz leg giving back a frame of
prefill it no longer needs: once, for 10 s, every packet came at least a
frame before it was needed, the grown prefill shrinks by a frame. You need
this directory to rerun or check those runs. The margins are in
[`margins.json`](margins.json), declared before any code of the change.

The runs use the conditions runner of 2026-12-01
([`../2026-12-01-conditions/`](../2026-12-01-conditions/README.md)), set
up the same way, with this file's margins:

```sh
cd ../2026-12-01-conditions
export MARGINS=$PWD/../2026-12-03-shrink/margins.json
export OLD_SHA=<main before the change> NEW_SHA=<the change>
./run-host.sh loss
./run-host.sh jitter
```

- The gated question is the score `native`: the old build's native room
  (baseline) against the new build's (candidate), per direction.
- `gated` (native against FreeSWITCH, and the two-party calls old against
  new) runs as in 6b and is reported; so are each arm's median one-way
  delay and the mixer's `prefill_shrunk`.
- The results go to `../../QUALITY.md`.
