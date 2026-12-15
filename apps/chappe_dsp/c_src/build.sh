#!/bin/sh
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
# Builds priv/bin/chappe_dsp_port dynamically linked against libspandsp and
# libtiff. Stamp-cached so unchanged builds are instant.
# SKIP_DSP_BUILD=1 or SKIP_ENGINE_BUILD=1 skips the C build.
set -e

[ -n "$SKIP_DSP_BUILD" ] && exit 0
[ -n "$SKIP_ENGINE_BUILD" ] && exit 0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CSRC="$ROOT/c_src"
BUILD="$CSRC/build"
PRIV="$ROOT/priv/bin"
BIN="$PRIV/chappe_dsp_port"

for d in \
    "${SPANDSP_PREFIX:-}/lib/pkgconfig" \
    /opt/homebrew/opt/spandsp/lib/pkgconfig \
    /opt/homebrew/opt/libtiff/lib/pkgconfig \
    /usr/local/opt/spandsp/lib/pkgconfig \
    /usr/local/opt/libtiff/lib/pkgconfig
do
    if [ -n "$d" ] && [ -d "$d" ]; then
        PKG_CONFIG_PATH="$d${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    fi
done
export PKG_CONFIG_PATH

if ! pkg-config --exists spandsp 2>/dev/null; then
    echo "error: libspandsp not found via pkg-config." >&2
    echo "  Debian/Ubuntu: sudo apt-get install libspandsp-dev libtiff-dev" >&2
    echo "  macOS:         brew install spandsp libtiff" >&2
    exit 1
fi

CC="${CC:-cc}"
DSP_CFLAGS=$(pkg-config --cflags spandsp)
DSP_LIBS=$(pkg-config --libs spandsp)
if pkg-config --exists libtiff-4 2>/dev/null; then
    DSP_CFLAGS="$DSP_CFLAGS $(pkg-config --cflags libtiff-4)"
    DSP_LIBS="$DSP_LIBS $(pkg-config --libs libtiff-4)"
else
    DSP_LIBS="$DSP_LIBS -ltiff"
fi

WERROR=""
if [ "${DSP_WERROR:-${ENGINE_WERROR:-0}}" = "1" ]; then
    WERROR="-Werror"
fi

SAN_FLAGS=""
case "${DSP_SANITIZE:-}" in
    address)
        SAN_FLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer"
        ;;
    undefined)
        SAN_FLAGS="-fsanitize=undefined -fno-omit-frame-pointer"
        ;;
    "")
        ;;
    *)
        echo "error: unknown DSP_SANITIZE=${DSP_SANITIZE}" >&2
        exit 1
        ;;
esac

ENV_KEY="cc=$CC;werror=$WERROR;san=$SAN_FLAGS;extra=${DSP_EXTRA_CFLAGS:-};plat=$(uname -sm);libs=$DSP_LIBS"
SUM=$(cksum "$CSRC"/*.c "$CSRC"/*.h "$0" 2>/dev/null | cksum | awk '{print $1}')
SUM="$SUM-$(printf '%s' "$ENV_KEY" | cksum | awk '{print $1}')"

mkdir -p "$BUILD" "$PRIV"
STAMP="$BUILD/.dsp.stamp"
if [ -x "$BIN" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$SUM" ]; then
    exit 0
fi

echo "==> building chappe_dsp_port"
WARN="-Wall -Wextra -Wformat=2 -Wshadow -Wnull-dereference -Wimplicit-fallthrough -Wmissing-prototypes"
# shellcheck disable=SC2086
"$CC" -std=gnu17 -O2 -g $WARN $WERROR $SAN_FLAGS \
    -fstack-protector-strong \
    $DSP_CFLAGS ${DSP_EXTRA_CFLAGS:-} \
    "$CSRC/chappe_dsp_port.c" \
    $DSP_LIBS -lm \
    -o "$BIN"

echo "$SUM" > "$STAMP"
