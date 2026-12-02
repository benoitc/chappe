# shellcheck shell=bash disable=SC2034 # the scripts that source it use them
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# What run-host.sh, hook.sh and capacity.sh share (bash, sourced). They run
# with OUT_DIR (the run's directory), SIP_HOST (the demo's address) and the
# rest of run-host.sh's environment.
CHAPPE_HD=${CHAPPE_HD:-$HOME/chappe-hd}
LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
AB=$(cd "$LIB_DIR/../2026-11-27-ab-runner" && pwd)
GATE8=$(cd "$LIB_DIR/../2026-11-26-ab-gate8" && pwd)
REPO=$(git -C "$LIB_DIR" rev-parse --show-toplevel)
CONDLOAD_EBIN=$CHAPPE_HD/condload-ebin
TAQ_DIR=${TAQ_DIR:-$CHAPPE_HD/taq}
TAQ=${TAQ:-$TAQ_DIR/.venv/bin/taq}
# the demo's FreeSWITCH, pinned in its compose file, and its version
# (docs/contributing/labs.md)
FS_IMAGE=$(sed -n 's/^ *image: *\(drachtio[^ ]*\).*/\1/p' "$REPO/demo/sbc/docker-compose.yml" | head -1)
FS_VERSION="1.10.10 git 4cb05e7"
RTPE_IMAGE=chappe-rtpengine-interop
# taq's ViSQOL image, as host-setup.sh builds it (taq reads TAQ_VISQOL_IMAGE)
VISQOL_IMAGE=${TAQ_VISQOL_IMAGE:-taq-visqol:3.3.3}
DEMO_NODE=${DEMO_NODE:-demo}

say() { echo "$(date -u +%FT%TZ) $*" | tee -a "$OUT_DIR/run.log"; }

# the address of this host other hosts and its docker networks reach
host_ip() {
    ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'
}

