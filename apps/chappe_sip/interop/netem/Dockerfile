# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# tc with netem's seed option (iproute2 6.6 or later; Ubuntu 26.04 has
# it, 24.04 does not), the impair script (the profiles) and python3: the
# holder of a pjsua phone under apps/chappe_sip/interop/pjsua/hd.sh -I,
# and the sender and receiver of the impairment check
# (apps/chappe_mix/test/audit/quality/2026-12-01-conditions/
# impair-check.sh). The base is the rtpengine lab's, by the same digest.
ARG BASE=ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db
FROM ${BASE}
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        iproute2 python3 \
    && rm -rf /var/lib/apt/lists/*
COPY impair /usr/local/bin/impair
