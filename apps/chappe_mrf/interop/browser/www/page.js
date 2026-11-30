// Copyright 2026 Benoit Chesneau
// SPDX-License-Identifier: Apache-2.0

// The browser peer's call, in the page. window.peer(o) calls o.target or,
// with no target, registers o.uri and answers the first call, over
// JsSIP's WebSocket transport to o.ws. Its microphone is Chromium's fake
// capture device (the launcher's wav); the processing a browser applies
// to speech (echo cancellation, noise suppression, gain control) is off.
// With o.codecs (mime subtypes, lower case) it offers or answers those
// codecs only; with o.opusBitrate it sends Opus at that rate (Chrome's
// default is 32000). It records the remote stream with WebAudio at o.rate,
// hangs up o.dur seconds after the call is confirmed, and resolves with
// {ok, wav}: the recording as a base64 16-bit mono wav.
//
// Each step goes to window.chappeLog as `<ms> <what>`, ms on the page's
// clock:
//   clock <ms since the epoch>, the page's clock against the wall clock
//   ws connected, ws disconnected <code>, registered,
//   registration failed <cause>
//   state progress | accepted | confirmed | ended <who> <cause> |
//         failed <who> <cause>
//   sdp <local|remote> <offer|answer> <m=, c=, rtpmap, fmtp, candidate,
//       setup>, as received; opus bitrate <bps> far <bps|none>
//   signaling <state>, ice <state>, connection <state>, dtls <state>
//   rec start <rate> <state>, rec stop <samples>
//   codec in <mime>/<clock> packets <n> lost <n>, codec out <mime>/<clock>
//   packets <n>, pair <local> <remote>, transport dtls <state> <cipher>
//   done ok, done error <why>
'use strict';

