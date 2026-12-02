#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# One condition of HD phase 6b on a dedicated Linux host set up by
# host-setup.sh: the trials, then taq's scores, and taq's exit code.
#
# Usage: OLD_SHA=... NEW_SHA=... run-host.sh CONDITION
#   CONDITION clean | jitter | loss | load | capacity, or one of them with
#   -smoke (one block of the new build, one clip, min_clips 1)
#
# A condition runs the blocks old, new, old, new (run-runner.sh, ab.sh: a
# demo session per block, from a clean worktree of the build under
# WT/ab-SHA). In each block, for each clip: the rooms, a FreeSWITCH trial
# (room_fs, baseline) then a native one (room_native, candidate) in each
# direction (g722-to-opus, opus-to-g722), then the anchored two-party
# calls (twoparty_g722 and twoparty_pcmu: alice calls bob, registered,
# through the demo's B2B), baseline in the old blocks, candidate in the
# new ones. Every trial records path, impairment {profile, seed}, load
# {rooms} and tx_start_epoch and rx_start_epoch (trial.sh CONDITIONS=1).
#   clean     no impairment
#   jitter    alice's RTP delayed 40 ms +- 20 ms (hd.sh -I jitter:SEED)
#   loss      alice's RTP through Gilbert-Elliott loss (hd.sh -I loss:SEED)
#   load      clean, with LOAD_ROOMS background rooms (half of the
#             capacity result) through every block (hook.sh)
#   capacity  one session of the new build, capacity.sh in place of the
#             blocks: rooms added until the probe misses a margin
# In every condition alice runs behind a holder on the demo's bridge
# network (hd.sh -I, profile clean when there is none), so that all of
# them take one network path; the seed of a clip is SEED (20261201) plus
# the CRC of its id, the same for both arms. Before every trial, the load
# gate of trial.sh (MAX_LOAD, 4.0; the host's CPU count under load and
# capacity; LOAD_QUIET 30 s).
#
# The caps (hook.sh): rtpengine 2 CPUs, fs1 and fs2 2 each, each phone 0.5
# (HD_CPUS), the BEAM +S 4 (ERL_FLAGS) under nice 10.
#
# Scoring, once the blocks are done (lib.sh score): margins.json becomes
# OUT_DIR/score/NAME/manifest.json, taq live-import adds the trials with
# the META of their path, and taq compare --require-verified scores them:
#   gated     the new build's rooms (FreeSWITCH against native) and the
#             calls (old against new): the exit code
#   old       the old build's rooms, reported only
#   native    the native room of the old build (baseline, its trials
#             copied as such: conditions.py rearm) against the new one's,
#             gated: what a change to the mixer moves
#   cap-N     capacity, one per count (capacity.sh)
# MARGINS names the margins file (default this directory's margins.json).
# Exits with the worse of taq compare's codes for gated and native
# (capacity: capacity.sh's, 0 when
# the ramp measured a capacity, else 2), and 2 at least (a regression
# still wins) when anything was not measured: a block that ended non-zero
# (a trial failed, a session did not start, the block stopped), or a
# trial taq live-import did not import. run.log names what was lost.
# OUT_DIR/scoring.versions records taq's commit and the ViSQOL image.
#
# Environment: OLD_SHA, NEW_SHA (commits of REPO, the checkout this
# script is in; capacity needs NEW_SHA only), CHAPPE_HD (~/chappe-hd),
# WT (CHAPPE_HD/wt), OUT_DIR (CHAPPE_HD/runs/CONDITION-UTC), SEED,
# LOAD_ROOMS, DEMO_IP (this host's address, which the demo binds and its
# lab advertises: alice's bridge network reaches it), CLIPS, the
# CAP_* of capacity.sh, TAQ_DIR (CHAPPE_HD/taq).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
usage() { sed -n '8,10p' "$0" >&2; exit 2; }
[ $# -eq 1 ] || usage
COND=$1; SMOKE=""
case $COND in *-smoke) SMOKE=1; COND=${COND%-smoke} ;; esac
case $COND in clean | jitter | loss | load | capacity) ;; *) usage ;; esac
export SMOKE
export CHAPPE_HD=${CHAPPE_HD:-$HOME/chappe-hd}
# shellcheck disable=SC1091
[ -r "$CHAPPE_HD/env.sh" ] && . "$CHAPPE_HD/env.sh"
. "$HERE/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "run-host.sh: a Linux host (host-setup.sh)" >&2; exit 2; }

