# HD under real network conditions (phase 6b)

This directory runs the HD A/B under five conditions on a dedicated Linux
host, then scores each run with taq on the same host. You need it to
measure the 16 kHz rooms (chappe_mix against FreeSWITCH) and the anchored
two-party calls (G.722 and PCMU) under seeded jitter, seeded burst loss,
a background load of rooms, and a ramp of rooms for an indicative
capacity. The margins are in [`margins.json`](margins.json), declared
before any run.

| File | What it does |
| --- | --- |
| `host-setup.sh` | sets the host up under `~/chappe-hd`, without sudo: OTP, rebar3, uv, taq and its venv, the ViSQOL image, the NISQA weights (on request), the lab images |
| `run-host.sh` | one condition: the four blocks, then taq, and taq's exit code |
| `margins.json` | the margins, in taq's manifest format; each run copies it to its `manifest.json` |
| `hook.sh` | the session hooks of `ab.sh`: CPU caps, background rooms |
| `capacity.sh` | the capacity ramp, run in place of the blocks |
| `condload.erl.txt` | the background rooms (the bench's sender groups and SIP caller) |
| `impair-check.sh` | checks that a seed gives the same packet pattern twice |
| `lib.sh`, `conditions.py` | what the scripts share: scoring, CPU samples, META files, pattern checks |
| `test_conditions.py` | unit tests of `conditions.py`, of the trial record, and of the scripts' exit codes with stand-in tools |

The trials reuse the runner of 2026-11-27: `../2026-11-27-ab-runner/`
(`run-runner.sh`, `trial.sh`, `trial.py`, `pad.py`, the clips) and
`../2026-11-26-ab-gate8/` (`ab.sh`, `block.sh`).

## Set up the host

You need Ubuntu 24.04 (x86_64 or arm64), about 8 dedicated cores and
16 GB, Docker Engine with compose and buildx, and Linux 6.6 or later
(netem's seed). Install the build packages once, with sudo, if they are
missing:

```sh
sudo apt-get install git curl python3 build-essential cmake pkg-config libssl-dev iproute2
```

Bring taq over as a git bundle, from the machine that has it:

```sh
git -C ~/Projects/telephony-audio-quality bundle create /tmp/taq.bundle phase6b-conditions
scp /tmp/taq.bundle HOST:
```

On the host, clone chappe, then run the setup. The weights are fetched
only when you ask, once:

```sh
git clone https://github.com/benoitc/chappe.git ~/chappe-hd/chappe
cd ~/chappe-hd/chappe/apps/chappe_mix/test/audit/quality/2026-12-01-conditions
TAQ_BUNDLE=~/taq.bundle FETCH_WEIGHTS=1 ./host-setup.sh
./impair-check.sh
```

`host-setup.sh` stops at the first check that fails and tells you what is
missing. Run it again after a fix: what is done is skipped. The last step
builds the lab images, one at a time; `run-host.sh` only checks them.

## Run a condition

Name the two builds (commits of this checkout), smoke first, then the full
run:

```sh
export OLD_SHA=<main before the change> NEW_SHA=<main with it>
./run-host.sh clean-smoke
./run-host.sh clean
./run-host.sh jitter
./run-host.sh loss
./run-host.sh capacity
LOAD_ROOMS=<half of the capacity> ./run-host.sh load
```

Each run writes `~/chappe-hd/runs/CONDITION-UTC/`: one directory per build
(`old/`, `new/`) with a directory per trial, the demo and hook logs per
session, `pcap/`, `run.log`, `scoring.versions` (taq's commit and the
ViSQOL image), and `score/`:

- `score/gated/`: the new build's rooms (native against FreeSWITCH) and
  the calls (new against old): its `out/summary.txt`, `out/results.json`
  and worst pairs, gated;
- `score/old/`: the old build's rooms, reported only;
- `score/native/`: the old build's native room (baseline) against the new
  build's, gated: what a change to the mixer moves. The old build's
  native trials are copied as baseline trials into `native-old/`
  (`conditions.py rearm`), so the originals stay as they were;
- `score/cap-N/`: capacity, one per count, with `capacity.tsv` and
  `capacity.txt` at the top.

The run's exit code is the worse of `gated` and `native`, taq's codes: 0 pass, 1 regression, 2 incomplete (a scorer
missing, the NISQA weights not fetched, too few clips, a block that ended
non-zero, a trial taq live-import refused, such as a two-party call whose
media did not go through rtpengine). Anything not measured makes the run
incomplete, unless a margin was missed; `run.log` names the blocks and
trials lost.

## How long it takes

| Run | Time |
| --- | --- |
| `host-setup.sh` | 30 to 60 min the first time (the ViSQOL and rtpengine builds), seconds after |
| a `-smoke` run | about 15 min, plus the builds of the two commits the first time |
| `clean`, `jitter`, `loss`, `load` | about 3 h 30: 4 blocks of 8 clips, 6 trials per clip, each after 30 s of quiet; then 10 min of scoring |
| `capacity` | about 13 min per count of rooms (12 probe trials and their score), until a count misses a margin |

## What each condition does

- **The paths.** Per clip and block: a FreeSWITCH trial (room 1004) then
  a native one (room 1003) in each direction (G.722 to Opus, Opus to
  G.722), then alice calls bob through the demo's anchored B2B, G.722 and
  PCMU. bob registers with the demo (`hd.sh -R`).
- **The impairment.** Alice, the talker, always runs behind a holder
  container on the demo's bridge network (`hd.sh -I`), with her SIP port
  published. `tc netem`, seeded, on the holder's `eth0` delays or drops
  only her RTP. The seed of a clip is `SEED` (20261201) plus the CRC of its
  id, so both arms get the same pattern. `jitter` is 40 ms +- 20 ms,
  uniform (packets may be reordered); `loss` is Gilbert-Elliott, 3 % in
  bursts of 3.3 packets on average.
- **The caps.** rtpengine 2 CPUs, fs1 and fs2 2 each (`docker update` on
  the running containers, the same for both builds), each phone 0.5
  (`HD_CPUS`), the BEAM `+S 4` under `nice 10`.
- **The load gate.** Before every trial, the 1 min load average stays at
  most `MAX_LOAD` for 30 s: 4.0, or the host's CPU count under `load` and
  `capacity`.
- **Load.** `LOAD_ROOMS` background rooms, half native, half FreeSWITCH,
  4 callers each (PCMU, a tone), through every block.
- **Capacity.** In one session of the new build, rooms are added 4 at a
  time; at each count the probe rooms take 6 clips per arm and taq scores
  them. It stops at the first count that misses a margin and reports
  rooms per core of the caps (10 cores) and per core used, marked
  indicative. A ramp that stops otherwise (a count taq cannot score,
  probe trials that fail, background rooms that do not come up) exits 2
  and `capacity.txt` gives no capacity figure.

## Notes

- `load` and `capacity` widen rtpengine's RTP ports to 31000-32999
  (`RTPE_PORT_MIN`, `RTPE_PORT_MAX`; the demo's 31000-31100 hold about 25
  anchored calls). Both builds must read them from
  `demo/sbc/docker-compose.yml`, and docker's userland proxy must be off
  (`"userland-proxy": false` in `/etc/docker/daemon.json`): with it on,
  2000 ports start 4000 proxy processes, about 8 GB. Publishing the range
  still takes about 3 min per demo session. The traces keep to ports
  31000-31100.
- CI's chappe_mix interop job runs `test_conditions.py` and
  `impair-check.sh` on every pull request; the conditions themselves run
  only on the lab host.
- `MARGINS` names the margins file a run is scored with, by default this
  directory's `margins.json`; a later campaign declares its own (for
  example [`../2026-12-03-plc/`](../2026-12-03-plc/README.md)).
- `DEMO_IP` is this host's address (the default route's source): the
  demo binds it and its lab advertises it, so that alice on the bridge
  network reaches the demo. Set it when the host has several.
- The start times of the delay measure are each phone's first media update
  in its pjsua log, on the host's one clock. They are good to a frame;
  the margin compares the arms, which cancels that.
- A missed margin is recorded as missed. A run is not repeated until it
  passes.
