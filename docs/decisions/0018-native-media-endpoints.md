# 0018: Native media endpoints in chappe_audio, DSP in chappe_dsp, optional chappe_esl

This record explains how chappe_mrf and demo/sbc run IVR, prompt playback,
streaming TTS injection, DTMF collection, voicemail recording, echo, conference
PIN entry, RFC 4579 REFER dial-out, European/US tone and TTY/TDD/RTT handling,
and fax without FreeSWITCH, while keeping chappe_esl available as an optional
leaf app for deployments that integrate an existing FreeSWITCH fleet.

## Status

Accepted (2026-12-11). Amends [0006](0006-mrf-orchestration-app.md) and
[0014](0014-optional-siblings.md); builds on [0003](0003-leaf-apps.md),
[0004](0004-rtpengine-external.md), [0011](0011-chappe-audio-leaf.md), and
[0012](0012-siprec-srs.md).

## Context

What the repository shows:

- `chappe_sip`, `chappe_mix`, `chappe_audio`, `chappe_rtpengine`, and
  `chappe_cluster` have zero runtime dependency on FreeSWITCH or `chappe_esl`.
- `chappe_mrf` currently lists `chappe_esl` as a mandatory application
  (`apps/chappe_mrf/src/chappe_mrf.app.src`) and uses FreeSWITCH for:
  1. IVR endpoints (`apps/chappe_mrf/src/chappe_mrf_endpoint.erl`: play,
     play_collect, record, record_session, fork_audio, echo, tones).
  2. Conference PIN collection before moving callers into `chappe_mix`
     (`apps/chappe_mrf/src/chappe_mrf_conf_native_join.erl`,
     `apps/chappe_mrf/src/chappe_mrf_conf_pin.erl`).
  3. RFC 4579 REFER dial-out from native `chappe_mix` rooms
     (`apps/chappe_mrf/src/chappe_mrf_conf_refer_dial.erl`), which creates a
     FreeSWITCH endpoint and runs `bridge`.
  4. Tone/fax detection (`detect_tones/2`, `detect_fax/1,2` over `mod_spandsp`),
     and the `fs` (`mod_conference`) fallback backend.
- Operating FreeSWITCH adds container and build overhead and relies either on
  SignalWire's token-gated binary repos or custom MPL 1.1 source builds.
- European deployments (including France) require more than US narrowband voice
  and 45.45-baud Baudot:
  - `PCMA` (A-law) alongside `PCMU` and `L16/16000|48000`.
  - Real-Time Text (RFC 4103 `m=text`, `t140/1000` + `red/1000`) for the
    European Accessibility Act (Directive (EU) 2019/882), ETSI EN 301 549,
    NG112, and France's 114 relay.
  - Legacy PSTN textphones across Europe and North America (ITU-T V.18:
    French V.23/Minitel, EU DTMF text, EDT, V.21, 50-baud and 45.45-baud Baudot).
  - ETSI call-progress tone detection (such as French 440 Hz cadences) and
    G.711/T.38 fax relay, gateway, and termination (`rxfax`/`txfax`).
- Text-to-speech belongs in consuming products (for example `enki_vox` with
  Mistral Voxtral, self-hosted OpenAI-compatible EU voices, or Deepgram), not
  inside `chappe`. Reimplementing multi-language concatenative `mod_say`
  grammar rules and voice packs in `chappe` is out of scope.

## Decision

1. **Pure-Erlang bidirectional RTP endpoint worker in `chappe_audio`
   (`chappe_audio_ep`):**
   - Per [0003](0003-leaf-apps.md) and [0012](0012-siprec-srs.md), media
     sockets live in a leaf app, never in `chappe_sip`.
   - `chappe_audio` remains 100% pure Erlang and Apache-2.0 with no C toolchain
     dependency for Hex users who only need SIPREC or recording.
   - `chappe_audio_ep` is a supervised, one-process-per-endpoint bidirectional
     RTP/AVP worker (`PCMA`, `PCMU`, `L16/16000`, `L16/48000` with 10 ms
     packetization at 48 kHz, plus RFC 4733 `telephone-event`). `rtpengine`
     stays in front for SRTP, DTLS, ICE, and codec transcoding
     ([0004](0004-rtpengine-external.md)).
   - Supports WAV/playlist playback, in-memory binary playback
     (`play_bytes/2`), streaming PCM chunk playback (`push_pcm/3`) with
     barge-in and completion events, tone/silence synthesis (including ETSI and
     French cadences), echo, RFC 4733 DTMF RX/TX, mono/stereo recording to
     `chappe_audio_store` with RMS silence detection, live PCM tap, and a
     per-frame PCM detector hook.
