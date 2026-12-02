#!/usr/bin/env python3
"""Unit tests of conditions.py, of what trial.py writes for the
conditions, and of the exit paths of the scripts with stand-in tools
(stdlib, bash and git only): python3 test_conditions.py

With TAQ_DIR set to a taq checkout and jsonschema installed, margins.json
and a manifest made from it are also checked against taq's schema."""

import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
GATE8 = HERE.parent / "2026-11-26-ab-gate8"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


trial = load("trial", HERE.parent / "2026-11-27-ab-runner" / "trial.py")
cond = load("conditions", HERE / "conditions.py")


def epoch(s):
    return dt.datetime.fromisoformat(s).replace(tzinfo=dt.timezone.utc).timestamp()


INVITE = """10:00:01.000 pjsua_core.c  TX 900 bytes Request msg INVITE/cseq=1 (tdta1) to UDP 10.0.0.5:5080:
INVITE sip:bob@10.0.0.5:5080 SIP/2.0
Via: SIP/2.0/UDP 172.18.0.3:5170;rport;branch=z9hG4bK1
Call-ID: abc-123@pjsua
CSeq: 1 INVITE
--end msg--
10:00:01.200 pjsua_core.c  RX 700 bytes Response msg 200/INVITE/cseq=1 (rdata1) from UDP 10.0.0.5:5080:
SIP/2.0 200 OK
Call-ID: abc-123@pjsua

v=0
--end msg--
10:00:01.250 pjsua_media.c  Audio updated, stream #0: G722 (sendrecv)
10:00:05.000 pjsua_media.c  Audio updated, stream #0: G722 (sendrecv)
"""


class TrialStamps(unittest.TestCase):
    def test_first_media_update(self):
        self.assertEqual(trial.first_stamp(INVITE), (10, 0, 1, 250))
        self.assertIsNone(trial.first_stamp("nothing here\n"))

    def test_epoch_on_the_call_day(self):
        start = epoch("2026-12-01T10:00:00")
        self.assertEqual(trial.stamp_epoch((10, 0, 1, 250), start, start + 20, [0]),
                         round(start + 1.25, 3))

    def test_epoch_across_midnight(self):
        start = epoch("2026-12-01T23:59:58")
        self.assertEqual(trial.stamp_epoch((0, 0, 1, 0), start, start + 20, [0]),
                         epoch("2026-12-02T00:00:01"))

    def test_epoch_in_another_zone(self):
        start = epoch("2026-12-01T10:00:00")
        # a log in UTC+1 stamps 11:00:01.250 for 10:00:01.250 UTC
        self.assertEqual(trial.stamp_epoch((11, 0, 1, 250), start, start + 20, [0, 3600]),
                         round(start + 1.25, 3))

    def test_epoch_outside_the_call(self):
        start = epoch("2026-12-01T10:00:00")
        self.assertIsNone(trial.stamp_epoch((12, 0, 0, 0), start, start + 20, [0]))


class TrialSip(unittest.TestCase):
    def test_call_id_of_the_invite(self):
        self.assertEqual(trial.invite_call_id(INVITE), "abc-123@pjsua")
        self.assertIsNone(trial.invite_call_id(""))

    def test_answered_with_sdp(self):
        self.assertTrue(trial.answered_with_sdp(INVITE))
        self.assertFalse(trial.answered_with_sdp(INVITE.replace("v=0", "")))

    def test_anchored(self):
        log = "demo: call abc-123@pjsua alice -> bob up, media anchor\n"
        self.assertTrue(trial.anchored(log, "abc-123@pjsua"))
        self.assertFalse(trial.anchored(log.replace("anchor", "direct"), "abc-123@pjsua"))
        self.assertFalse(trial.anchored(log, "other"))


