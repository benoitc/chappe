#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# Set up a Linux host (Ubuntu 24.04, x86_64 or arm64) for run-host.sh:
# everything under CHAPPE_HD (~/chappe-hd), nothing with sudo. Run it as
# often as you like: a step already done is skipped.
#
# Usage: TAQ_BUNDLE=~/taq.bundle [TAQ_REF=phase6b-conditions] \
#            [FETCH_WEIGHTS=1] host-setup.sh
#
#   1. checks: docker with compose and buildx (this user may run it),
#      Linux 6.6 or later with netem, prio and u32 (netem's seed), the
#      packages the NIF builds with, python3, git, curl
#   2. OTP 29.1.2: the build of builds.hex.pm that erlef/setup-beam
#      installs on CI's ubuntu-24.04 runners, checked by its sha256
#   3. rebar3 3.28.0 through scripts/ci_rebar3.sh, which pins its sha256
#   4. uv 0.13.4 by sha256, and CHAPPE_HD/env.sh (PATH, TAQ_DIR), which
#      run-host.sh reads
#   5. taq: CHAPPE_HD/taq cloned from the git bundle TAQ_BUNDLE (or
#      fetched again from it), TAQ_REF checked out, its venv (.venv) made
#      by uv sync from its uv.lock, with NISQA's packages
#   6. the ViSQOL image of taq (docker/visqol), built unless present
#   7. the NISQA weights, only with FETCH_WEIGHTS=1: taq fetch-weights
#      nisqa, which checks them against the hash taq pins; then taq
#      scorers says what --require-verified will find
#   8. the lab images, one at a time: rtpengine, pjsua and netem
#      (scripts/lab_image.sh), FreeSWITCH, Kamailio and netshoot pulled
# The commits run-host.sh compares must be in this checkout (git fetch).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(git -C "$HERE" rev-parse --show-toplevel)
CHAPPE_HD=${CHAPPE_HD:-$HOME/chappe-hd}
TOOLS=$CHAPPE_HD/tools
OTP_VSN=29.1.2
REBAR3_VSN=3.28.0
UV_VSN=0.13.4
TAQ_REF=${TAQ_REF:-phase6b-conditions}
VISQOL_IMAGE=taq-visqol:3.3.3
mkdir -p "$TOOLS"

fail() { echo "host-setup: $*" >&2; exit 1; }
step() { echo "== $*"; }

step "1. checks"
[ "$(uname -s)" = Linux ] || fail "a Linux host only"
# the sha256 of each build, from builds.hex.pm's builds.txt and uv's
# release
case $(uname -m) in
    x86_64)
        ARCH=amd64 UV_ARCH=x86_64-unknown-linux-gnu
        OTP_SHA256=2cfca446976fc61962585a1c77e5d11ddb6f5fed83e84668a2c4acfaad60d22e
        UV_SHA256=2b428396f12572d4429cf210ca234dd599a33b3af0958a4d5ed569d63e3f344f ;;
    aarch64)
        ARCH=arm64 UV_ARCH=aarch64-unknown-linux-gnu
        OTP_SHA256=5d344f2ef455cfa15ad3112ce3aaecc8fa0d97532b2f106df46bc1701bc02c27
        UV_SHA256=1ae72b4718729e2ccc4f1ae2c6d1e531ca8467800e0546e9130b3886023a60ab ;;
    *) fail "$(uname -m): x86_64 or aarch64" ;;
esac
# shellcheck disable=SC1091
. /etc/os-release
[ "${VERSION_ID:-}" = 24.04 ] ||
    echo "warning: the OTP build is Ubuntu 24.04's, this host runs ${PRETTY_NAME:-another system}"
MISSING=""
for c in git curl python3 gcc g++ make cmake pkg-config tar sha256sum ip awk; do
    command -v "$c" > /dev/null || MISSING="$MISSING $c"
done
pkg-config --exists openssl 2> /dev/null || MISSING="$MISSING libssl-dev"
[ -z "$MISSING" ] || fail "missing:$MISSING (sudo apt-get install git curl python3" \
    "build-essential cmake pkg-config libssl-dev iproute2)"
docker info > /dev/null 2>&1 || fail "docker does not answer (is $USER in the docker group?)"
docker compose version > /dev/null 2>&1 || fail "no docker compose"
docker buildx version > /dev/null 2>&1 || fail "no docker buildx"
K=$(uname -r)
IFS=. read -r KMAJ KMIN _ <<< "${K%%-*}"
[ "$KMAJ" -gt 6 ] || { [ "$KMAJ" -eq 6 ] && [ "$KMIN" -ge 6 ]; } ||
    fail "Linux $K: netem takes a seed from 6.6 on"
for m in sch_netem sch_prio cls_u32; do
    if grep -q "/$m.ko" "/lib/modules/$K/modules.builtin" 2> /dev/null; then
        echo "$m: built in"
    elif modinfo -n "$m" > /dev/null 2>&1; then
        echo "$m: module ($(lsmod | grep -q "^$m " && echo loaded || echo 'loaded on first use'))"
    else
        fail "no $m in Linux $K (hd.sh -I needs it)"
    fi
done
grep -qs '"userland-proxy": *false' /etc/docker/daemon.json ||
    echo "warning: docker's userland proxy is on: load and capacity publish 2000 ports (README)"
echo "host: ${PRETTY_NAME:-?} $(uname -m), $(nproc) cpus, $(awk '/MemTotal/ { printf "%.0f GB", $2 / 1048576 }' /proc/meminfo), docker $(docker version --format '{{.Server.Version}}')"

