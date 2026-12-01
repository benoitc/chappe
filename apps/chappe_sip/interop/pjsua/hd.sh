#!/bin/sh
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# One wideband call from the lab pjsua (the Dockerfile here), for the HD
# labs: pjsua offers the codecs of -c only (one by default), plays a wav
# into the call and records what it hears, with its conference bridge at
# 16 or 48 kHz.
# With a TARGET it calls it; without one it answers the first call.
#
# Usage: hd.sh [-c CODECS] [-r RATE] [-p PLAY.wav] [-o REC.wav]
#              [-d SECONDS] [-D DELAY:DIGITS] [-A DELAY:ACTION] [-W]
#              [-C HOST] [-n NETWORK] [-l SIP_PORT] [-m RTP_PORT]
#              [-N NAME] [-i IMAGE] [-I PROFILE:SEED]
#              [-R REGISTRAR -P PASSWORD] [TARGET]
#
#   -c  the codecs offered, in this order, comma-separated: opus, G722,
#       PCMU, speex/16000, ... (default G722)
#   -r  pjsua's clock rate, of the bridge and the recording: 8000, 16000
#       or 48000 (default 16000)
#   -p  a 16-bit mono wav to play, from the call's start, looped
#   -o  where to write what pjsua hears (a wav at the clock rate)
#   -d  seconds the call lasts before pjsua hangs up (default 10)
#   -D  DELAY seconds after pjsua starts, send DIGITS (0-9, *, #, A-D) on
#       the call as RFC 4733 events (pjsua's # command); DELAY is a whole
#       number of seconds, less than the time pjsua runs. Give -D again
#       for more entries, each DELAY past the one before (-D 8:1111
#       -D 14:2222)
#   -A  DELAY seconds after pjsua starts, act on the call: hold (the
#       console's H, a re-INVITE with sendonly), resume (v, a re-INVITE
#       with sendrecv) or xfer=URI (x, a blind transfer: a REFER to
#       URI). DELAY as for -D; give -A again for more, each DELAY past
#       the one before (-A 6:hold -A 9:resume). The -D and -A entries
#       run together in DELAY order
#   -W  a WebRTC-style leg: ICE, DTLS-SRTP (UDP/TLS/RTP/SAVP, over the
#       plain SIP of the lab) and RTP and RTCP on one port (rtcp-mux)
#   -C  the host of pjsua's Contact, where the far end sends the requests
#       of the dialog (default pjsua's own address): 127.0.0.1 for a node
#       on this host whose SIP socket is bound to loopback
#   -n  docker network (default host)
#   -l  local SIP port (default 25060), -m first RTP port (default 25100)
#   -N  container name (default hd-<pid>), also the SIP user
#   -i  image (default chappe-conf-pjsua; built here unless up to date)
#   -I  PROFILE:SEED, a seeded impairment of the RTP pjsua sends: jitter
#       (a delay of 40 ms +- 20 ms, uniform, so packets may arrive out of
#       order), loss (Gilbert-Elliott: 3 % of the packets, in bursts of
#       3.3 on average) or clean (none); ../netem/impair has them. pjsua
#       then runs in the network namespace of a holder container,
#       NAME-net, on the bridge network of -n (not host), with the SIP
#       port of -l published on the host; tc netem, seeded with SEED, acts
#       on the holder's eth0 on the UDP packets from the RTP port of -m
#       only, so SIP and RTCP pass as they are. The same seed gives the
#       same pattern. Needs Linux 6.6 or later (netem's seed) and the
#       netem image (built here as the pjsua one, chappe-lab-netem); the
#       qdisc and its counters land in what hd.sh prints
#   -R  register as NAME at REGISTRAR (a SIP URI) before the call, with
#       the password of -P (digest, any realm); the address of record is
#       sip:NAME@ the registrar's host
#
# The pjsua log (SIP at level 5) lands next to the recording as
# NAME.log: the SDP pjsua offers or answers (its telephone-event and
# profile), each change of its media (`Audio updated, stream #0: G722'),
# and each digit it receives (`Incoming DTMF on call 0: 4'). Exits with
# pjsua's status.
#
# Before each call, scripts/lab_image.sh builds the image when its label
# does not match this directory (an image another checkout made, one
# without Opus say, is rebuilt); an up-to-date image costs a hash. With
# HD_SKIP_BUILD=1 the image is used as it is, so that no build runs while
# a measured call is up: the job builds it once before its first call.
# hd.sh then fails when the image does not exist. HD_CPUS caps the CPUs
# of pjsua's container (docker run --cpus).
set -euf