class TrialConditions(unittest.TestCase):
    def doc(self, env, logs):
        start = epoch("2026-12-01T10:00:00")
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            for name, text in logs.items():
                (out / f"{name}.pjsua.log").write_text(text)
            parts = [{"name": "bob", "role": "listener", "start_epoch": start - 3,
                      "end_epoch": start + 20},
                     {"name": "alice", "role": "talker", "start_epoch": start,
                      "end_epoch": start + 17}]
            doc = {"condition_id": "x", "path": "human path", "load": "idle",
                   "impairment": "clean", "seed": 0}
            demo = out / "demo.log"
            demo.write_text("demo: call abc-123@pjsua alice -> bob up, media anchor\n")
            base = {"T_CONDITION": "hd-call/g722/idle/loss", "T_PATHNAME": "twoparty_g722",
                    "T_LOAD_ROOMS": "0", "T_PROFILE": "loss", "T_SEED": "42",
                    "T_ANCHOR_LOG": str(demo)}
            base.update(env)
            old = {k: os.environ.get(k) for k in base}
            os.environ.update({k: v for k, v in base.items() if v is not None})
            for k, v in base.items():
                if v is None:
                    os.environ.pop(k, None)
            try:
                problems = trial.conditions(doc, out, parts)
            finally:
                for k, v in old.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v
            return doc, problems

    def test_fields_as_taq_reads_them(self):
        bob = INVITE.replace("10:00:01.250", "09:59:58.640")
        doc, problems = self.doc({}, {"alice": INVITE, "bob": bob})
        self.assertEqual(problems, [])
        self.assertEqual(doc["path"], "twoparty_g722")
        self.assertEqual(doc["path_detail"], "human path")
        self.assertEqual(doc["condition_id"], "hd-call/g722/idle/loss")
        self.assertEqual(doc["impairment"], {"profile": "loss", "seed": 42})
        self.assertEqual(doc["load"], {"rooms": 0})
        self.assertNotIn("seed", doc)
        start = epoch("2026-12-01T10:00:00")
        self.assertEqual(doc["tx_start_epoch"], round(start + 1.25, 3))
        self.assertEqual(doc["rx_start_epoch"], round(start - 1.36, 3))
        self.assertIs(doc["anchored"], True)

    def test_clean_has_no_seed(self):
        doc, _ = self.doc({"T_PROFILE": "clean", "T_SEED": "42", "T_ANCHOR_LOG": None},
                          {"alice": INVITE, "bob": INVITE})
        self.assertEqual(doc["impairment"], {"profile": "clean", "seed": None})
        # no anchor log: a room, not a two-party call
        self.assertNotIn("anchored", doc)

    def test_missing_media_start_and_anchor(self):
        doc, problems = self.doc({}, {"alice": INVITE.replace("abc-123", "zzz"),
                                      "bob": "no media\n"})
        self.assertNotIn("tx_start_epoch", doc)
        self.assertEqual(len(problems), 2, problems)
        self.assertIs(doc["anchored"], False)


