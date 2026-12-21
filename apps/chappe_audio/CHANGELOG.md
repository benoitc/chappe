# Changelog

All notable changes to chappe_audio, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Fixed

- `chappe_audio_rtcp` and `chappe_audio_rtp_rtcp` now compute interarrival
  jitter across RTP clock-rate changes on the same SSRC using the previous
  packet's clock rate (RFC 7160 Section 4.3), and divide compound RTCP
  packet sizes by the number of distinct reporting SSRCs when updating
  `avg_rtcp_size` (RFC 8108 Section 5.3.1).
- `chappe_audio_rtp` and `chappe_audio_rtp_rtcp` now time out silent RTCP
  members after 5*Td (at least 25 s) and inactive senders after 2*Td on each
  report interval (RFC 3550 Section 6.3.5), and resolve SSRC collisions by
  sending an RTCP BYE for the old SSRC, choosing a non-colliding random SSRC,
  and dropping looped packets from conflicting addresses (RFC 3550 Section
  8.2).
- `chappe_audio_dtmf` and `chappe_audio_ep` now cap queued outbound RFC 4733
  DTMF digits at `dtmf_max_queue` (default 64, checked before allocating
  input iodata, returning `{error, buffer_full}` on overflow) and cap
  `duration_ms` and `gap_ms` at 5000 ms.
- WebSocket listener acceptors now run as supervised temporary children
  (`chappe_audio_acceptor` under `chappe_audio_acceptor_sup`) monitoring
  their listener, recovering transparently on acceptor crash and exiting
  cleanly on listener shutdown or crash.

## [0.2.0] - 2026-12-15

### Breaking

- A fork stream opened without a format now expects 16000 Hz mono, the
  rate chappe_esl forks at by default, instead of 8000 Hz. Before, a fork
  started with both defaults was stored as 8 kHz audio and played at half
  speed. An app that starts an 8 kHz fork without declaring its format
  must now declare a rate of 8000.

### New

- Native bidirectional RTP endpoints (`chappe_audio_ep`): play WAV files,
  playlists, in-memory buffers and streaming PCM chunks, synthesize tones
  and silence (including ETSI and French cadences), exchange RFC 4733
  DTMF digits, record mono or stereo audio to the recording store with
  silence detection, echo incoming audio, tap live PCM frames and attach
  a per-frame detector hook over PCMA, PCMU, L16/16000 and L16/48000 (two
  10 ms RTP packets per 20 ms tick at 48 kHz).
- Pure-Erlang RFC 4103 Real-Time Text (`chappe_audio:rtt/1`,
  `chappe_audio_rtt`, `chappe_audio_rtt_codec`): sends and receives T.140
  UTF-8 text over RFC 2198 RED redundancy on UDP RTP with 300 ms / 30 cps
  pacing, trailing redundancy flushes (RFC 4103 section 5.2), lossless
  recovery within the redundancy window and `U+FFFD` loss markers.
- The RTP receiver decodes 16-bit linear audio (L16) at the rate its SDP
  gives, 16 kHz for an HD call, besides PCMU and PCMA. A process that takes
  its audio is told the rate before the first frame, and a payload that
  holds half a sample is dropped. Its RTCP reports give the jitter of a
  16 kHz stream in that stream's own clock.

## [0.1.0] - 2026-11-23

### New

- Needs Erlang/OTP 29.1.2 or later: earlier OTP 29 releases let a TLS 1.3
  server be impersonated (CVE-2026-89422) or a resumed session skip
  authentication (CVE-2026-105236).
- A new app. It receives the audio FreeSWITCH forks over WebSocket (from
  mod_audio_fork or mod_audio_stream), checks the path and a token, and
  hands each stream to your process. A listener can sit under your own
  supervisor.
- A recording store: WAV files with JSON metadata by default, or your own
  store. Recordings in progress are hidden, a call's recordings are found by
  its reference from any node, and old ones are swept, on one node for a
  shared store.
- The RTP and SRTP receiver used by the SIPREC recording server. It follows
  a sender that moves mid-stream and can take part in RTCP (off by
  default), with its departures from RFC 3550 listed in the compliance
  matrix. A packet that arrives late, after its sender said goodbye, is
  counted against that sender instead of restarting its statistics, while
  a sender that keeps sending new audio is heard again at once.
