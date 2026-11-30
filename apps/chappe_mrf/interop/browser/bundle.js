// Copyright 2026 Benoit Chesneau
// SPDX-License-Identifier: Apache-2.0

// esbuild's entry for the page's copy of JsSIP (www/jssip.js, built in the
// image): the npm package ships CommonJS only.
globalThis.JsSIP = require('jssip');