class Conditions(unittest.TestCase):
    def test_worst(self):
        self.assertEqual(cond.worst(["0", "0"]), 0)
        self.assertEqual(cond.worst(["0", "2"]), 2)
        self.assertEqual(cond.worst(["2", "1"]), 1)
        self.assertEqual(cond.worst(["0", "5"]), 2)

    def test_lost_trials_of_a_block(self):
        with tempfile.TemporaryDirectory() as d:
            run = Path(d)

            def trial(tid, rc=None):
                (run / tid).mkdir()
                log = "2026-12-01T10:00:00Z bob: hd.sh exited 0\n"
                if rc is not None:
                    (run / tid / "trial.json").write_text("{}\n")
                    log += f"2026-12-01T10:00:01Z trial.json written, rc={rc}\n"
                (run / f"{tid}.live.log").write_text(log)

            trial("b0-g722-to-opus-A", 1)
            trial("c0-g722-to-opus-A", 0)
            trial("c0-call-g722-A")
            trial("b0-g722-to-opus-B", 0)
            plan = "baseline:g722-to-opus candidate:g722-to-opus candidate:call-g722"
            lost = cond.lost(run, 0, plan, ["A", "B"])
            self.assertEqual([t for t, _ in lost], [
                "b0-g722-to-opus-A", "c0-call-g722-A", "c0-g722-to-opus-B",
                "c0-call-g722-B"])
            why = dict(lost)
            self.assertIn("failed", why["b0-g722-to-opus-A"])
            self.assertIn("did not finish", why["c0-call-g722-A"])
            self.assertIn("not run", why["c0-g722-to-opus-B"])
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(cond.main(["lost", str(run), "0", plan, "A", "B"]), 0)
            self.assertEqual(len(out.getvalue().splitlines()), 4)
            self.assertEqual(cond.lost(run, 0, "candidate:g722-to-opus", ["A"]), [])

    def test_manifest(self):
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d) / "manifest.json"
            args = ["manifest", str(HERE / "margins.json"), str(dest), "--id", "run-1",
                    "--clips", "/taq/clips/vctk-0.92.json", "--prepared", "/clips",
                    "--min-clips", "1"]
            self.assertEqual(cond.main(args), 0)
            m = json.loads(dest.read_text())
            src = json.loads((HERE / "margins.json").read_text())
            self.assertEqual(m["manifest_id"], "run-1")
            self.assertEqual(m["clips"]["file"], "/taq/clips/vctk-0.92.json")
            self.assertEqual(m["margins"]["default"]["min_clips"], 1)
            self.assertIn("min_clips set to 1", m["margins"]["note"])
            self.assertEqual(m["margins"]["impairments"], src["margins"]["impairments"])
            self.assertEqual(m["trials"], [])

    def test_meta_kinds(self):
        with tempfile.TemporaryDirectory() as d:
            common = ["--host", "h", "--clock", "c", "--fs-image", "fs@x", "--fs-digest",
                      "sha256:" + "0" * 64, "--fs-version", "1.10", "--rtpe-image", "r",
                      "--rtpe-digest", "sha256:" + "1" * 64, "--rtpe-version", "26"]
            legs = {}
            for kind in ("fs", "native", "call"):
                dest = Path(d) / f"{kind}.json"
                cond.main(["meta", str(dest), "--kind", kind] + common)
                legs[kind] = [x["name"] for x in json.loads(dest.read_text())["internal_legs"]]
            self.assertEqual(legs, {"fs": ["freeswitch-conference"],
                                    "native": ["rtpengine-chappe_mix"], "call": []})

    def test_patterns(self):
        a = [(0, 41.0), (2, 30.0), (1, 55.0), (4, 40.0)]
        self.assertEqual(cond.compare_patterns(a, list(a), 3)[0], [])
        near = [(n, d + 1.5) for n, d in a]
        self.assertEqual(cond.compare_patterns(a, near, 3)[0], [])
        far = [(n, d + 9) for n, d in a]
        self.assertEqual(len(cond.compare_patterns(a, far, 3)[0]), 1)
        lost = [(0, 41.0), (2, 30.0), (3, 40.0), (4, 40.0)]
        self.assertTrue(any("lost" in x for x in cond.compare_patterns(a, lost, 3)[0]))
        order = [(0, 41.0), (1, 55.0), (2, 30.0), (4, 40.0)]
        self.assertTrue(any("order" in x for x in cond.compare_patterns(a, order, 3)[0]))
        summary = cond.compare_patterns(a, list(a), 3)[1]
        self.assertIn("1 lost, 1 out of order", summary)

    def test_same_pattern_exit(self):
        with tempfile.TemporaryDirectory() as d:
            x, y = Path(d) / "x", Path(d) / "y"
            x.write_text("0 40.0\n1 41.0\n")
            y.write_text("0 40.5\n")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(cond.main(["same-pattern", str(x), str(x)]), 0)
                self.assertEqual(cond.main(["same-pattern", str(x), str(y)]), 1)


