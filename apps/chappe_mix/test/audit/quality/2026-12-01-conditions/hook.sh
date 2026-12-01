#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# ab.sh's session hooks for run-host.sh (AB_UP_HOOK, AB_DOWN_HOOK).
#   hook.sh up    once the demo is up: the CPU caps of its containers
#                 (docker update --cpus: rtpengine CAP_RTPENGINE, 2; fs1
#                 and fs2 CAP_FS, 2 each), then, with LOAD_ROOMS set and
#                 no BLOCK (capacity starts its own), the background
#                 rooms; fails when a cap or a room does not take
#   hook.sh down  after the trials, or when up failed half way: the
#                 background rooms hang up
# The caps go on the running containers rather than through a compose
# file: the builds under test are pinned commits whose Makefile names the
# demo's compose file itself, and both must run with the same caps.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
case ${1:-} in
    up)
        docker update --cpus "${CAP_RTPENGINE:-2}" chappe-demo-rtpengine-1 > /dev/null
        docker update --cpus "${CAP_FS:-2}" chappe-demo-fs1-1 chappe-demo-fs2-1 > /dev/null
        docker inspect -f '{{.Name}} cpus {{.HostConfig.NanoCpus}}' \
            chappe-demo-rtpengine-1 chappe-demo-fs1-1 chappe-demo-fs2-1
        if [ "${LOAD_ROOMS:-0}" -gt 0 ] && [ -z "${BLOCK:-}" ]; then
            condload_start 1 "$LOAD_ROOMS"
        fi
        ;;
    down)
        condload_stop
        ;;
    *)
        echo "usage: hook.sh up|down" >&2
        exit 2
        ;;
esac