HERE=$(cd "$(dirname "$0")" && pwd)
CODEC=G722
RATE=16000
PLAY=""
REC=""
DUR=10
DTMF=""
ACTS=""
WEBRTC=0
CONTACT=""
NET=host
SIP=25060
RTP=25100
NAME="hd-$$"
IMAGE=chappe-conf-pjsua
IMPAIR=""
REGISTRAR=""
PASSWORD=""

while getopts c:r:p:o:d:D:A:WC:n:l:m:N:i:I:R:P: opt; do
    case $opt in
        c) CODEC=$OPTARG ;;
        r) RATE=$OPTARG ;;
        p) PLAY=$OPTARG ;;
        o) REC=$OPTARG ;;
        d) DUR=$OPTARG ;;
        D) DTMF="$DTMF $OPTARG" ;;
        A) ACTS="$ACTS $OPTARG" ;;
        W) WEBRTC=1 ;;
        C) CONTACT=$OPTARG ;;
        n) NET=$OPTARG ;;
        l) SIP=$OPTARG ;;
        m) RTP=$OPTARG ;;
        N) NAME=$OPTARG ;;
        i) IMAGE=$OPTARG ;;
        I) IMPAIR=$OPTARG ;;
        R) REGISTRAR=$OPTARG ;;
        P) PASSWORD=$OPTARG ;;
        *) sed -n '11,58p' "$0" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
TARGET=${1:-}

case $RATE in
    8000|16000|48000) ;;
    *) echo "hd.sh: clock rate $RATE: 8000, 16000 or 48000" >&2; exit 2 ;;
esac

# -I PROFILE:SEED (the holder's impair script knows the profiles)
if [ -n "$IMPAIR" ]; then
    PROFILE=${IMPAIR%%:*}
    SEED=${IMPAIR#*:}
    case $SEED in
        ''|*[!0-9]*) SEED=x ;;
    esac
    case $PROFILE in
        clean|jitter|loss) ;;
        *) SEED=x ;;
    esac
    if [ "$IMPAIR" = "$PROFILE" ] || [ "$SEED" = x ]; then
        echo "hd.sh: -I $IMPAIR: PROFILE:SEED, PROFILE clean, jitter or" \
            "loss, SEED a whole number" >&2
        exit 2
    fi
    if [ "$NET" = host ]; then
        echo "hd.sh: -I needs a bridge network (-n): netem on the host's" \
            "network would hold up everything else on it" >&2
        exit 2
    fi
fi
if [ -n "$REGISTRAR" ] && [ -z "$PASSWORD" ]; then
    echo "hd.sh: -R needs the password of -P" >&2
    exit 2
fi

# pjsua quits on end of input: keep stdin open for the call, then hang
# up and quit (a callee waits twice as long for its call to come)
WAIT=$((DUR + 3))
[ -n "$TARGET" ] || WAIT=$((2 * DUR + 3))

