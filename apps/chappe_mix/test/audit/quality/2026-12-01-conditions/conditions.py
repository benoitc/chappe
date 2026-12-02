#!/usr/bin/env python3
"""The small steps of run-host.sh, capacity.sh and impair-check.sh.

  conditions.py manifest SRC DEST --id ID --clips FILE --prepared DIR
                [--min-clips N] [--note TEXT]
      DEST: the manifest SRC (margins.json) declares, with its id, the
      clip list FILE and the prepared clips DIR (absolute), no trials.
      --min-clips (a smoke run of one clip) changes that margin and says
      so in the margins' note.
  conditions.py meta DEST --kind fs|native|call --host NAME --clock TEXT
                --fs-image I --fs-digest D --fs-version V
                --rtpe-image I --rtpe-digest D --rtpe-version V [--rate R]
      DEST: the META file of taq live-import for one arm: the system, the
      images, rtpengine and the internal leg of the path (FreeSWITCH's
      conference, the rtpengine to chappe_mix leg, or none on a call).
  conditions.py lost RUN_DIR REP PLAN CLIP...
      prints each trial of a block (PLAN, ARM:DIR space separated, for
      each CLIP, at REP) that RUN_DIR does not hold as a clean trial, and
      why: not run, did not finish, or failed (its live log ends with
      trial.json written, rc=N, N not 0).
  conditions.py worst CODE...
      prints the verdict of several taq exit codes, as taq combines its
      own: 1 (regression) wins, then 2 (incomplete; also any other code),
      else 0.
  conditions.py udp-send HOST PORT SPORT COUNT INTERVAL_MS
      sends COUNT datagrams from SPORT, one every INTERVAL_MS, each its
      number and its send time.
  conditions.py udp-recv PORT COUNT OUT [IDLE_S]
      writes to OUT, per datagram received on PORT, its number and its
      delay in ms (receive minus send time: both ends on one host clock),
      until COUNT arrive or none for IDLE_S (5) s.
  conditions.py same-pattern A B [--tolerance-ms MS]
      compares two udp-recv files: the same datagrams lost, the same
      arrival order, and each delay within MS (3) of the other run's.
      Exits 0 when the patterns are the same, 1 when not.
"""

import argparse
import json
import re
import shutil
import socket
import struct
import sys
import time
from pathlib import Path

PACKET = struct.Struct("!Id")


def manifest(a):
    doc = json.loads(Path(a.src).read_text())
    doc["manifest_id"] = a.id
    doc["clips"] = {"set": "vctk-0.92", "file": str(Path(a.clips).resolve()),
                    "prepared_dir": str(Path(a.prepared).resolve())}
    doc["trials"] = []
    margins = doc["margins"]
    notes = []
    if a.min_clips is not None:
        margins["default"]["min_clips"] = a.min_clips
        notes.append(f"min_clips set to {a.min_clips} for this run only "
                     "(a smoke run: one block, one clip)")
    if a.note:
        notes.append(a.note)
    if notes:
        margins["note"] = margins.get("note", "") + " This run: " + "; ".join(notes) + "."
    Path(a.dest).write_text(json.dumps(doc, indent=2) + "\n")
    return 0


INTERNAL = {
    "fs": "freeswitch-conference",
    "native": "rtpengine-chappe_mix",
}


def meta(a):
    fs = {"name": "freeswitch", "image": a.fs_image, "digest": a.fs_digest,
          "version": a.fs_version if a.kind == "fs" else f"{a.fs_version} (not on this path)"}
    doc = {
        "system": {"name": "chappe", "revision": "unknown"},
        "images": [fs],
        "rtpengine": {"name": "rtpengine", "version": a.rtpe_version,
                      "image": a.rtpe_image, "digest": a.rtpe_digest},
        "internal_legs": [],
        "host": {"name": a.host, "clock_source": a.clock},
    }
    if a.kind in INTERNAL:
        doc["internal_legs"].append(
            {"name": INTERNAL[a.kind],
             "codec": {"name": "L16", "clock_rate": a.rate, "channels": 1, "ptime": 20},
             "processing_rate": a.rate})
    Path(a.dest).write_text(json.dumps(doc, indent=2) + "\n")
    return 0