def fake_trial(d):
    """A trial directory and trial.py's state for a call-g722 trial under
    loss; returns (out, state, env)."""
    import wave
    out, state = Path(d) / "c0-call-g722-vctk092-p225-01", Path(d) / "state"
    out.mkdir()
    state.mkdir()
    start = epoch("2026-12-01T10:00:00")
    bob = INVITE.replace("10:00:01.250", "09:59:58.640")
    for name, log, t0 in (("alice", INVITE, start), ("bob", bob, start - 3)):
        (out / f"{name}.pjsua.log").write_text(log)
        with wave.open(str(out / f"{name}.rx.wav"), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b"\0\0" * 160)
        (state / f"{name}.start").write_text(f"{t0}\n")
        (state / f"{name}.end").write_text(f"{t0 + 18}\n")
        (state / f"{name}.rc").write_text("0\n")
        (state / f"{name}.cmd").write_text("sh hd.sh ...\n")
    padded = Path(d) / "padded.json"
    padded.write_text(json.dumps({"pad_s": 2.0, "clips": {"vctk092-p225-01": {
        "sha256": "19f7a1504a7e029c748c4037c2a3a23f6d91b30cfc2d1f95f16ae4498349510d",
        "play_s": 11.11}}}))
    demo = Path(d) / "demo.log"
    demo.write_text("demo: call abc-123@pjsua alice -> bob up, media anchor\n")
    env = {"T_ID": out.name, "T_ARM": "candidate", "T_REP": "0", "T_DIR": "call-g722",
           "T_CLIP": "vctk092-p225-01", "T_PATH": "pjsua > rtpengine > pjsua",
           "T_TARGET": "sip:bob@10.0.0.5:5080", "T_PADDED": str(padded),
           "T_UA_IMAGE": "chappe-conf-pjsua", "T_UA_DIGEST": "sha256:" + "a" * 64,
           "T_CHAPPE": "f0f493f", "T_DOCKERFILE": "/nonexistent",
           "T_PARTS": "bob listener G722 16000 5172 40100 15,alice talker G722 16000 5170 40000 13",
           "T_CONDITIONS": "1", "T_PATHNAME": "twoparty_g722",
           "T_CONDITION": "hd-call/g722/idle/loss", "T_PROFILE": "loss", "T_SEED": "7",
           "T_LOAD_ROOMS": "0", "T_ANCHOR_LOG": str(demo)}
    return out, state, env


def script(path, text):
    path.write_text("#!/usr/bin/env bash\n" + text)
    path.chmod(0o755)
    return path


def bash(cmd, env, cwd=None, timeout=60):
    return subprocess.run(["bash", "-c", cmd], env={**os.environ, **env}, cwd=cwd,
                          capture_output=True, text=True, timeout=timeout)


class Rearm(unittest.TestCase):
    """conditions.py rearm: the old build's native trials as a baseline."""

    def test_copies_for_the_baseline(self):
        with tempfile.TemporaryDirectory() as d:
            old = Path(d) / "old"
            src = old / "c1-g722-to-opus-A"
            src.mkdir(parents=True)
            (src / "trial.json").write_text(json.dumps(
                {"id": src.name, "arm": "candidate", "rep": 1}))
            (src / "run.json").write_text("{}\n")
            (src / "bob.rx.wav").write_bytes(b"RIFF")
            (old / "c1-not-a-trial").mkdir()
            into = Path(d) / "native-old"
            with contextlib.redirect_stdout(io.StringIO()):
                rc = cond.main(["rearm", str(src), str(old / "c1-not-a-trial"),
                                str(old / "c?-no-match-*"), "--into", str(into)])
            self.assertEqual(rc, 0)
            self.assertEqual([p.name for p in into.iterdir()], ["b1-g722-to-opus-A"])
            dst = into / "b1-g722-to-opus-A"
            t = json.loads((dst / "trial.json").read_text())
            self.assertEqual((t["id"], t["arm"], t["rep"]), (dst.name, "baseline", 1))
            self.assertTrue((dst / "bob.rx.wav").is_symlink())
            # what taq live-import writes in the copy stays in the copy
            self.assertFalse((dst / "run.json").is_symlink())
            (dst / "run.json").write_text('{"arm": "baseline"}\n')
            self.assertEqual((src / "run.json").read_text(), "{}\n")
            self.assertEqual(json.loads((src / "trial.json").read_text())["arm"],
                             "candidate")