step "2. OTP $OTP_VSN"
OTP=$TOOLS/otp-$OTP_VSN
if [ ! -x "$OTP/bin/erl" ]; then
    curl -fsSL --retry 5 --retry-all-errors -o "$TOOLS/otp.tar.gz" \
        "https://builds.hex.pm/builds/otp/$ARCH/ubuntu-24.04/OTP-$OTP_VSN.tar.gz"
    echo "$OTP_SHA256  $TOOLS/otp.tar.gz" | sha256sum -c -
    rm -rf "$OTP" && mkdir -p "$OTP"
    tar -xzf "$TOOLS/otp.tar.gz" -C "$OTP" --strip-components=1
    (cd "$OTP" && ./Install -minimal "$OTP" > /dev/null)
    rm -f "$TOOLS/otp.tar.gz"
fi
[ "$(cat "$OTP"/releases/*/OTP_VERSION)" = "$OTP_VSN" ] || fail "OTP in $OTP is not $OTP_VSN"
echo "OTP $(cat "$OTP"/releases/*/OTP_VERSION) in $OTP"

step "3. rebar3 $REBAR3_VSN"
if [ ! -x "$TOOLS/rebar3-$REBAR3_VSN/rebar3" ]; then
    PATH=$OTP/bin:$PATH RUNNER_TEMP=$TOOLS GITHUB_PATH=$TOOLS/.github_path \
        sh "$REPO/scripts/ci_rebar3.sh" "$REBAR3_VSN"
fi

step "4. uv $UV_VSN and env.sh"
UV_DIR=$TOOLS/uv-$UV_VSN
if [ ! -x "$UV_DIR/uv" ]; then
    curl -fsSL --retry 5 --retry-all-errors -o "$TOOLS/uv.tar.gz" \
        "https://github.com/astral-sh/uv/releases/download/$UV_VSN/uv-$UV_ARCH.tar.gz"
    echo "$UV_SHA256  $TOOLS/uv.tar.gz" | sha256sum -c -
    rm -rf "$UV_DIR" && mkdir -p "$UV_DIR"
    tar -xzf "$TOOLS/uv.tar.gz" -C "$UV_DIR" --strip-components=1
    rm -f "$TOOLS/uv.tar.gz"
fi
cat > "$CHAPPE_HD/env.sh" << EOF
# written by host-setup.sh; run-host.sh reads it
export PATH="$OTP/bin:$TOOLS/rebar3-$REBAR3_VSN:$UV_DIR:\$PATH"
export TAQ_DIR="$CHAPPE_HD/taq"
EOF
# shellcheck disable=SC1091
. "$CHAPPE_HD/env.sh"
echo "$(erl -noshell -eval 'io:format("erts ~s", [erlang:system_info(version)]), halt().'), $(rebar3 version), $(uv --version)"

step "5. taq ($TAQ_REF)"
TAQ_DIR=$CHAPPE_HD/taq
if [ -n "${TAQ_BUNDLE:-}" ]; then
    git bundle verify "$TAQ_BUNDLE" > /dev/null || fail "$TAQ_BUNDLE is not a git bundle"
    if [ -d "$TAQ_DIR/.git" ]; then
        git -C "$TAQ_DIR" fetch -q "$TAQ_BUNDLE" "+refs/heads/*:refs/remotes/origin/*"
    else
        git clone -q "$TAQ_BUNDLE" "$TAQ_DIR"
    fi
    git -C "$TAQ_DIR" checkout -q --detach "origin/$TAQ_REF"
fi
[ -d "$TAQ_DIR/.git" ] || fail "no taq in $TAQ_DIR: give TAQ_BUNDLE"
(cd "$TAQ_DIR" && uv sync -q --frozen --extra nisqa)
echo "taq $(git -C "$TAQ_DIR" rev-parse --short HEAD): $("$TAQ_DIR/.venv/bin/taq" --version)"

step "6. ViSQOL image $VISQOL_IMAGE"
if ! docker image inspect "$VISQOL_IMAGE" > /dev/null 2>&1; then
    docker build -q -t "$VISQOL_IMAGE" "$TAQ_DIR/docker/visqol" > /dev/null
fi
docker image inspect "$VISQOL_IMAGE" --format '{{.Id}}'

step "7. NISQA weights"
if [ "${FETCH_WEIGHTS:-}" = 1 ]; then
    "$TAQ_DIR/.venv/bin/taq" fetch-weights nisqa
else
    echo "skipped: FETCH_WEIGHTS=1 fetches them, once, by the hash taq pins"
fi
"$TAQ_DIR/.venv/bin/taq" scorers || true

step "8. lab images"
for img in rtpengine pjsua netem; do
    "$REPO/scripts/lab_image.sh" "$img"
done
FS_IMAGE=$(sed -n 's/^ *image: *\(drachtio[^ ]*\).*/\1/p' "$REPO/demo/sbc/docker-compose.yml" | head -1)
for img in "$FS_IMAGE" ghcr.io/kamailio/kamailio-ci:5.8 nicolaka/netshoot:v0.13; do
    docker image inspect "$img" > /dev/null 2>&1 || docker pull -q "$img" > /dev/null
    echo "$img present"
done
echo "done: CHAPPE_HD=$CHAPPE_HD; next, OLD_SHA=... NEW_SHA=... $HERE/run-host.sh clean-smoke"
