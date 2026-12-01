#!/usr/bin/env python3
"""trial.sh's last step: write OUT/trial.json and check the trial.

Reads what trial.sh recorded per participant in STATE (<name>.start and
<name>.end, epochs; <name>.rc; <name>.cmd; <name>.timeout when it was
killed) and the trial's facts from the environment (T_*, set by
trial.sh). Writes OUT/trial.json (schema chappe-hd-trial/1, which taq
live-import reads and checks against taq's schema/trial.schema.json) and
prints one line per problem: a call that exited non-zero or timed out, a
recording missing or empty, a pjsua log missing or without a 200 OK to
the INVITE carrying SDP, no pjsua image id or no chappe SHA.

With T_CONDITIONS=1 the record carries the conditions of the call as taq
live-import reads them: path (T_PATHNAME), impairment {profile, seed}
(T_PROFILE, clean when empty; T_SEED, null on a clean link), load {rooms}
(T_LOAD_ROOMS), the condition id T_CONDITION, and tx_start_epoch and
rx_start_epoch: the first media update in the talker's pjsua log (where
its player starts the clip, hd.sh --auto-play) and in the listener's
(where its recording starts, --auto-rec), read on this host's clock. A
log without one is a problem. With T_ANCHOR_LOG (the demo's log), the
talker's INVITE must show there as a call up with its media anchored:
the record says so in anchored (true or false), which taq live-import
needs on a two-party call.

Usage: trial.py OUT STATE
Exits 0 for a clean trial, 1 when there is a problem.
"""

import datetime as dt
import json
import math
import os
import platform
import re
import subprocess
import sys
import wave
from pathlib import Path

MSG_START = re.compile(r"\b(TX|RX) \d+ bytes (Request|Response) msg (\S+)")
STAMP = re.compile(r"^(\d{2}):(\d{2}):(\d{2})\.(\d{3}) ")
MEDIA_UP = "Audio updated, stream #0"
CLOCKSOURCE = "/sys/devices/system/clocksource/clocksource0/current_clocksource"


def env(name):
    v = os.environ.get(name)
    if v is None:
        raise SystemExit(f"trial.py: {name} not set")
    return v


def iso(epoch):
    t = dt.datetime.fromtimestamp(int(epoch), dt.timezone.utc)
    return t.isoformat().replace("+00:00", "Z")


def read(state, name, kind):
    p = state / f"{name}.{kind}"
    return p.read_text().strip() if p.is_file() else None


def answered_with_sdp(log):
    """True when the log holds a 200 response to an INVITE with SDP."""
    for _, kind, what, text in sip_messages(log):
        _, _, body = text.partition("\n\n")
        if kind == "Response" and what.startswith("200/INVITE") and "v=0" in body:
            return True
    return False


def sip_messages(log):
    """(direction, kind, what, text) of each SIP message of a pjsua log."""
    out, cur = [], None
    for line in log.splitlines():
        if cur is None:
            m = MSG_START.search(line)
            if m:
                cur = (m.group(1), m.group(2), m.group(3), [])
            continue
        if line.strip() == "--end msg--":
            out.append((cur[0], cur[1], cur[2], "\n".join(cur[3]).replace("\r", "")))
            cur = None
            continue
        cur[3].append(line)
    return out


def invite_call_id(log):
    """The Call-ID of the first INVITE the log's pjsua sent, or None."""
    for direction, kind, what, text in sip_messages(log):
        if direction == "TX" and kind == "Request" and what.split("/")[0] == "INVITE":
            m = re.search(r"^(?:Call-ID|i):\s*(\S+)", text, re.M | re.I)
            if m:
                return m.group(1)
    return None


def anchored(demo_log, call_id):
    """True when the demo logged the call up with its media anchored."""
    return any(f"call {call_id} " in line and "up, media anchor" in line
               for line in demo_log.splitlines())


def first_stamp(log, what=MEDIA_UP):
    """(h, m, s, ms) of the first line of a pjsua log that holds what."""
    for line in log.splitlines():
        if what in line:
            m = STAMP.match(line)
            if m:
                return tuple(int(x) for x in m.groups())
    return None