class Score(unittest.TestCase):
    """lib.sh score with a stand-in taq: what live-import lost counts."""

    def score(self, d, import_rc, compare_rc, specs):
        out = Path(d) / "run"
        (out / "new" / "c1-g722-to-opus-A").mkdir(parents=True)
        (out / "new" / "c1-g722-to-opus-A" / "trial.json").write_text("{}\n")
        taq = script(Path(d) / "taq", f"""case $1 in
    live-import) echo "taq live-import: $2: refused, not anchored" >&2; exit {import_rc} ;;
    compare) exit {compare_rc} ;;
esac
""")
        env = {"OUT_DIR": str(out), "TAQ": str(taq), "TAQ_DIR": d, "CHAPPE_HD": d}
        r = bash(f'. "{HERE}/lib.sh"; score gated {specs}; '
                 'echo "rc=$SCORE_RC lost=${IMPORT_LOST:-0}"', env)
        self.assertEqual(r.returncode, 0, r.stderr)
        log = out / "run.log"
        return r.stdout.splitlines()[-1], log.read_text() if log.exists() else ""

    def test_the_margins_of_another_campaign(self):
        with tempfile.TemporaryDirectory() as d:
            plc = HERE.parent / "2026-12-03-plc" / "margins.json"
            out = Path(d) / "run"
            (out / "new" / "c1-g722-to-opus-A").mkdir(parents=True)
            (out / "new" / "c1-g722-to-opus-A" / "trial.json").write_text("{}\n")
            taq = script(Path(d) / "taq", "exit 0\n")
            env = {"OUT_DIR": str(out), "TAQ": str(taq), "TAQ_DIR": d, "CHAPPE_HD": d,
                   "MARGINS": str(plc)}
            r = bash(f'. "{HERE}/lib.sh"; score native '
                     '"native:$OUT_DIR/new/c?-g722-to-opus-*"', env)
            self.assertEqual(r.returncode, 0, r.stderr)
            m = json.loads((out / "score" / "native" / "manifest.json").read_text())
            src = json.loads(plc.read_text())
            self.assertEqual(m["margins"]["declared_at"], src["margins"]["declared_at"])
            self.assertEqual(m["margins"]["default"], src["margins"]["default"])

    def test_a_clean_import(self):
        with tempfile.TemporaryDirectory() as d:
            last, _ = self.score(d, 0, 0, '"native:$OUT_DIR/new/c?-g722-to-opus-*"')
            self.assertEqual(last, "rc=0 lost=0")

    def test_a_refused_trial_is_incomplete(self):
        with tempfile.TemporaryDirectory() as d:
            last, log = self.score(d, 2, 0, '"native:$OUT_DIR/new/c?-g722-to-opus-*"')
            self.assertEqual(last, "rc=2 lost=1")
            self.assertIn("not anchored", log)

    def test_a_regression_wins(self):
        with tempfile.TemporaryDirectory() as d:
            last, _ = self.score(d, 1, 1, '"native:$OUT_DIR/new/c?-g722-to-opus-*"')
            self.assertEqual(last, "rc=1 lost=1")

    def test_a_kind_with_no_trial_is_incomplete(self):
        with tempfile.TemporaryDirectory() as d:
            last, log = self.score(d, 0, 0, '"native:$OUT_DIR/new/c?-g722-to-opus-*" '
                                            '"call:$OUT_DIR/new/c?-call-*"')
            self.assertEqual(last, "rc=2 lost=1")
            self.assertIn("call-*", log)


