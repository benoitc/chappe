#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# Check that the impairment of hd.sh -I gives the same packet pattern for
# the same seed, and another one for another seed. For each profile, three
# runs on a bridge network of their own: a holder (the netem image, as
# hd.sh starts it) runs impair PROFILE SEED 40000 and sends COUNT (500)
# numbered packets from port 40000, one every 20 ms, to a receiver that
# writes down each one's number and delay; then SEED again; then SEED + 1.
# The first two must match (the same packets lost, the same order, each
# delay within 3 ms: conditions.py same-pattern), the third must not.
# The patterns and the qdisc counters land in OUT (CHAPPE_HD/impair-check).
# Usage: impair-check.sh [PROFILES] [SEED]   (default "loss jitter", 20261201)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(git -C "$HERE" rev-parse --show-toplevel)
PROFILES=${1:-loss jitter}
SEED=${2:-20261201}
COUNT=${COUNT:-500}
OUT=${OUT:-${CHAPPE_HD:-$HOME/chappe-hd}/impair-check}
IMG=chappe-lab-netem
NET=hdq-impair-check
mkdir -p "$OUT"
"$REPO/scripts/lab_image.sh" netem
docker network create "$NET" > /dev/null 2>&1 || true
clean() { docker rm -f hdq-recv hdq-send > /dev/null 2>&1 || true; }
trap 'clean; docker network rm "$NET" > /dev/null 2>&1 || true' EXIT

# run NAME PROFILE SEED
run() {
    local ip
    clean
    docker run -d --name hdq-recv --network "$NET" --user "$(id -u):$(id -g)" \
        -v "$HERE:/w:ro" -v "$OUT:/out" "$IMG" \
        python3 /w/conditions.py udp-recv 9999 "$COUNT" "/out/$1.txt" 5 > /dev/null
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' hdq-recv)
    docker run -d --name hdq-send --network "$NET" --cap-add NET_ADMIN \
        -v "$HERE:/w:ro" "$IMG" sleep infinity > /dev/null
    docker exec hdq-send impair "$2" "$3" 40000
    sleep 1
    docker exec hdq-send python3 /w/conditions.py udp-send "$ip" 9999 40000 "$COUNT" 20
    docker exec hdq-send tc -s qdisc show dev eth0 > "$OUT/$1.qdisc"
    docker wait hdq-recv > /dev/null
    clean
}

RC=0
for p in $PROFILES; do
    run "$p-a" "$p" "$SEED"
    run "$p-b" "$p" "$SEED"
    run "$p-c" "$p" $((SEED + 1))
    echo "$p, seed $SEED twice:"
    if python3 "$HERE/conditions.py" same-pattern "$OUT/$p-a.txt" "$OUT/$p-b.txt"; then
        echo "  same pattern: yes"
    else
        echo "  same pattern: NO"; RC=1
    fi
    echo "$p, seed $SEED against $((SEED + 1)):"
    if python3 "$HERE/conditions.py" same-pattern "$OUT/$p-a.txt" "$OUT/$p-c.txt"; then
        echo "  another seed, another pattern: NO (the seed does nothing)"; RC=1
    else
        echo "  another seed, another pattern: yes"
    fi
done
exit "$RC"