# condload_start FIRST COUNT: COUNT background rooms from FIRST on, on a
# hidden node of their own (condload.erl.txt), once they are all up. The
# node's name carries this shell's PID, so that a node an earlier session
# left running cannot hold it.
condload_start() {
    local first=$1 count=$2 log=$OUT_DIR/condload-$1.log pid
    rm -f "$OUT_DIR/condload.stop" "$log"
    erl -sname "condload${first}_$$" -hidden -setcookie chappe-demo -noshell \
        -pa "$CONDLOAD_EBIN" -pa "$REPO"/_build/default/lib/*/ebin \
        -run condload main "$DEMO_NODE@localhost" "$SIP_HOST" "${DEMO_SIP_PORT:-5080}" \
        "$first" "$count" "${LOAD_MEMBERS:-4}" "$OUT_DIR" \
        >> "$OUT_DIR/condload.out" 2>&1 < /dev/null &
    pid=$!
    echo "$pid" >> "$OUT_DIR/condload.pids"
    for _ in $(seq 1 300); do
        if grep -q '^ready ' "$log" 2>/dev/null; then
            tail -n 1 "$log"
            return 0
        fi
        if grep -q '^failed ' "$log" 2>/dev/null || ! kill -0 "$pid" 2>/dev/null; then
            echo "condload $first: not up: $(tail -n 1 "$log" 2>/dev/null)" >&2
            return 1
        fi
        sleep 1
    done
    echo "condload $first: not up after 300 s" >&2
    return 1
}

# condload_stop: every background room hangs up, its node halts
condload_stop() {
    local p
    [ -s "$OUT_DIR/condload.pids" ] || return 0
    touch "$OUT_DIR/condload.stop"
    for p in $(cat "$OUT_DIR/condload.pids"); do
        for _ in $(seq 1 120); do
            kill -0 "$p" 2>/dev/null || break
            sleep 1
        done
        kill "$p" 2>/dev/null || true
    done
    rm -f "$OUT_DIR/condload.pids"
}

# the CPU seconds a container has used (cgroup v2), or NA
container_cpu() {
    local id f
    id=$(docker inspect -f '{{.Id}}' "$1" 2>/dev/null) || { echo NA; return; }
    for f in "/sys/fs/cgroup/system.slice/docker-$id.scope/cpu.stat" \
        "/sys/fs/cgroup/docker/$id/cpu.stat"; do
        if [ -r "$f" ]; then
            awk '$1 == "usage_usec" { printf "%.3f\n", $2 / 1e6 }' "$f"
            return
        fi
    done
    echo NA
}

# the CPU seconds the demo's BEAM has used, or NA
beam_cpu() {
    local pid
    pid=$(pgrep -f -- "-sname $DEMO_NODE@localhost" | while read -r p; do
        [ "$(ps -o comm= -p "$p")" = beam.smp ] && echo "$p"
    done | head -1)
    [ -n "$pid" ] || { echo NA; return; }
    awk -v hz="$(getconf CLK_TCK)" '{ printf "%.3f\n", ($14 + $15) / hz }' "/proc/$pid/stat"
}

# cpu_sample: the wall clock, then the CPU seconds of rtpengine, fs1, fs2
# and the BEAM
cpu_sample() {
    echo "$(date +%s.%N) $(container_cpu chappe-demo-rtpengine-1)" \
        "$(container_cpu chappe-demo-fs1-1) $(container_cpu chappe-demo-fs2-1) $(beam_cpu)"
}

# meta_init: the META files of taq live-import, one per kind of path
meta_init() {
    local fsd rtd rtv host k
    fsd=$(docker image inspect "$FS_IMAGE" --format '{{.Id}}')
    rtd=$(docker image inspect "$RTPE_IMAGE" --format '{{.Id}}')
    rtv=$(docker run --rm --entrypoint rtpengine "$RTPE_IMAGE" --version 2>&1 | head -1)
    host="$(. /etc/os-release && echo "$PRETTY_NAME") $(uname -m), $(nproc) cpus,"
    host="$host docker $(docker version --format '{{.Server.Version}}')"
    for k in fs native call; do
        python3 "$LIB_DIR/conditions.py" meta "$OUT_DIR/meta-$k.json" --kind "$k" \
            --host "$host" --clock "pjsua in docker on this host: one system clock" \
            --fs-image "$FS_IMAGE" --fs-digest "$fsd" --fs-version "$FS_VERSION" \
            --rtpe-image "$RTPE_IMAGE" --rtpe-digest "$rtd" --rtpe-version "$rtv"
    done
}

# score NAME KIND:DIR... : the manifest OUT_DIR/score/NAME/manifest.json
# from MARGINS (default this directory's margins.json), each trial directory of DIR (a glob) imported with
# the META of KIND (fs, native or call), then taq compare into
# OUT_DIR/score/NAME/out. Sets SCORE_RC to taq compare's exit code, at
# least 2 (incomplete; a regression still wins) when a DIR has no trial
# or taq live-import refused or failed one: run.log says which, and
# IMPORT_LOST is set to 1.
score() {
    local name=$1 s=$OUT_DIR/score/$1 spec kind d dirs rc lost=0
    shift
    mkdir -p "$s"
    python3 "$LIB_DIR/conditions.py" manifest "${MARGINS:-$LIB_DIR/margins.json}" "$s/manifest.json" \
        --id "$(basename "$OUT_DIR")-$name" --clips "$TAQ_DIR/clips/vctk-0.92.json" \
        --prepared "$AB/clips" ${SMOKE:+--min-clips 1}
    for spec in "$@"; do
        kind=${spec%%:*}
        dirs=()
        # shellcheck disable=SC2086 # the glob
        for d in ${spec#*:}; do
            [ -f "$d/trial.json" ] && dirs+=("$d")
        done
        if [ "${#dirs[@]}" -eq 0 ]; then
            say "score $name: no trial in ${spec#*:}"
            lost=1
            continue
        fi
        "$TAQ" live-import "${dirs[@]}" --meta "$OUT_DIR/meta-$kind.json" \
            --into "$s/manifest.json" > "$s/import.last" 2>&1
        rc=$?
        cat "$s/import.last" >> "$s/import.log"
        if [ "$rc" -ne 0 ]; then
            say "score $name: taq live-import ($kind) exited $rc (score/$name/import.log)"
            grep '^taq live-import: ' "$s/import.last" | while read -r d; do say "  $d"; done
            lost=1
        fi
    done
    rm -f "$s/import.last"
    "$TAQ" compare "$s/manifest.json" --out "$s/out" --require-verified \
        > "$s/compare.log" 2>&1
    SCORE_RC=$?
    if [ "$lost" -ne 0 ]; then
        IMPORT_LOST=1
        SCORE_RC=$(python3 "$LIB_DIR/conditions.py" worst "$SCORE_RC" 2)
    fi
    echo "$SCORE_RC" > "$s/exit-code"
}