2. **Dedicated DSP leaf app `chappe_dsp` wrapping `libspandsp`:**
   - A separate leaf app (`apps/chappe_dsp/`) dynamically linking LGPL-2.1
     `libspandsp` and `libtiff` (the same license boundary as `sofia-sip` in
     `chappe_sip`), keeping `chappe_audio` pure Erlang and Apache-2.0.
   - Included as a standard dependency of `chappe_mrf` so tone/fax detection
     (`super_tone_rx`, CNG/CED), full auto-probing ITU-T V.18 textphones, and
     Group 3 / T.38 softfax (`rxfax`/`txfax`) work with one codepath and no
     FreeSWITCH.
3. **T.38 relay/gateway and RFC 4103 Real-Time Text:**
   - `chappe_sip` and `chappe_rtpengine` handle mid-call `m=audio` to
     `m=image udptl t38` re-INVITE relay, 488/port-0 fallback, and
     `rtpengine`'s built-in T.38 <-> G.711 gateway (`t38 => [decode | force]`).
   - `chappe_sip` and `chappe_audio` add pure-Erlang RFC 4103 RTT (`m=text`,
     `t140/1000` + `red/1000`).
4. **Backend-agnostic `chappe_mrf` endpoints, native REFER dial-out, native
   PIN, and optional TTS callback:**
   - `chappe_mrf_endpoint` dispatches to `chappe_mrf_ep_native` (default) or
     `chappe_mrf_ep_fs` (when ESL nodes or `backend => fs` are configured).
   - `chappe_mrf_conf_refer_dial:native/4` originates outbound SIP legs via
     `chappe_sip_uac` + `chappe_rtpengine` + `chappe_mix`, preserving the full
     `Referred-By` header.
   - `chappe_mrf_conf_native_join:pin_call/5` runs `chappe_mrf_conf_pin` on
     `chappe_mrf_ep_native` with backend-neutral tone/silence specs.
   - `chappe_mrf:speak/3` accepts an optional product-configured TTS callback
     that feeds WAV/PCM directly into `chappe_audio_ep` with no shared
     recording directory. `say/3` and raw ESL channel commands (`api`,
     `execute`, `set`, `export`, `var`, `vars`) stay FreeSWITCH-only and return
     `{error, unsupported}` on native endpoints.
5. **`chappe_esl` moves to `optional_applications` in `chappe_mrf`:**
   - `chappe_esl` stays a standalone, SIP-free Hex package
     ([0003](0003-leaf-apps.md)).
   - Following [0014](0014-optional-siblings.md), `chappe_mrf` boots cleanly
     without `chappe_esl` loaded.

## Consequences

- SBC, IVR, PIN entry, voicemail, HD/fullband conferences, SIPREC, European and
  US tone/V.18/RTT handling, and fax run on Erlang/OTP 29 + `rtpengine` +
  `libspandsp` with no FreeSWITCH containers, no SignalWire package dependency,
  and no shared recording directory.
- `chappe_audio`, `chappe_mix`, `chappe_rtpengine`, `chappe_cluster`, and
  `chappe_esl` stay pure Erlang and Apache-2.0; LGPL-2.1 C libraries stay
  isolated to `chappe_sip` (`sofia-sip`) and `chappe_dsp` (`libspandsp`).
- Existing `chappe_esl` and `backend => fs` deployments keep working unchanged
  when `chappe_esl` is present.

## Open questions

- Whether `chappe_dsp` runs `libspandsp` as an external C port (isolating
  untrusted PSTN fax/TIFF parsing outside the BEAM address space) or as an
  ASan/fuzz-tested NIF will be settled in the `chappe_dsp` implementation PR.
- Precompiled platform binaries (`linux-x86_64`, `linux-aarch64`,
  `darwin-arm64`) for `chappe_sip` and `chappe_dsp` are deferred until after
  `chappe_dsp` lands.