def utc_offset(epoch):
    t = dt.datetime.fromtimestamp(epoch, dt.timezone.utc).astimezone()
    return int(t.utcoffset().total_seconds())


def stamp_epoch(hms, start, end, offsets=None):
    """The epoch of a pjsua time of day hms, (h, m, s, ms), on the day that
    puts it between start - 60 and end + 60 s (the call's own epochs).
    The container's clock is the host's; its log is in UTC unless the
    image sets a zone, so the host's offset is tried too. None when no
    day and offset fit."""
    h, m, s, ms = hms
    tod = h * 3600 + m * 60 + s + ms / 1000
    if offsets is None:
        offsets = sorted({0, utc_offset(start)})
    best = None
    for off in offsets:
        day0 = math.floor((start + off) / 86400) * 86400
        for day in (day0 - 86400, day0, day0 + 86400):
            e = day + tod - off
            if start - 60 <= e <= end + 60 and (best is None or abs(e - start) < abs(best - start)):
                best = e
    return None if best is None else round(best, 3)


def recorded(path):
    try:
        with wave.open(str(path), "rb") as w:
            return w.getnframes() > 0
    except (OSError, EOFError, wave.Error):
        return False


def cpu_model():
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    try:
        r = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"],
                           capture_output=True, text=True, check=False)
        return r.stdout.strip() or None
    except OSError:
        return None


def nproc():
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        return os.cpu_count()


def host():
    n = nproc()
    image_os = os.environ.get("ImageOS")
    if image_os:
        name = f"GitHub-hosted runner {image_os} {os.environ.get('ImageVersion', '')}"
    else:
        name = platform.node()
    parts = [name.strip()]
    cpu = cpu_model()
    if cpu:
        parts.append(cpu)
    parts.append(f"{n} cpus")
    clock = "pjsua --null-audio, system clock"
    try:
        cs = Path(CLOCKSOURCE).read_text().strip()
        clock += f", kernel clocksource {cs}"
    except OSError:
        pass
    return {"name": ", ".join(parts), "clock_source": clock,
            "kernel": platform.release(), "nproc": n}


def pjsua_version(dockerfile):
    try:
        m = re.search(r"^ARG PJPROJECT_TAG=(\S+)", Path(dockerfile).read_text(), re.M)
        return m.group(1) if m else "unknown"
    except OSError:
        return "unknown"


def conditions(doc, out, parts):
    """Put the conditions of the call in doc, as taq reads them; return
    the problems."""
    problems = []
    profile = os.environ.get("T_PROFILE") or "clean"
    seed = os.environ.get("T_SEED") or None
    doc["condition_id"] = env("T_CONDITION")
    doc["path_detail"] = doc["path"]
    doc["path"] = env("T_PATHNAME")
    doc["load"] = {"rooms": int(env("T_LOAD_ROOMS"))}
    doc["impairment"] = {"profile": profile,
                         "seed": None if profile == "clean" or seed is None else int(seed)}
    del doc["seed"]
    epochs = {}
    for p in parts:
        lp = out / f"{p['name']}.pjsua.log"
        hms = first_stamp(lp.read_text(errors="replace")) if lp.is_file() else None
        e = None
        if hms and p["start_epoch"] and p["end_epoch"]:
            e = stamp_epoch(hms, p["start_epoch"], p["end_epoch"])
        if e is None:
            problems.append(f"{p['name']}: no media start ({MEDIA_UP}) in its pjsua log "
                            "within the call")
        epochs[p["role"]] = e
    if epochs.get("talker") and epochs.get("listener"):
        doc["tx_start_epoch"] = epochs["talker"]
        doc["rx_start_epoch"] = epochs["listener"]
    anchor_log = os.environ.get("T_ANCHOR_LOG")
    if anchor_log:
        talker = next(p for p in parts if p["role"] == "talker")
        lp = out / f"{talker['name']}.pjsua.log"
        cid = invite_call_id(lp.read_text(errors="replace")) if lp.is_file() else None
        try:
            demo = Path(anchor_log).read_text(errors="replace")
        except OSError:
            demo = ""
        doc["anchored"] = cid is not None and anchored(demo, cid)
        if not doc["anchored"]:
            problems.append(f"{talker['name']}: the demo log does not show the call "
                            f"{cid} up with its media anchored")
    return problems


