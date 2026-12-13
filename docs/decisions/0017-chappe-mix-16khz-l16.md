# 0017: a chappe_mix room runs at 8, 16, or 48 kHz, on L16 at 16 and 48 kHz

This record explains how chappe_mix mixes wideband (HD) audio while it stays
codec-free, and what a room's rate fixes. Read it before you add a rate, a
codec, or a way to change a room's rate, or when you choose between a native
and an `fs` room for HD callers.

## Status

Accepted (the maintainer's decision, 2026-10-02 and 2026-11-24; SIPREC of
a 16 kHz room, 2026-11-29; opt-in 48 kHz fullband rooms, 2026-12-11). Amends
[0005](0005-chappe-mix.md), whose mixer was G.711 only.

## Context

- Callers speak Opus, G.722, PCMU or PCMA. An 8 kHz G.711 room takes the
  band above 3.4 kHz away from every one of them, even when two HD phones
  talk.
- rtpengine already sits in front of every mixer leg to transcode and to
  terminate SRTP ([0004](0004-rtpengine-external.md)). Upstream tags have
  an L16 RTP codec from mr13.4.1.1 on (mr13.3.1.1 has none). The one
  version tested, the lab's mr26.3.1.4, converts Opus and G.722 callers to
  and from `L16/16000` with `codec => #{mask => [<<"all">>], transcode =>
  [<<"L16/16000/1">>, <<"telephone-event/16000">>]}` on the offer toward
  the mixer (`apps/chappe_mix/test/audit/ATTEMPTS.md`, "the L16 gate").
  Ubuntu 24.04's 11.5.1.18 has no L16.
- The band check of the test tone helper (`chappe_mix_test_tone:band_check/3`)
  tells a 16 kHz path from one that went through 8 kHz: G.722 and Opus pjsua
  calls pass it, PCMU fails, and a FreeSWITCH `wideband` room passes it.
- The 8 kHz byte mix is measured and tuned (`PERF.md`); its bytes must not
  move.

## Decision

- The mixer stays codec-free. rtpengine converts every caller to and from
  the room's format.
- A room's rate is fixed when it starts: `rate => 8000` (default, the G.711
  byte mix, unchanged), `rate => 16000` (default HD rate: every leg L16 at
  16 kHz on a dynamic payload type, a linear mix), or `rate => 48000` (opt-in
  fullband: every leg L16 at 48 kHz with `a=ptime:10`, split into two 960-byte
  10 ms packets per 20 ms tick to stay under the 1500-byte MTU, so rtpengine
  encodes Opus in 48 kHz hybrid fullband mode). Any other value is
  `{error, {bad_option, rate}}`.
- The format facts of a rate live in one module, `chappe_mix_fmt`: samples
  per frame, octets per sample, silence, payload type, PCM.
- In `chappe_sip_media`, the join that creates a room sets its rate; a join
  asking another rate gets `{error, {rate_mismatch, Rate}}`.
  `chappe_sip_media:mixer_params/2` gives the rtpengine flags for each side.
- In chappe_mrf, a native room takes `rate => 16000` or `rate => 48000`, and
  asking a running room for another rate than its own gets
  `{error, {rate_mismatch, Rate}}`; an `fs` room refuses `rate`
  (`{error, {unsupported, rate}}`) and gets 16 kHz from its mod_conference
  profile (`profile => <<"wideband">>`).
- A 16 kHz room needs an rtpengine with L16: tested on mr26.3.1.4;
  11.5.1.18 has none; upstream tags have it from mr13.4.1.1 (not tested).
- SIPREC of a 16 kHz room sends the room's own format, L16/16000, to the
  recording server: the recording's leg joins at the room's rate, with no
  rtpengine in front of it. chappe's own recording server
  (`chappe_sip_siprec_srs`) takes L16 and stores the mix at 16 kHz. No
  transcode back to 8 kHz is made.

## Consequences

- An 8 kHz room is the mixer of before, byte for byte:
  `chappe_mix_golden_tests` pins two seeded digests taken on the
  G.711-only mixer, one of the tick's parts and one of the tick itself
  (the packets each leg sends, the taps).
- A 16 kHz room costs more per tick (twice the samples, two octets each)
  and more per leg in rtpengine (a transcode both ways for every caller,
  PCMU ones included). `PERF.md` has the thresholds (the rows set
  2026-11-24) and the first runs, void on a loaded box: the mix at 1.5 to
  1.8 times the 8 kHz one; the rest is to be measured on a quiet box.
- A PCMU caller in a 16 kHz room hears the HD parties through 8 kHz and is
  heard as 8 kHz audio; the others keep their band.
- A room prompt keeps the band of its file: rtpengine encodes a 16 kHz
  file to each member's codec, wideband for G.722 and Opus, 8 kHz for
  PCMU. An 8 kHz file is narrowband for everyone, so HD prompts are
  16 kHz files. rtpengine needs `--audio-player=play-media` to mix the
  prompt with the room's audio; without it a G.722 or Opus member hears
  the prompt garbled.
- A leg moves only between rooms of one rate.
- telephone-event runs at the room's clock: 8000 at 8 kHz, 16000 at 16 kHz,
  48000 at 48 kHz.
- A 48 kHz room closes the G.722 to Opus NISQA gap under 3% burst loss
  (`QUALITY.md`, 2026-12-11) at the cost of 3x samples per tick and ~15 to 20
  ms extra one-way delay from receiving 10 ms packets on a 20 ms mixer tick.
  16 kHz remains the default HD rate; 48 kHz is opt-in.
- A 16 kHz room is recorded at 16 kHz. A recording server that takes
  G.711 alone has no stream it can take and refuses the session (chappe's
  answers 488, `{error, no_streams}`); the room goes on unrecorded. A
  G.711 recording of a 16 kHz room would put rtpengine in front of the
  recording's leg, and needs its own plan if asked.

## Open questions

- Changing a room's rate while it runs (a room that starts at 8 kHz and
  moves up when the second HD caller joins).
- Running 48 kHz rooms on 10 ms mixer ticks to remove the ~15 to 20 ms
  10ms-in-20ms-tick latency offset.
- Room prompts mixed by chappe_mix itself, so that an rtpengine without
  `--audio-player=play-media` plays them clean too.