short() { git -C "$REPO" rev-parse --short "$1^{commit}" 2>/dev/null; }
NEW_SHA=$(short "${NEW_SHA:?NEW_SHA, the build under test}") || { echo "run-host.sh: NEW_SHA not in $REPO" >&2; exit 2; }
if [ "$COND" != capacity ] && [ -z "$SMOKE" ]; then
    OLD_SHA=$(short "${OLD_SHA:?OLD_SHA, the build before}") || { echo "run-host.sh: OLD_SHA not in $REPO" >&2; exit 2; }
fi
export OLD_SHA=${OLD_SHA:-$NEW_SHA} NEW_SHA

export WT=${WT:-$CHAPPE_HD/wt}
export OUT_DIR=${OUT_DIR:-$CHAPPE_HD/runs/$COND${SMOKE:+-smoke}-$(date -u +%Y%m%dT%H%M%SZ)}
export PADDED_DIR=${PADDED_DIR:-$CHAPPE_HD/padded}
export TAQ_DIR
export HD_SKIP_BUILD=1 HD_CPUS=${HD_CPUS:-0.5}
export ERL_FLAGS="+S 4${ERL_FLAGS:+ $ERL_FLAGS}"
export DEMO_IP=${DEMO_IP:-$(host_ip)}
export SIP_HOST=$DEMO_IP CONDITIONS=1
export AB_UP_HOOK="bash $HERE/hook.sh up" AB_DOWN_HOOK="bash $HERE/hook.sh down"
SEED=${SEED:-20261201}
case $COND in
    clean) export IMPAIR=clean:0 ;;
    jitter) export IMPAIR=jitter:$SEED ;;
    loss) export IMPAIR=loss:$SEED ;;
    load)
        export IMPAIR=clean:0 LOAD_ROOMS=${LOAD_ROOMS:?load needs LOAD_ROOMS, half of the capacity}
        export MAX_LOAD=${MAX_LOAD:-$(nproc)} ;;
    capacity)
        export IMPAIR=clean:0 BLOCK=$HERE/capacity.sh MAX_LOAD=${MAX_LOAD:-$(nproc)} ;;
esac
# load and capacity: rtpengine's RTP ports, about 25 anchored calls by
# default, widened for the background rooms (the builds must read
# RTPE_PORT_MIN and RTPE_PORT_MAX, see demo/sbc/docker-compose.yml)
case $COND in
    load | capacity) export RTPE_PORT_MIN=${RTPE_PORT_MIN:-31000} RTPE_PORT_MAX=${RTPE_PORT_MAX:-32999} ;;
esac
[ -n "$DEMO_IP" ] || { echo "run-host.sh: no address for DEMO_IP" >&2; exit 2; }
mkdir -p "$OUT_DIR" "$WT"
say "condition $COND${SMOKE:+ (smoke)}: old $OLD_SHA, new $NEW_SHA, DEMO_IP $DEMO_IP," \
    "impair $IMPAIR, load ${LOAD_ROOMS:-0} rooms, out $OUT_DIR"

