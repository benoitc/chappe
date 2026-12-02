# HD loss handling in the jitter buffer (phase 6c)

The margins of the runs that measure the jitter buffer's handling of loss:
a dry spell that turns out to be loss is counted, concealed and skipped
instead of played as silence and paid for with 20 ms of delay. You need
this directory to rerun or check those runs. The margins are in
[`margins.json`](margins.json), declared before any run.

The runs use the conditions runner of 2026-12-01
([`../2026-12-01-conditions/`](../2026-12-01-conditions/README.md)), set
up the same way, with this file's margins:

```sh
cd ../2026-12-01-conditions
export MARGINS=$PWD/../2026-12-03-plc/margins.json
export OLD_SHA=<main before the change> NEW_SHA=<main with it>
./run-host.sh loss
./run-host.sh jitter
./run-host.sh clean
```

- The gated question is the score `native`: the old build's native room
  (baseline) against the new build's (candidate), per direction.
- `gated` (native against FreeSWITCH, and the two-party calls old against
  new) gates as in 6b; `old` is reported.
- The results go to `../../QUALITY.md`.