WRITTEN = re.compile(r" trial\.json written, rc=(\d+)$")


def lost(run_dir, rep, plan, clips):
    """[(trial id, why)] of the trials of a block that are not clean, in
    the block's order (trial.sh's ids and live logs)."""
    out = []
    for clip in clips:
        for p in plan.split():
            arm, d = p.split(":", 1)
            tid = f"{arm[0]}{rep}-{d}-{clip}"
            log = Path(run_dir) / f"{tid}.live.log"
            if not log.is_file():
                out.append((tid, "not run"))
                continue
            rcs = [m.group(1) for m in map(WRITTEN.search, log.read_text().splitlines()) if m]
            if not rcs or not (Path(run_dir) / tid / "trial.json").is_file():
                out.append((tid, f"did not finish (see {log.name})"))
            elif rcs[-1] != "0":
                out.append((tid, f"failed, rc={rcs[-1]} (see {log.name})"))
    return out


def worst(codes):
    """taq's own rule: a regression wins over incomplete."""
    codes = [int(c) for c in codes]
    if 1 in codes:
        return 1
    if any(c != 0 for c in codes):
        return 2
    return 0


def udp_send(a):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", a.sport))
    step = a.interval_ms / 1000
    t0 = time.monotonic()
    for i in range(a.count):
        # paced on the schedule, not on the last send, so that a late
        # wake-up does not shift every later packet
        delay = t0 + i * step - time.monotonic()
        if delay > 0:
            time.sleep(delay)
        s.sendto(PACKET.pack(i, time.time()), (a.host, a.port))
    return 0


def udp_recv(a):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("0.0.0.0", a.port))
    s.settimeout(a.idle)
    lines = []
    try:
        while len(lines) < a.count:
            data, _ = s.recvfrom(64)
            now = time.time()
            n, sent = PACKET.unpack(data[:PACKET.size])
            lines.append(f"{n} {1000 * (now - sent):.3f}")
    except socket.timeout:
        pass
    Path(a.out).write_text("".join(line + "\n" for line in lines))
    return 0


def read_pattern(path):
    """[(number, delay_ms)] in arrival order."""
    out = []
    for line in Path(path).read_text().splitlines():
        n, d = line.split()
        out.append((int(n), float(d)))
    return out


def compare_patterns(a, b, tolerance_ms):
    """A list of the differences between two received patterns (empty when
    they are the same), and a summary of the first."""
    diffs = []
    na, nb = [n for n, _ in a], [n for n, _ in b]
    lost_a = set(range(max(na + nb, default=-1) + 1)) - set(na)
    lost_b = set(range(max(na + nb, default=-1) + 1)) - set(nb)
    if lost_a != lost_b:
        diffs.append(f"lost: {sorted(lost_a ^ lost_b)[:10]} differ")
    if na != nb and lost_a == lost_b:
        first = next(i for i, (x, y) in enumerate(zip(na, nb)) if x != y)
        diffs.append(f"arrival order differs from position {first}")
    db = dict(b)
    worst_ms = max((abs(d - db[n]) for n, d in a if n in db), default=0.0)
    if worst_ms > tolerance_ms:
        diffs.append(f"delays differ by up to {worst_ms:.1f} ms (tolerance {tolerance_ms} ms)")
    late = sum(1 for i in range(1, len(na)) if na[i] < max(na[:i]))
    delays = sorted(d for _, d in a)
    summary = (f"{len(na)} received, {len(lost_a)} lost, {late} out of order, delay "
               f"min {delays[0]:.1f} median {delays[len(delays) // 2]:.1f} "
               f"max {delays[-1]:.1f} ms; runs differ by at most {worst_ms:.1f} ms"
               if delays else "nothing received")
    return diffs, summary