# ---- the builds, images, probe, played files and load generator, once ----
for sha in $(printf '%s\n' "$OLD_SHA" "$NEW_SHA" | sort -u); do
    w=$WT/ab-$sha
    [ -d "$w" ] || git -C "$REPO" worktree add --detach "$w" "$sha" > /dev/null || exit 2
    if [ ! -e "$w/_build/.hd-built" ]; then
        say "building $sha"
        (cd "$w" && scripts/fetch_deps.sh && rebar3 compile) > "$OUT_DIR/build-$sha.log" 2>&1 ||
            { say "build of $sha failed (build-$sha.log)"; exit 2; }
        touch "$w/_build/.hd-built"
    fi
done
for img in rtpengine pjsua netem; do
    "$REPO/scripts/lab_image.sh" "$img" | tee -a "$OUT_DIR/run.log" || exit 2
done
for img in "$FS_IMAGE" ghcr.io/kamailio/kamailio-ci:5.8 nicolaka/netshoot:v0.13; do
    docker image inspect "$img" > /dev/null 2>&1 || docker pull -q "$img" > /dev/null || exit 2
done
if [ ! -e "$GATE8/mixprobe.beam" ]; then
    cp "$GATE8/mixprobe.erl.txt" "$GATE8/mixprobe.erl" && erlc -o "$GATE8" "$GATE8/mixprobe.erl" || exit 2
fi
[ -e "$PADDED_DIR/padded.json" ] || python3 "$AB/pad.py" "$AB/clips" "$PADDED_DIR" || exit 2
cp "$PADDED_DIR/padded.json" "$OUT_DIR/"
if [ "$COND" = load ] || [ "$COND" = capacity ]; then
    (cd "$REPO" && SKIP_ENGINE_BUILD=1 rebar3 compile) > "$OUT_DIR/build-runner.log" 2>&1 || exit 2
    mkdir -p "$CONDLOAD_EBIN"
    cp "$HERE/condload.erl.txt" "$CONDLOAD_EBIN/condload.erl"
    erlc -o "$CONDLOAD_EBIN" -pa "$REPO/_build/default/lib/chappe_mix/ebin" \
        "$REPO/apps/chappe_mix/test/chappe_mix_sip_ua.erl" \
        "$REPO/apps/chappe_mix/bench/chappe_mix_bench_load.erl" \
        "$CONDLOAD_EBIN/condload.erl" || exit 2
fi

# the META files of taq live-import (capacity scores during its ramp)
meta_init || { say "could not read the images for the META files"; exit 2; }
# what scores the run
{
    echo "taq $(git -C "$TAQ_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "visqol image $VISQOL_IMAGE $(docker image inspect "$VISQOL_IMAGE" --format '{{.Id}}' 2>/dev/null || echo missing)"
} > "$OUT_DIR/scoring.versions"
while read -r l; do say "$l"; done < "$OUT_DIR/scoring.versions"

# ---- the blocks ----
ROOMS="baseline:g722-to-opus candidate:g722-to-opus baseline:opus-to-g722 candidate:opus-to-g722"
plan() {
    case $1 in
        old) echo "$ROOMS baseline:call-g722 baseline:call-pcmu" ;;
        new) echo "$ROOMS candidate:call-g722 candidate:call-pcmu" ;;
        smoke) echo "$ROOMS baseline:call-g722 candidate:call-g722 baseline:call-pcmu candidate:call-pcmu" ;;
    esac
}
# say_lost N BUILD REP PLAN: says, for block N, each trial of its plan
# that is not a clean trial in OUT_DIR/BUILD, and why
say_lost() {
    local t
    # shellcheck disable=SC2086 # the clips
    python3 "$HERE/conditions.py" lost "$OUT_DIR/$2" "$3" "$4" $CLIPS |
        while read -r t; do say "block $1 lost $t"; done
}
if [ -n "$SMOKE" ]; then
    export CLIPS=${CLIPS:-vctk092-p225-01}
    BLOCKS=("1 new 0")
    if [ "$COND" = capacity ]; then export CAP_MAX=${CAP_MAX:-${CAP_STEP:-4}} CAP_CLIPS=$CLIPS; fi
