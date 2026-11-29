# Changelog

All notable changes to chappe_audio, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Breaking

- A fork stream opened without a format now expects 16000 Hz mono, the
  rate chappe_esl forks at by default, instead of 8000 Hz. Before, a fork
  started with both defaults was stored as 8 kHz audio and played at half
  speed. An app that starts an 8 kHz fork without declaring its format
  must now declare a rate of 8000.

### New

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
