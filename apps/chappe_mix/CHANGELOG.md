# Changelog

All notable changes to chappe_mix, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Fixed

- `chappe_mix_session` now divides compound RTCP packet sizes by the number
  of distinct reporting SSRCs when updating `avg_rtcp_size` (RFC 8108
  Section 5.3.1).

## [0.2.0] - 2026-12-15

### New

- Opt-in 48 kHz fullband rooms (`rate => 48000`): every leg speaks `L16/48000`
  and each 20 ms tick is split into two 10 ms (960-byte) RTP packets so every
  UDP datagram stays under the 1500-byte MTU, allowing rtpengine to open
  libopus in 48 kHz hybrid fullband mode. `telephone-event` runs at 48000 Hz,
  and `prefill_shrink` defaults to `true` as at 16 kHz.
- A lost packet, or one that comes too late to play, no longer plays as
  silence once the room knows it is missing: the room repeats the
  caller's last 20 ms, fading it out over 60 ms, and fades the audio back
  in when it returns. This covers callers rtpengine passes through as they
  came and callers it transcodes, as every caller of a 16 kHz room is.
  Pauses in a caller's talk, comfort noise and keypad tones are left as
  they were, and so is a room with no packet lost. A call's first lost
  packet may still play as silence, and on a caller that has lost
  packets a pause may start with up to 60 ms of fade. Each leg now
  reports how many of its frames were concealed, next to the ones lost
  or late.
- HD rooms: a room can mix at 16 kHz instead of 8 kHz, so callers on
  G.722 or Opus keep the band above 3.4 kHz. The mixer then exchanges
  16-bit linear audio (L16) with rtpengine, which converts each caller's
  codec to it and back. rtpengine needs the L16 codec: the labs test
  26.3.1.4, 11.5 (Ubuntu 24.04's package) has none, and upstream releases
  have it from 13.4.1.1 on. Taps of such a room carry
  16 kHz audio, and DTMF events use the 16 kHz clock.
- A room's statistics, leg list and taps report its rate.

### Changed

- A room's rate is fixed when it starts: a leg cannot move to a room of
  another rate, and a G.711 leg cannot join a 16 kHz room directly
  (rtpengine converts it). An 8 kHz room mixes exactly as before.
- A 16 kHz room gives back 20 ms of a caller's delay that the caller's
  audio no longer needs. After most single lost packets rtpengine sends
  the rest of the caller's audio 20 ms late, and the room kept 20 ms
  more of it buffered for the rest of the call. Now, when for 10 s every
  packet of a caller has come at least 20 ms before it plays, the room
  skips 20 ms of that caller's audio, once, and plays it 20 ms sooner
  from then on. A caller whose audio still comes unevenly keeps the
  20 ms. One that is late less often than once in 10 s gets it back and
  loses it again, each time with a 20 ms gap and 20 ms skipped. An 8 kHz
  room keeps its delay as before unless it asks for this, and then
  follows the same rule.

### Breaking

- An 8 kHz room refuses a leg that names a payload type: G.711 always
  goes on its standard one. Before, the setting was ignored.
- A leg whose DTMF payload type is its audio payload type is refused, when
  it opens and when its far end changes. Before, every such packet was
  taken as audio and the digits were lost.

### Fixed

- A burst of lost packets made a caller late for the rest of the call.
  The room took the packet after the burst for a late one and waited a
  frame more from then on; on a G.711 caller it also played the lost
  time again as silence and, after two or more lost, dropped the next
  20 ms of speech. The lost time is now skipped and counted as lost, and
  a burst of 20 ms packets adds no delay. A packet that arrives after the
  burst it was reordered behind is dropped.
- A caller that filled a pause with comfort noise or keypad tones got
  extra silence after the pause, 20 ms for each of those packets, and
  could lose the first 20 ms of what it said next. The pause now plays
  once, the audio after it whole, and those packets no longer count as
  lost.
- A room given an `ssrc_draw` function that only returned SSRCs already
  in use hung when a leg joined or an SSRC collided: it asked for another
  one forever. It now asks 16 times, then picks a free SSRC itself.
- A quiet pause right after a loss, or a pause whose comfort noise packet
  rtpengine swallowed, could misclassify the pause as loss and carry over
  an extra concealed tick. The dry-run bound now accounts for the buffered
  depth symmetrically.

## [0.1.0] - 2026-11-23

### New

- Needs Erlang/OTP 29.1.2 or later: earlier OTP 29 releases let a TLS 1.3
  server be impersonated (CVE-2026-89422) or a resumed session skip
  authentication (CVE-2026-105236).
- A new app: a G.711 RTP conference mixer in your node, one process per
  room, each party hearing everyone but itself, with gain control, RFC 4733
  digits, talker events and leg roles. rtpengine in front handles SRTP and
  transcoding.
- A room owned by a conference process outlives its first caller, and
  parties can be moved between rooms safely.
- A tap hands the decoded audio of a party or the room to a process.
- Legs carry the call's reference in their events.
- A late packet from a party that has just said goodbye is not mixed back
  in, while a party that goes on sending, as some phones do on hold and
  unhold, is heard again at once.