def same_pattern(a):
    diffs, summary = compare_patterns(read_pattern(a.a), read_pattern(a.b), a.tolerance_ms)
    print(summary)
    for d in diffs:
        print(f"not the same: {d}")
    return 1 if diffs else 0


def rearm(dirs, into, arm):
    """Copies of trial directories under INTO for another arm: trial.json
    takes ARM and, with it, the arm's prefix (b for the baseline, c for
    the candidate) in place of the first letter of the id and of the
    directory's name, so the copies pair with other trials of their clips
    without sharing an id. The recordings (*.wav) are links; every other
    file is copied, because taq live-import writes run.json, live.json and
    the rest in the directory. A directory without trial.json is left out.
    Returns the copies."""
    into = Path(into)
    into.mkdir(parents=True, exist_ok=True)
    made = []
    for src in map(Path, dirs):
        if not (src / "trial.json").is_file():
            continue
        t = json.loads((src / "trial.json").read_text())
        name = ("b" if arm == "baseline" else "c") + src.name[1:]
        dst = into / name
        if dst.exists():
            shutil.rmtree(dst)
        dst.mkdir()
        for f in src.iterdir():
            if f.name == "trial.json" or not f.is_file():
                continue
            if f.suffix == ".wav":
                (dst / f.name).symlink_to(f.resolve())
            else:
                shutil.copy2(f, dst / f.name)
        t["id"], t["arm"] = name, arm
        (dst / "trial.json").write_text(json.dumps(t, indent=2) + "\n")
        made.append(dst)
    return made


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("manifest")
    p.add_argument("src")
    p.add_argument("dest")
    p.add_argument("--id", required=True)
    p.add_argument("--clips", required=True)
    p.add_argument("--prepared", required=True)
    p.add_argument("--min-clips", type=int)
    p.add_argument("--note")
    p.set_defaults(fn=manifest)
    p = sub.add_parser("meta")
    p.add_argument("dest")
    p.add_argument("--kind", required=True, choices=["fs", "native", "call"])
    p.add_argument("--host", required=True)
    p.add_argument("--clock", required=True)
    for k in ("fs-image", "fs-digest", "fs-version", "rtpe-image", "rtpe-digest",
              "rtpe-version"):
        p.add_argument(f"--{k}", required=True)
    p.add_argument("--rate", type=int, default=16000)
    p.set_defaults(fn=meta)
    p = sub.add_parser("lost")
    p.add_argument("run_dir")
    p.add_argument("rep", type=int)
    p.add_argument("plan")
    p.add_argument("clips", nargs="+")
    p.set_defaults(fn=lambda a: print("".join(f"{t}: {w}\n" for t, w in
                                              lost(a.run_dir, a.rep, a.plan, a.clips)),
                                      end="") or 0)
    p = sub.add_parser("rearm")
    p.add_argument("dirs", nargs="+")
    p.add_argument("--into", required=True)
    p.add_argument("--arm", default="baseline", choices=["baseline", "candidate"])
    p.set_defaults(fn=lambda a: print(len(rearm(a.dirs, a.into, a.arm))) or 0)
    p = sub.add_parser("worst")
    p.add_argument("codes", nargs="+")
    p.set_defaults(fn=lambda a: print(worst(a.codes)) or 0)
    p = sub.add_parser("udp-send")
    p.add_argument("host")
    for k in ("port", "sport", "count"):
        p.add_argument(k, type=int)
    p.add_argument("interval_ms", type=float)
    p.set_defaults(fn=udp_send)
    p = sub.add_parser("udp-recv")
    p.add_argument("port", type=int)
    p.add_argument("count", type=int)
    p.add_argument("out")
    p.add_argument("idle", type=float, nargs="?", default=5.0)
    p.set_defaults(fn=udp_recv)
    p = sub.add_parser("same-pattern")
    p.add_argument("a")
    p.add_argument("b")
    p.add_argument("--tolerance-ms", type=float, default=3.0)
    p.set_defaults(fn=same_pattern)
    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