# -D DELAY:DIGITS, once or more: the console's # command, then the
# digits, DELAY seconds in, each entry after the one before; the rest of
# WAIT after the last
LAST=-1
for ENTRY in $DTMF; do
    DELAY=${ENTRY%%:*}
    DIGITS=${ENTRY#*:}
    case $DELAY in
        ''|*[!0-9]*) DELAY=x ;;
    esac
    case $DIGITS in
        ''|*[!0-9*#A-D]*) DIGITS=x ;;
    esac
    if [ "$ENTRY" = "$DELAY" ] || [ "$DELAY" = x ] || [ "$DIGITS" = x ] ||
        [ "$DELAY" -ge "$WAIT" ] || [ "$DELAY" -le "$LAST" ]; then
        echo "hd.sh: -D $ENTRY: DELAY:DIGITS, DELAY seconds under $WAIT" \
            "and past the entry before, DIGITS of 0-9 * # A-D" >&2
        exit 2
    fi
    LAST=$DELAY
done

# -A DELAY:ACTION, once or more, checked as -D
LAST=-1
for ENTRY in $ACTS; do
    DELAY=${ENTRY%%:*}
    ACTION=${ENTRY#*:}
    case $DELAY in
        ''|*[!0-9]*) DELAY=x ;;
    esac
    case $ACTION in
        hold|resume|xfer=?*) ;;
        *) ACTION=x ;;
    esac
    if [ "$ENTRY" = "$DELAY" ] || [ "$DELAY" = x ] || [ "$ACTION" = x ] ||
        [ "$DELAY" -ge "$WAIT" ] || [ "$DELAY" -le "$LAST" ]; then
        echo "hd.sh: -A $ENTRY: DELAY:ACTION, DELAY seconds under $WAIT" \
            "and past the entry before, ACTION hold, resume or xfer=URI" >&2
        exit 2
    fi
    LAST=$DELAY
done

# both lists as one, in DELAY order (a -D entry first at the same DELAY):
# DELAY, then `#' and the digits, or the action
STEPS=$(
    {
        for ENTRY in $DTMF; do
            echo "${ENTRY%%:*} # ${ENTRY#*:}"
        done
        for ENTRY in $ACTS; do
            echo "${ENTRY%%:*} ${ENTRY#*:}"
        done
    } | sort -s -n -k1,1
)

LAB_IMAGE=$(cd "$HERE/../../../.." && pwd)/scripts/lab_image.sh
NETEM_IMAGE=chappe-lab-netem
# image NAME TAG: build TAG unless up to date, or check it exists
image() {
    if [ "${HD_SKIP_BUILD:-}" = 1 ]; then
        if ! docker image inspect "$2" >/dev/null 2>&1; then
            echo "hd.sh: HD_SKIP_BUILD=1 and no image $2:" \
                "$LAB_IMAGE $1 $2" >&2
            exit 2
        fi
    else
        "$LAB_IMAGE" "$1" "$2" >/dev/null
    fi
}
image pjsua "$IMAGE"
[ -z "$IMPAIR" ] || image netem "$NETEM_IMAGE"

abs() { (cd "$(dirname "$1")" && echo "$(pwd)/$(basename "$1")"); }

# -R: the address of record at the registrar's host
ID="sip:$NAME@lab.invalid"
if [ -n "$REGISTRAR" ]; then
    RHOST=${REGISTRAR#sip:}
    RHOST=${RHOST#*@}
    case $RHOST in
        \[*) RHOST=${RHOST%%]*}] ;;
        *) RHOST=${RHOST%%[:;>]*} ;;
    esac
    ID="sip:$NAME@$RHOST"
fi

set -- --null-audio --clock-rate "$RATE" --snd-clock-rate "$RATE" \
    --no-vad --ec-tail 0 --quality 10 --ptime 20 \
    --dis-codec "" \
    --local-port "$SIP" --rtp-port "$RTP" --no-tcp --max-calls 1 \
    --id "$ID" --duration "$DUR" \
    --log-level 5 --app-log-level 3
# one --add-codec per codec of -c, the last first: pjsua ranks a codec
# it is given later above the ones before, so the SDP keeps -c's order
OIFS=$IFS
IFS=,
REV=""
for C in $CODEC; do
    REV="$C,$REV"