class Capacity(unittest.TestCase):
    """capacity.sh with a stand-in lib.sh: its exit code and capacity.txt."""

    def ramp(self, scores, start_fails=None, block_rc=0, cap_max=12):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / "gate8").mkdir()
            script(d / "gate8" / "block.sh", f"exit {block_rc}\n")
            shutil.copy(HERE / "capacity.sh", d / "capacity.sh")
            (d / "lib.sh").write_text(f"""GATE8={d}/gate8
say() {{ echo "$*" >> "$OUT_DIR/run.log"; }}
condload_start() {{ [ "$1" != "{start_fails}" ]; }}
condload_stop() {{ :; }}
cpu_sample() {{
    local t; t=$(( $(cat "$OUT_DIR/clock" 2>/dev/null || echo 0) + 10 )); echo "$t" > "$OUT_DIR/clock"
    echo "$t 1 1 1 1"
}}
score() {{ SCORE_RC=$(awk -v n="${{1#cap-}}" '$1 == n {{ print $2 }}' "$OUT_DIR/scores"); }}
""")
            out = d / "out"
            out.mkdir()
            (out / "scores").write_text("".join(f"{n} {rc}\n" for n, rc in scores.items()))
            env = {"OUT_DIR": str(out), "RUN_DIR": str(out), "CAP_STEP": "4",
                   "CAP_MAX": str(cap_max), "CAP_SETTLE": "0"}
            r = bash(f'bash "{d}/capacity.sh" 0', env)
            return r.returncode, (out / "capacity.txt").read_text()

    def test_every_count_passed(self):
        rc, txt = self.ramp({4: 0, 8: 0, 12: 0})
        self.assertEqual(rc, 0, txt)
        self.assertIn("last count that passed: 12 rooms", txt)

    def test_a_missed_margin_gives_the_capacity(self):
        rc, txt = self.ramp({4: 0, 8: 1})
        self.assertEqual(rc, 0, txt)
        self.assertIn("last count that passed: 4 rooms", txt)

    def test_a_count_that_could_not_be_scored_is_not_a_capacity(self):
        rc, txt = self.ramp({4: 0, 8: 2})
        self.assertEqual(rc, 2, txt)
        self.assertIn("incomplete", txt)
        self.assertNotIn("last count that passed: 8", txt)
        self.assertNotIn("rooms per core", txt)

    def test_a_ramp_that_could_not_start(self):
        for kw in ({"start_fails": "1"}, {"block_rc": 1}, {"cap_max": 2}):
            rc, txt = self.ramp({4: 0}, **kw)
            self.assertEqual(rc, 2, (kw, txt))
            self.assertIn("incomplete", txt)