(function () {
  function log(line) {
    window.chappeLog(`${Math.round(performance.now())} ${line}`);
  }

  // only Codecs, in the browser's order, on every transceiver once an
  // offer or an answer is made
  function prefer(pc, codecs) {
    for (const name of ['createOffer', 'createAnswer']) {
      const orig = pc[name].bind(pc);
      pc[name] = (...args) => {
        const caps = RTCRtpReceiver.getCapabilities('audio').codecs.filter(
          (c) => codecs.includes(c.mimeType.split('/')[1].toLowerCase()));
        for (const t of pc.getTransceivers()) t.setCodecPreferences(caps);
        return orig(...args);
      };
    }
  }

  // the remote stream, from its first track on, at Rate
  function recorder(rate) {
    const ctx = new AudioContext({ sampleRate: rate });
    const chunks = [];
    let proc = null;
    return {
      start(stream) {
        if (proc) return;
        // Chrome renders a remote WebRTC track into WebAudio only while a
        // media element plays it
        const el = new Audio();
        el.muted = true;
        el.srcObject = stream;
        el.play().catch((e) => log(`audio element ${e.name}`));
        const src = ctx.createMediaStreamSource(stream);
        proc = ctx.createScriptProcessor(1024, 1, 1);
        proc.onaudioprocess = (e) => {
          chunks.push(new Float32Array(e.inputBuffer.getChannelData(0)));
        };
        src.connect(proc);
        proc.connect(ctx.destination);
        ctx.resume();
        log(`rec start ${ctx.sampleRate} ${ctx.state}`);
      },
      stop() {
        if (proc) proc.onaudioprocess = null;
        const n = chunks.reduce((a, c) => a + c.length, 0);
        log(`rec stop ${n}`);
        return wav(chunks, n, rate);
      },
    };
  }

  function wav(chunks, n, rate) {
    const buf = new ArrayBuffer(44 + 2 * n);
    const v = new DataView(buf);
    const str = (at, s) => {
      for (let i = 0; i < s.length; i++) v.setUint8(at + i, s.charCodeAt(i));
    };
    str(0, 'RIFF');
    v.setUint32(4, 36 + 2 * n, true);
    str(8, 'WAVE');
    str(12, 'fmt ');
    v.setUint32(16, 16, true);
    v.setUint16(20, 1, true);
    v.setUint16(22, 1, true);
    v.setUint32(24, rate, true);
    v.setUint32(28, 2 * rate, true);
    v.setUint16(32, 2, true);
    v.setUint16(34, 16, true);
    str(36, 'data');
    v.setUint32(40, 2 * n, true);
    let at = 44;
    for (const c of chunks) {
      for (const x of c) {
        v.setInt16(at, Math.round(Math.max(-1, Math.min(1, x)) * 32767), true);
        at += 2;
      }
    }
    const bytes = new Uint8Array(buf);
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) {
      s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    }
    return btoa(s);
  }

  function watch(pc, rec) {
    const dtls = new Set();
    pc.addEventListener('track', (e) =>
      rec.start(e.streams[0] || new MediaStream([e.track])));
    pc.addEventListener('iceconnectionstatechange', () =>
      log(`ice ${pc.iceConnectionState}`));
    pc.addEventListener('connectionstatechange', () =>
      log(`connection ${pc.connectionState}`));
    pc.addEventListener('signalingstatechange', () => {
      log(`signaling ${pc.signalingState}`);
      for (const s of pc.getSenders()) {
        const t = s.transport;
        if (t && !dtls.has(t)) {
          dtls.add(t);
          t.addEventListener('statechange', () => log(`dtls ${t.state}`));
        }
      }
    });
  }

  function sdp(e) {
    for (const l of e.sdp.split(/\r?\n/)) {
      if (/^(m=|c=|a=rtpmap|a=fmtp|a=candidate|a=setup)/.test(l)) {
        log(`sdp ${e.originator} ${e.type} ${l}`);
      }
    }
  }

  // maxaveragebitrate=Bps on the Opus of a remote description, before the
  // browser takes it: Chrome encodes Opus at that rate, 32000 by default.
  // Logs the far end's own (`opus bitrate <bps> far <bps|none>`).
  function opusBitrate(e, bps) {
    const m = e.sdp.match(/a=rtpmap:(\d+) opus\/48000/i);
    if (!m) return;
    const fmtp = new RegExp(`^a=fmtp:${m[1]} ([^\\r\\n]*)`, 'm');
    const rtpmap = new RegExp(`^(a=rtpmap:${m[1]} [^\\r\\n]*)`, 'm');
    const has = e.sdp.match(fmtp);
    const far = has && has[1].match(/maxaveragebitrate=(\d+)/);
    const params = (ps) => ps.split(';').map((p) => p.trim())
      .filter((p) => p && !p.startsWith('maxaveragebitrate='))
      .concat([`maxaveragebitrate=${bps}`]).join(';');
    e.sdp = has
      ? e.sdp.replace(fmtp, (l, ps) => `a=fmtp:${m[1]} ${params(ps)}`)
      : e.sdp.replace(rtpmap, `$1\r\na=fmtp:${m[1]} ${params('')}`);
    log(`opus bitrate ${bps} far ${far ? far[1] : 'none'}`);
  }

  async function stats(pc) {
    const r = await pc.getStats();
    const codec = (id) => {
      const c = id && r.get(id);
      return c ? `${c.mimeType}/${c.clockRate}` : 'none';
    };
    const cand = (id) => {
      const c = id && r.get(id);
      return c ? `${c.candidateType}:${c.address}:${c.port}` : 'none';
    };
    r.forEach((s) => {
      if (s.type === 'inbound-rtp' && s.kind === 'audio') {
        log(`codec in ${codec(s.codecId)} packets ${s.packetsReceived} ` +
          `lost ${s.packetsLost}`);
      } else if (s.type === 'outbound-rtp' && s.kind === 'audio') {
        log(`codec out ${codec(s.codecId)} packets ${s.packetsSent}`);
      } else if (s.type === 'transport') {
        const p = s.selectedCandidatePairId && r.get(s.selectedCandidatePairId);
        if (p) log(`pair ${cand(p.localCandidateId)} ${cand(p.remoteCandidateId)}`);
        log(`transport dtls ${s.dtlsState} ${s.srtpCipher || ''}`);
      }
    });
  }

  window.peer = (o) => new Promise((resolve) => {
    log(`clock ${Date.now()}`);
    if (o.debug) JsSIP.debug.enable('JsSIP:*');
    else JsSIP.debug.disable();
    const rec = recorder(o.rate);
    const media = {
      audio: {
        echoCancellation: false,
        noiseSuppression: false,
        autoGainControl: false,
      },
      video: false,
    };
    const pcConfig = { iceServers: [] };
    const ua = new JsSIP.UA({
      sockets: [new JsSIP.WebSocketInterface(o.ws)],
      uri: o.uri,
      register: !o.target,
      session_timers: false,
      user_agent: 'chappe-browser-peer',
    });
    let session = null;
    let ended = false;
    let guard = null;
    const finish = (why) => {
      if (ended) return;
      ended = true;
      clearTimeout(guard);
      const out = rec.stop();
      log(`done ${why}`);
      ua.stop();
      resolve({ ok: why === 'ok', wav: out });
    };
    const logStats = (pc) => stats(pc).catch((e) => log(`stats ${e.message}`));
    const handlers = {
      peerconnection: (e) => {
        if (o.codecs.length) prefer(e.peerconnection, o.codecs);
        watch(e.peerconnection, rec);
      },
      sdp: (e) => {
        // as it came, then as the browser takes it
        sdp(e);
        if (e.originator === 'remote' && o.opusBitrate) {
          opusBitrate(e, o.opusBitrate);
        }
      },
      progress: () => log('state progress'),
      accepted: () => log('state accepted'),
      confirmed: () => {
        log('state confirmed');
        const pc = session.connection;
        setTimeout(() => logStats(pc), 3000);
        setTimeout(async () => {
          await logStats(pc);
          if (!session.isEnded()) session.terminate();
        }, o.dur * 1000);
      },
      ended: (e) => {
        log(`state ended ${e.originator} ${e.cause}`);
        finish('ok');
      },
      failed: (e) => {
        log(`state failed ${e.originator} ${e.cause}`);
        finish(`error ${e.cause}`);
      },
    };
    guard = setTimeout(() => {
      log('timeout');
      if (session && !session.isEnded()) session.terminate();
      finish('error timeout');
    }, o.timeout * 1000);
    ua.on('connected', () => {
      log('ws connected');
      if (o.target && !session) {
        session = ua.call(o.target, {
          mediaConstraints: media,
          pcConfig,
          eventHandlers: handlers,
        });
      }
    });
    ua.on('disconnected', (e) => log(`ws disconnected ${e && e.code}`));
    ua.on('registered', () => log('registered'));
    ua.on('registrationFailed', (e) => {
      log(`registration failed ${e.cause}`);
      finish(`error registration ${e.cause}`);
    });
    ua.on('newRTCSession', ({ originator, session: s }) => {
      if (originator !== 'remote') return;
      if (session) {
        s.terminate({ status_code: 486 });
        return;
      }
      session = s;
      for (const [ev, f] of Object.entries(handlers)) s.on(ev, f);
      s.answer({ mediaConstraints: media, pcConfig });
    });
    ua.start();
  });
})();
