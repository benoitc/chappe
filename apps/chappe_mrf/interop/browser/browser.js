// Copyright 2026 Benoit Chesneau
// SPDX-License-Identifier: Apache-2.0

// The browser peer's launcher, the image's entrypoint. It starts headless
// Chromium with Chromium's fake capture device reading --play (looped) as
// its microphone, serves www/ at http://localhost:PORT/ (a secure context;
// PORT is a loopback port the system picks), and runs window.peer of
// www/page.js. A page served from loopback may open chappe's loopback
// WebSocket: Chromium's local network access checks refuse that to a page
// of no address, which a page Playwright's routing serves is. The page's
// log goes to --log as it comes, and to stdout;
// the recording to --rec once the call ended (a wav with no samples when
// the page never got that far). Exits 0 when the call went up and ended,
// 1 when it failed, 2 when the browser did not run.
//
// Usage: node browser.js --ws URL [--target URI] [--uri URI]
//            [--play WAV] [--rec WAV] [--log FILE] [--dur SECONDS]
//            [--codecs opus,...] [--opus-bitrate BPS] [--rate HZ]
//            [--debug]
//
//   --ws      chappe's WebSocket transport, ws://127.0.0.1:PORT/ws
//   --target  the URI to call; without it the page registers --uri and
//             answers the first call
//   --uri     the page's own SIP URI (sip:browser@127.0.0.1)
//   --play    the microphone's wav (default: Chromium's beep)
//   --dur     seconds from the call's confirmation to the hang-up (10)
//   --codecs  offer or answer these codecs only, by mime subtype
//             (default: every codec Chromium has, in its order)
//   --opus-bitrate
//             the rate Chromium sends Opus at, as maxaveragebitrate on the
//             far end's SDP (default: Chromium's own, 32000)
//   --rate    the recording's rate (16000)
//   --debug   JsSIP's own log, in the log
'use strict';

const fs = require('fs');
const http = require('http');
const path = require('path');
const { chromium } = require('playwright-core');

const WWW = path.join(__dirname, 'www');
const FILES = { 'index.html': 'text/html', 'page.js': 'text/javascript',
  'jssip.js': 'text/javascript' };

// www/ on a loopback port of the system's choosing
function serve() {
  const srv = http.createServer((req, res) => {
    const p = new URL(req.url, 'http://localhost').pathname.replace(/^\//, '');
    const file = p === '' ? 'index.html' : p;
    if (Object.hasOwn(FILES, file)) {
      res.writeHead(200, { 'content-type': FILES[file] });
      fs.createReadStream(path.join(WWW, file)).pipe(res);
    } else {
      res.writeHead(404);
      res.end();
    }
  });
  return new Promise((resolve, reject) => {
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => resolve(srv));
  });
}

function parse(argv) {
  const o = {
    ws: '',
    target: '',
    uri: 'sip:browser@127.0.0.1',
    play: '',
    rec: '/out/rec.wav',
    log: '/out/browser.log',
    dur: '10',
    codecs: '',
    'opus-bitrate': '0',
    rate: '16000',
    debug: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i].replace(/^--/, '');
    if (k === 'debug') {
      o.debug = true;
    } else if (k in o && i + 1 < argv.length) {
      o[k] = argv[++i];
    } else {
      throw new Error(`bad option ${argv[i]}`);
    }
  }
  if (!o.ws) throw new Error('no --ws');
  return o;
}

// a 16-bit mono wav of no samples
function emptyWav(rate) {
  const b = Buffer.alloc(44);
  b.write('RIFF', 0);
  b.writeUInt32LE(36, 4);
  b.write('WAVEfmt ', 8);
  b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20);
  b.writeUInt16LE(1, 22);
  b.writeUInt32LE(rate, 24);
  b.writeUInt32LE(2 * rate, 28);
  b.writeUInt16LE(2, 32);
  b.writeUInt16LE(16, 34);
  b.write('data', 36);
  return b;
}

async function main() {
  const o = parse(process.argv.slice(2));
  const rate = parseInt(o.rate, 10);
  const dur = parseInt(o.dur, 10);
  const out = fs.openSync(o.log, 'w');
  const log = (line) => {
    fs.writeSync(out, `${line}\n`);
    process.stdout.write(`${line}\n`);
  };
  let browser = null;
  let srv = null;
  let r = { ok: false, wav: '' };
  try {
    browser = await chromium.launch({
      headless: true,
      args: [
        '--use-fake-ui-for-media-stream',
        '--use-fake-device-for-media-stream',
        ...(o.play ? [`--use-file-for-fake-audio-capture=${o.play}`] : []),
        '--autoplay-policy=no-user-gesture-required',
        // one host candidate, the address of the default route: on a host
        // with many docker networks Chromium offers one on each
        '--force-webrtc-ip-handling-policy=default_public_and_private_interfaces',
        // that address itself, not an mDNS name rtpengine cannot resolve
        '--disable-features=WebRtcHideLocalIpsWithMdns',
      ],
    });
    log(`launcher chromium ${browser.version()}`);
    const page = await browser.newPage();
    page.on('console', (m) => log(`console ${m.type()} ${m.text()}`));
    page.on('pageerror', (e) => log(`pageerror ${e.message}`));
    await page.exposeFunction('chappeLog', log);
    srv = await serve();
    await page.goto(`http://localhost:${srv.address().port}/`);
    r = await page.evaluate((p) => window.peer(p), {
      ws: o.ws,
      target: o.target,
      uri: o.uri,
      dur,
      // the hang-up's, plus what a slow setup may take
      timeout: dur + 60,
      codecs: o.codecs ? o.codecs.toLowerCase().split(',') : [],
      opusBitrate: parseInt(o['opus-bitrate'], 10),
      rate,
      debug: o.debug,
    });
  } catch (e) {
    log(`launcher error ${e.message}`);
  }
  // a recording in every case, so the far end's judge says what it lacks
  fs.writeFileSync(o.rec, r.wav ? Buffer.from(r.wav, 'base64') : emptyWav(rate));
  if (srv) srv.close();
  if (!browser) return 2;
  await browser.close().catch((e) => log(`launcher error ${e.message}`));
  return r.ok ? 0 : 1;
}

main().then(
  (code) => process.exit(code),
  (e) => {
    process.stdout.write(`launcher error ${e.stack}\n`);
    process.exit(2);
  },
);