elif [ "$COND" = capacity ]; then
    BLOCKS=("1 new 0")
else
    # block.sh's eight clips, named here so that what a block lost can be
    # listed
    export CLIPS=${CLIPS:-"vctk092-p225-01 vctk092-p226-01 vctk092-p234-01 vctk092-p237-01 vctk092-p245-01 vctk092-p248-01 vctk092-p294-01 vctk092-p326-01"}
    BLOCKS=("1 old 0" "2 new 0" "3 old 1" "4 new 1")
fi
T0=$(date +%s)
LOST=0
for b in "${BLOCKS[@]}"; do
    read -r n build rep <<< "$b"
    if [ -n "$SMOKE" ]; then p=$(plan smoke); else p=$(plan "$build"); fi
    say "block $b"
    PLAN=$p BLOCKS=$b nice -n 10 bash "$AB/run-runner.sh"
    rc=$?
    case $rc in
        0) continue ;;
        1) if [ "$COND" = capacity ]; then
               say "block $n: the ramp measured no capacity (see capacity.txt)"
           else
               say "block $n: a trial failed or a session did not start (see blocks.log)"
           fi ;;
        *) say "block $n stopped (run-runner.sh exit $rc): the blocks after it did not run" ;;
    esac
    LOST=1
    [ "$COND" = capacity ] || say_lost "$n" "$build" "$rep" "$p"
    [ "$rc" -eq 1 ] || break
done
say "blocks done in $(( ($(date +%s) - T0) / 60 )) min"

# ---- the scores ----
if [ "$COND" = capacity ]; then
    if [ -s "$OUT_DIR/capacity.txt" ] && [ "$LOST" -eq 0 ]; then RC=0; else RC=2; fi
    say "capacity: $(sed -n 3p "$OUT_DIR/capacity.txt" 2>/dev/null), exit $RC"
    exit "$RC"
fi
IMPORT_LOST=0
N=$OUT_DIR/new; O=$OUT_DIR/old
score gated "fs:$N/b?-g722-to-opus-*" "fs:$N/b?-opus-to-g722-*" \
    "native:$N/c?-g722-to-opus-*" "native:$N/c?-opus-to-g722-*" \
    "call:$OUT_DIR/*/b?-call-*" "call:$OUT_DIR/*/c?-call-*"
GATED=$SCORE_RC
say "gated (new rooms, calls old against new): taq exit $GATED (score/gated)"
if [ -d "$O" ]; then
    score old "fs:$O/b?-g722-to-opus-*" "fs:$O/b?-opus-to-g722-*" \
        "native:$O/c?-g722-to-opus-*" "native:$O/c?-opus-to-g722-*"
    say "old (old rooms, reported): taq exit $SCORE_RC (score/old)"
    python3 "$HERE/conditions.py" rearm "$O"/c?-g722-to-opus-* "$O"/c?-opus-to-g722-* \
        --into "$OUT_DIR/native-old" > /dev/null
    score native "native:$OUT_DIR/native-old/b?-*" \
        "native:$N/c?-g722-to-opus-*" "native:$N/c?-opus-to-g722-*"
    NATIVE=$SCORE_RC
    say "native (the old build's room against the new one's): taq exit $NATIVE (score/native)"
fi
RC=$(python3 "$HERE/conditions.py" worst "$GATED" "${NATIVE:-0}" "$(( LOST * 2 ))" "$(( IMPORT_LOST * 2 ))")
WHY=""
[ "$LOST" -eq 0 ] || WHY="$WHY, blocks or trials lost"
[ "$IMPORT_LOST" -eq 0 ] || WHY="$WHY, trials not imported"
say "condition $COND${SMOKE:+ (smoke)}: exit $RC (taq $GATED${NATIVE:+, native $NATIVE}$WHY) in $(( ($(date +%s) - T0) / 60 )) min"
exit "$RC"
