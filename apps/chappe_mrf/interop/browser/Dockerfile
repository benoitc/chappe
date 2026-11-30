# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0

# The browser peer of the mrf lab: headless Chromium, from Playwright's
# image pinned by digest (amd64 and arm64), driven by playwright-core of
# the same version, so the browser it ships is the one the launcher
# expects. JsSIP and its dependencies come from package-lock.json; esbuild
# bundles JsSIP for the page, which the launcher serves at
# http://localhost:PORT/ (a secure context). browser.sh runs it.
#
# npm runs no package script: esbuild's native binary is the
# @esbuild/<platform> package npm installs from the lock (its version
# and sha512 pinned there), which esbuild's command finds without its
# install script.
FROM mcr.microsoft.com/playwright:v1.65.1-noble@sha256:1507cbfc550a63a6b7396791ca4f00df17beb56342d2447b3f106c306f525579

WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY bundle.js browser.js ./
COPY www ./www
RUN npx esbuild bundle.js --bundle --minify --format=iife \
        --outfile=www/jssip.js

ENTRYPOINT ["node", "/app/browser.js"]
