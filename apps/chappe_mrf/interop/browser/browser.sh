#!/bin/sh
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# One call from the lab's browser peer (the Dockerfile here): headless
# Chromium running JsSIP over chappe's WebSocket transport at WS_URL, a
# wav as its microphone, recording what it hears with WebAudio. With a
# TARGET it calls it; without one it registers its URI and answers the
# first call. The container runs on the host's network, with a CPU limit.
#
# Usage: browser.sh [-p PLAY.wav] [-o REC.wav] [-d SECONDS] [-c CODECS]
#                   [-b BPS] [-r RATE] [-u URI] [-N NAME] [-i IMAGE]
#                   [-k CPUS] [-v] WS_URL [TARGET]
#
#   -p  a 16-bit wav the microphone plays, looped (default: Chromium's
#       beep)
#   -o  where to write what the browser hears (a 16-bit mono wav at -r)
#   -d  seconds from the call's confirmation to the hang-up (default 10)
#   -c  the codecs offered or answered, comma-separated mime subtypes
#       (opus, G722, PCMU); default every codec Chromium has, in its order
#   -b  the rate Chromium sends Opus at, in bit/s, set as maxaveragebitrate
#       on the far end's SDP (default Chromium's own, 32000)
#   -r  the recording's rate (default 16000)
#   -u  the browser's SIP URI (default sip:NAME@127.0.0.1)
#   -N  container name (default chappe-browser)
#   -i  image (default chappe-mrf-browser; built here unless up to date)
#   -k  CPUs the container may use (default 1)
#   -v  JsSIP's own log, in the browser's log
#
# The browser's log lands next to the recording as NAME.log: each step
# stamped with the page's clock in ms (`<ms> dtls connected`, `<ms> codec
# in audio/opus/48000 ...`; www/page.js lists them), also on stdout.
# Exits with the launcher's status: 0 when the call went up and ended, 1
# when it failed, 2 when the browser did not run.
#
# Before each call, scripts/lab_image.sh builds the image when its label
# does not match this directory. With BROWSER_SKIP_BUILD=1 the image is
# used as it is, and browser.sh fails when it does not exist.
set -euf

HERE=$(cd "$(dirname "$0")" && pwd)
PLAY=""
REC=""
DUR=10
CODECS=""
BITRATE=""
RATE=16000
URI=""
NAME=chappe-browser
IMAGE=chappe-mrf-browser
CPUS=1
DEBUG=""

usage() {
    sed -n '11,13p' "$0" >&2
    exit 2
}

while getopts p:o:d:c:b:r:u:N:i:k:v opt; do
    case $opt in
        p) PLAY=$OPTARG ;;
        o) REC=$OPTARG ;;
        d) DUR=$OPTARG ;;
        c) CODECS=$OPTARG ;;
        b) BITRATE=$OPTARG ;;
        r) RATE=$OPTARG ;;
        u) URI=$OPTARG ;;
        N) NAME=$OPTARG ;;
        i) IMAGE=$OPTARG ;;
        k) CPUS=$OPTARG ;;
        v) DEBUG=1 ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ $# -ge 1 ] && [ $# -le 2 ] || usage
WS=$1
TARGET=${2:-}
[ -n "$URI" ] || URI="sip:$NAME@127.0.0.1"
[ -n "$REC" ] || REC="$(pwd)/$NAME.wav"

LAB_IMAGE=$(cd "$HERE/../../../.." && pwd)/scripts/lab_image.sh
if [ "${BROWSER_SKIP_BUILD:-}" = 1 ]; then
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
        echo "browser.sh: BROWSER_SKIP_BUILD=1 and no image $IMAGE:" \
            "$LAB_IMAGE browser $IMAGE" >&2
        exit 2
    fi
else
    "$LAB_IMAGE" browser "$IMAGE" >/dev/null
fi

abs() { (cd "$(dirname "$1")" && echo "$(pwd)/$(basename "$1")"); }

mkdir -p "$(dirname "$REC")"
REC=$(abs "$REC")
OUT=$(dirname "$REC")
VOLS="-v $OUT:/out"
set -- --ws "$WS" --uri "$URI" --dur "$DUR" --rate "$RATE" \
    --rec "/out/$(basename "$REC")" --log "/out/$NAME.log"
if [ -n "$PLAY" ]; then
    PLAY=$(abs "$PLAY")
    VOLS="$VOLS -v $PLAY:/in/play.wav:ro"
    set -- "$@" --play /in/play.wav
fi
[ -z "$CODECS" ] || set -- "$@" --codecs "$CODECS"
[ -z "$BITRATE" ] || set -- "$@" --opus-bitrate "$BITRATE"
[ -z "$TARGET" ] || set -- "$@" --target "$TARGET"
[ -z "$DEBUG" ] || set -- "$@" --debug

# shellcheck disable=SC2086
exec docker run --rm --init --name "$NAME" --network host --cpus "$CPUS" \
    $VOLS "$IMAGE" "$@"