class Session(unittest.TestCase):
    """ab.sh with stand-in make, docker and erl: the down hook runs on every
    way out of a session whose up hook ran."""

    def session(self, up_rc):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            bin_ = d / "bin"
            bin_.mkdir()
            script(bin_ / "make", 'case $1 in demo) echo "demo up"; sleep 1 ;; esac\n')
            script(bin_ / "docker", 'echo "docker $*" >> "$STUBS"\n'
                                    '[ "$1 $2" != "image inspect" ] || echo sha256:0\n')
            script(bin_ / "erl", "exit 0\n")
            w = d / "wt" / "ab-x"
            w.mkdir(parents=True)
            git = ["git", "-C", str(w), "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run(git + ["init", "-q"], check=True)
            (w / "f").write_text("x\n")
            subprocess.run(git + ["add", "f"], check=True)
            subprocess.run(git + ["commit", "-q", "-m", "x"], check=True)
            sha = subprocess.run(git + ["rev-parse", "--short", "HEAD"], check=True,
                                 capture_output=True, text=True).stdout.strip()
            (d / "wt" / f"ab-{sha}").symlink_to(w)
            mark = d / "hooks"
            block = script(d / "block.sh", f'echo block >> "{mark}"\n')
            env = {"PATH": f"{bin_}:{os.environ['PATH']}", "STUBS": str(d / "stubs"),
                   "WT": str(d / "wt"), "OUT_DIR": str(d / "out"), "NEW_SHA": sha,
                   "MAXSESS": "1", "BLOCK": str(block),
                   "AB_UP_HOOK": f'echo up >> "{mark}"; exit {up_rc}',
                   "AB_DOWN_HOOK": f'echo down >> "{mark}"'}
            r = bash(f'bash "{GATE8}/ab.sh" 1 new 0', env)
            return r.returncode, mark.read_text().split(), r

    def test_the_down_hook_after_the_trials(self):
        rc, hooks, r = self.session(0)
        self.assertEqual((rc, hooks), (0, ["up", "block", "down"]), r.stderr)

    def test_the_down_hook_when_the_up_hook_failed(self):
        rc, hooks, r = self.session(1)
        self.assertEqual((rc, hooks), (1, ["up", "down"]), r.stderr)


class Condload(unittest.TestCase):
    """lib.sh condload_start with a stand-in erl that refuses a node name in
    use: a node an earlier session left must not stop the next one."""

    def test_a_stale_node_does_not_stop_the_next_session(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            bin_ = d / "bin"
            bin_.mkdir()
            script(bin_ / "erl", """a=("$@"); name=$2
first=${a[${#a[@]}-4]}; dir=${a[${#a[@]}-1]}
if grep -qx "$name" "$dir/names" 2>/dev/null; then echo "$name in use" >&2; exit 1; fi
echo "$name" >> "$dir/names"
echo "ready 4 16" >> "$dir/condload-$first.log"
while [ ! -e "$dir/condload.stop" ]; do sleep 0.2; done
""")
            out = d / "out"
            out.mkdir()
            env = {"PATH": f"{bin_}:{os.environ['PATH']}", "OUT_DIR": str(out),
                   "SIP_HOST": "127.0.0.1", "CHAPPE_HD": str(d)}
            try:
                for _ in range(2):
                    # a session that leaves its node running
                    r = bash(f'. "{HERE}/lib.sh"; condload_start 1 4', env)
                    self.assertEqual(r.returncode, 0, r.stderr)
            finally:
                (out / "condload.stop").touch()
                time.sleep(0.5)
            names = (out / "names").read_text().split()
            self.assertEqual(len(set(names)), 2, names)


@unittest.skipUnless(os.environ.get("TAQ_DIR"), "TAQ_DIR not set")
class TaqSchema(unittest.TestCase):
    def schema(self, name):
        return json.loads((Path(os.environ["TAQ_DIR"]) / "schema" / name).read_text())

    def test_margins_validate(self):
        import jsonschema
        for f in (HERE / "margins.json", HERE.parent / "2026-12-03-plc" / "margins.json"):
            jsonschema.validate(json.loads(f.read_text()),
                                self.schema("manifest.schema.json"))

    def test_trial_record_validates(self):
        import jsonschema
        import sys
        sys.path.insert(0, str(Path(os.environ["TAQ_DIR"]) / "src"))
        from taq import live
        with tempfile.TemporaryDirectory() as d:
            out, state, env = fake_trial(d)
            old = dict(os.environ)
            os.environ.update(env)
            try:
                with contextlib.redirect_stdout(io.StringIO()) as printed:
                    rc = trial.main([str(out), str(state)])
            finally:
                os.environ.clear()
                os.environ.update(old)
            self.assertEqual(rc, 0, printed.getvalue())
            doc = json.loads((out / "trial.json").read_text())
            jsonschema.validate(doc, self.schema("trial.schema.json"))
            self.assertIs(doc["anchored"], True)
            self.assertEqual(live.trial_conditions(doc), {
                "path": "twoparty_g722", "load": {"label": "idle", "rooms": 0},
                "impairment": {"profile": "loss", "seed": 7}})


if __name__ == "__main__":
    unittest.main()