done
for C in $REV; do
    set -- "$@" --add-codec "$C"
done
IFS=$OIFS
VOLS=""
if [ -n "$PLAY" ]; then
    PLAY=$(abs "$PLAY")
    VOLS="$VOLS -v $PLAY:/in/play.wav:ro"
    set -- "$@" --play-file /in/play.wav --auto-play
fi
if [ -n "$REC" ]; then
    mkdir -p "$(dirname "$REC")"
    REC=$(abs "$REC")
    OUT=$(dirname "$REC")
    VOLS="$VOLS -v $OUT:/out"
    set -- "$@" --rec-file "/out/$(basename "$REC")" --auto-rec \
        --log-file "/out/$NAME.log"
fi
# pjsua wants SRTP under TLS signaling unless told otherwise
# (--srtp-secure=1 by default): the lab's SIP is plain UDP
# one ICE host candidate: on a host whose docker has many bridge
# networks pjsua offered one on each, and one direction of the call
# stayed garbled
if [ "$WEBRTC" = 1 ]; then
    set -- "$@" --use-ice --ice-max-hosts=1 --use-srtp=2 --srtp-keying=1 \
        --srtp-secure=0 --rtcp-mux
fi
if [ -n "$CONTACT" ]; then
    set -- "$@" --contact "sip:$NAME@$CONTACT:$SIP"
fi
if [ -n "$REGISTRAR" ]; then
    set -- "$@" --registrar "$REGISTRAR" --realm "*" --username "$NAME" \
        --password "$PASSWORD"
fi
if [ -n "$TARGET" ]; then
    set -- "$@" "$TARGET"
else
    set -- "$@" --auto-answer 200
fi

# the console: each step at its DELAY (the # command then the digits; H;
# v; x then the URI), then the hang-up and quit at WAIT
console() {
    printf '%s\n' "$STEPS" | {
        AT=0
        while read -r DELAY CMD ARG; do
            [ -n "$DELAY" ] || continue
            sleep $((DELAY - AT))
            AT=$DELAY
            case $CMD in
                '#') printf '#\n%s\n' "$ARG" ;;
                hold) printf 'H\n' ;;
                resume) printf 'v\n' ;;
                xfer=*) printf 'x\n%s\n' "${CMD#xfer=}" ;;
            esac
        done
        sleep $((WAIT - AT))
        printf 'h\nq\n'
    }
}

RUNOPTS=""
[ -z "${HD_CPUS:-}" ] || RUNOPTS="--cpus $HD_CPUS"

# -I: the holder owns the network namespace pjsua joins, its published SIP
# port and the qdisc of impair (on the RTP source port only). Its counters
# are printed once the call is over, and it goes with hd.sh.
NETARG=$NET
if [ -n "$IMPAIR" ]; then
    HOLDER=$NAME-net
    docker rm -f "$HOLDER" >/dev/null 2>&1 || true
    docker run -d --rm --name "$HOLDER" --network "$NET" \
        --cap-add NET_ADMIN -p "$SIP:$SIP/udp" "$NETEM_IMAGE" \
        sleep infinity >/dev/null
    release() {
        docker exec "$HOLDER" tc -s qdisc show dev eth0 2>&1 || true
        docker rm -f "$HOLDER" >/dev/null 2>&1 || true
    }
    trap release EXIT
    trap 'exit 143' INT TERM
    docker exec "$HOLDER" impair "$PROFILE" "$SEED" "$RTP"
    echo "hd.sh: -I $PROFILE seed $SEED on $HOLDER ($NET):"
    docker exec "$HOLDER" tc qdisc show dev eth0
    NETARG=container:$HOLDER
fi

# shellcheck disable=SC2086
console | docker run --rm -i --name "$NAME" \
    --network "$NETARG" $RUNOPTS $VOLS "$IMAGE" "$@"