def main(argv):
    if len(argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    out, state = Path(argv[0]), Path(argv[1])
    clip_id = env("T_CLIP")
    padded = json.loads(Path(env("T_PADDED")).read_text())
    clip = padded["clips"][clip_id]
    problems = []
    parts = []
    for spec in env("T_PARTS").split(","):
        name, role, codec, rate, sip, rtp, dur = spec.split()
        start, end = read(state, name, "start"), read(state, name, "end")
        rc = read(state, name, "rc")
        timed_out = (state / f"{name}.timeout").is_file()
        p = {"name": name, "role": role, "codec": codec, "clock_rate": int(rate),
             "ptime": 20, "sip_port": int(sip), "rtp_port": int(rtp),
             "duration": int(dur),
             "start_epoch": round(float(start), 6) if start else None,
             "end_epoch": round(float(end), 6) if end else None,
             "rc": int(rc) if rc is not None else None, "timed_out": timed_out,
             "cmd": read(state, name, "cmd") or ""}
        parts.append(p)
        if timed_out:
            problems.append(f"{name}: still running 30 s after its expected end; "
                            "container killed")
        if p["rc"] != 0:
            problems.append(f"{name}: hd.sh exited {p['rc']} (see {name}.out "
                            f"and {name}.pjsua.log)")
        lp = out / f"{name}.pjsua.log"
        if not lp.is_file():
            problems.append(f"{name}: no pjsua log")
        elif not answered_with_sdp(lp.read_text(errors="replace")):
            problems.append(f"{name}: no 200 OK with SDP in the log "
                            "(call not answered?)")
        if not recorded(out / f"{name}.rx.wav"):
            problems.append(f"{name}: recording missing or empty")
    # what taq live-import needs to trust the trial (trial.schema.json)
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", env("T_UA_DIGEST")):
        problems.append(f"pjsua image {env('T_UA_IMAGE')}: no image id")
    if not re.fullmatch(r"[0-9a-f]{7,40}", env("T_CHAPPE")):
        problems.append("the chappe SHA of CHAPPE_DIR could not be read")
    if any(p["start_epoch"] is None or p["end_epoch"] is None for p in parts):
        problems.append("a call has no start or end time")
    starts = [p["start_epoch"] for p in parts if p["start_epoch"] is not None]
    ends = [p["end_epoch"] for p in parts if p["end_epoch"] is not None]
    doc = {
        "schema": "chappe-hd-trial/1",
        "id": env("T_ID"),
        "arm": env("T_ARM"),
        "rep": int(env("T_REP")),
        "condition_id": f"hd-room/{env('T_DIR')}/idle/clean",
        "path": env("T_PATH"),
        "load": "idle",
        "impairment": "clean",
        "seed": 0,
        "target": env("T_TARGET"),
        "clip": {"id": clip_id, "sha256": clip["sha256"],
                 "pad_s": padded["pad_s"], "play_s": clip["play_s"]},
        "started": iso(min(starts)) if starts else None,
        "ended": iso(max(ends)) if ends else None,
        "participants": parts,
        "ua": {"name": "pjsua", "version": pjsua_version(env("T_DOCKERFILE")),
               "image": env("T_UA_IMAGE"), "digest": env("T_UA_DIGEST")},
        "host": host(),
        "chappe": env("T_CHAPPE"),
    }
    if os.environ.get("T_CONDITIONS") == "1":
        problems += conditions(doc, out, parts)
    (out / "trial.json").write_text(json.dumps(doc, indent=2) + "\n")
    for p in problems:
        print(f"problem: {p}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
