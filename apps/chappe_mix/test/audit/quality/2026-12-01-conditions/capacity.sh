#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# The capacity ramp, run by ab.sh in place of block.sh (BLOCK) in one
# session of the new build: background 16 kHz rooms behind rtpengine are
# added CAP_STEP (4) at a time, odd ones native, even ones on FreeSWITCH
# (condload.erl.txt, LOAD_MEMBERS callers each), up to CAP_MAX (80). At
# each count, once the rooms have run CAP_SETTLE (10) s, the probe rooms
# take one FreeSWITCH and one native trial per clip of CAP_CLIPS (the
# first six, the margins' min_clips; CLIPS when set), g722-to-opus, rep =
# the step, load {rooms} = the count, condition hd-room/g722-to-opus/
# cap-COUNT/clean; taq scores them with the margins. The CPU of rtpengine,
# fs1, fs2 (their cgroups) and the BEAM (/proc) over the trials gives the
# cores used. The ramp stops at the first count whose probe misses a
# margin (taq exit 1), cannot be scored (2), or whose trials fail.
# OUT_DIR/capacity.tsv gets one line per count, OUT_DIR/capacity.txt the
# result: the last count that passed, per core of the caps (rtpengine 2 +
# fs 2 + 2 + the BEAM's 4 schedulers) and per core used, marked
# indicative (a shared host, not the idle dedicated Linux host a final
# figure needs).
# Exits 0 only when the ramp measured a capacity: a count missed a margin,
# or every count up to CAP_MAX passed. Any other stop (a count that could
# not be scored, trials that failed, background rooms that did not come
# up, no count at all) exits 2, and capacity.txt says the result is
# incomplete, with no capacity figure.
# Usage (by ab.sh): RUN_DIR=... DEMO_LOG=... capacity.sh REP
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
STEP=${CAP_STEP:-4}
MAX=${CAP_MAX:-80}
SETTLE=${CAP_SETTLE:-10}
CAPS=$(( ${CAP_RTPENGINE:-2} + 2 * ${CAP_FS:-2} + 4 ))
CLIPS6="vctk092-p225-01 vctk092-p226-01 vctk092-p234-01 vctk092-p237-01 vctk092-p245-01 vctk092-p248-01"
TSV=$OUT_DIR/capacity.tsv
printf 'rooms\twall_s\trtpengine_cores\tfs1_cores\tfs2_cores\tbeam_cores\ttotal_cores\ttaq\n' > "$TSV"
PASSED=0; PASSED_CORES=""; RC=2; WHY="no count: CAP_MAX ($MAX) is below CAP_STEP ($STEP)"
k=0
while :; do
    k=$((k + 1))
    rooms=$((k * STEP))
    if [ "$rooms" -gt "$MAX" ]; then
        [ "$k" -eq 1 ] || { RC=0; WHY="the ramp reached CAP_MAX ($MAX rooms)"; }
        break
    fi
    if ! condload_start $(( (k - 1) * STEP + 1 )) "$STEP"; then
        WHY="the background rooms did not all come up at $rooms rooms"; break
    fi
    sleep "$SETTLE"
    read -r t0 r0 a0 b0 m0 <<< "$(cpu_sample)"
    PLAN="baseline:g722-to-opus candidate:g722-to-opus" CLIPS=${CAP_CLIPS:-${CLIPS:-$CLIPS6}} \
        LOAD_ROOMS=$rooms LOAD_LABEL=cap-$rooms bash "$GATE8/block.sh" "$k"
    rc=$?
    read -r t1 r1 a1 b1 m1 <<< "$(cpu_sample)"
    # wall seconds, then each one's cores and their sum (NA when unread)
    cores=$(awk -v a="$t0 $r0 $a0 $b0 $m0" -v b="$t1 $r1 $a1 $b1 $m1" 'BEGIN {
        split(a, x, " "); split(b, y, " "); w = y[1] - x[1]; sum = 0; na = 0
        out = sprintf("%.1f", w)
        for (i = 2; i <= 5; i++) {
            if (x[i] == "NA" || y[i] == "NA") { out = out "\tNA"; na = 1; continue }
            c = (y[i] - x[i]) / w; sum += c; out = out sprintf("\t%.2f", c)
        }
        print out "\t" (na ? "NA" : sprintf("%.2f", sum))
    }')
    if [ "$rc" -ne 0 ]; then
        printf '%s\t%s\ttrials rc=%s\n' "$rooms" "$cores" "$rc" >> "$TSV"
        WHY="the probe trials at $rooms rooms ended rc=$rc"; break
    fi
    score "cap-$rooms" "fs:$RUN_DIR/b$k-g722-to-opus-*" "native:$RUN_DIR/c$k-g722-to-opus-*"
    printf '%s\t%s\t%s\n' "$rooms" "$cores" "$SCORE_RC" >> "$TSV"
    if [ "$SCORE_RC" -ne 0 ]; then
        WHY="the probe at $rooms rooms: taq exit $SCORE_RC (see score/cap-$rooms)"
        [ "$SCORE_RC" -ne 1 ] || RC=0
        break
    fi
    PASSED=$rooms; PASSED_CORES=${cores##*$'\t'}
done
condload_stop
{
    echo "capacity, indicative: a shared Linux host, not the idle dedicated one a final figure needs"
    echo "stopped: $WHY"
    if [ "$RC" -ne 0 ]; then
        echo "incomplete (exit $RC): no capacity, as no count missed a margin; $PASSED rooms passed before the stop, a lower bound only"
    else
        echo "last count that passed: $PASSED rooms (16 kHz, behind rtpengine, half native, half FreeSWITCH, ${LOAD_MEMBERS:-4} callers each, plus the probe rooms)"
        echo "caps: rtpengine ${CAP_RTPENGINE:-2}, fs1 and fs2 ${CAP_FS:-2} each, the BEAM +S 4: $CAPS cores"
        awk -v r="$PASSED" -v c="$CAPS" 'BEGIN { printf "rooms per core of the caps: %.2f\n", r / c }'
        if [ -n "$PASSED_CORES" ] && [ "$PASSED_CORES" != NA ]; then
            awk -v r="$PASSED" -v c="$PASSED_CORES" 'BEGIN { if (c > 0) printf "rooms per core used (%.2f cores at that count): %.2f\n", c, r / c }'
        fi
    fi
} | tee "$OUT_DIR/capacity.txt"
exit "$RC"
