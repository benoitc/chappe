# Record a call with SIPREC

SIPREC (RFC 7866) sends a call's audio to a recording server: chappe, as
the session recording client (SRC), opens a recording session (RS) to the
server (SRS) with one stream per party and metadata (RFC 7865) that says who
is on the call. You need it when the recordings live in a recorder of
their own (enki_vox, a vendor recorder), or when chappe itself is that
recorder and writes each stream to the recording store.

## Record an anchored call

The call's media must go through rtpengine (`media => anchor`), since each
party is tapped there. Start the recording with the call's handle:

```erlang
chappe_sip:invite(fun(Req, Res) ->
    {ok, #{b2b := B2b} = Legs} =
        chappe_sip:create_b2bua(Req, Res, <<"sip:bob@10.0.0.20">>, #{media => anchor}),
    {ok, Rec} = chappe_sip_siprec:start(B2b, <<"sip:srs@10.0.0.30">>, #{}),
    chappe_sip_b2b:relay(Legs)
end).
```

`start/3` returns once the recording runs; the SRS answers later. The
caller of `start/3` owns the recording and gets every step:

```erlang
receive
    {chappe_sip_siprec, Rec, {started, #{call_ref := Ref, srs := Srs}}} -> ok;
    {chappe_sip_siprec, Rec, {stopped, #{reason := Why}}} -> {error, Why}
end.
```

Give `default` instead of a URI to use the `siprec_srs` setting.

## What the recording server gets

- An INVITE with `Contact: <...>;+sip.src` and `Require: siprec`.
- A `multipart/mixed` body: an SDP offer with one `a=sendonly` m-line per
  party, each with its `a=label` (the caller is `1`, the callee `2`), and an
  `application/rs-metadata+xml` part with `Content-Disposition:
  recording-session`.
- Metadata naming the call as one session, carrying chappe's `call_ref`
  (element `call-ref` in the namespace
  `https://github.com/benoitc/chappe/ns/recording`), the participants
  (leg A's From, leg B's To) and who sends and receives each stream.

A recorder built on RFC 7866 alone may only know the media type
`application/rs-metadata`. Send it that name:

```erlang
{ok, Rec} = chappe_sip_siprec:start(B2b, Srs, #{legacy_content_type => true}).
```

## Record in HD

You need nothing to turn it on. For each party, the recording looks at the
first codec its leg agreed on (`codecs` in `chappe_sip_b2b:info/1`: what
the party last sent, cut to what it was sent, so a hold that re-offers
every codec changes nothing), telephone-event and comfort noise aside:

- **A wideband party** (G.722, or a clock of 16000 or more: Opus,
  L16/16000) is offered to the recording server as L16 at 16 kHz and
  PCMU. A server that takes L16 records it at 16 kHz; one that takes
  G.711 alone answers PCMU and records it at 8 kHz, as before.
- **Any other party** is offered PCMU alone, so a PCMU call is never
  stored as 16 kHz audio of an 8 kHz call.
- **A party change decides again** for the new party: a caller moved into
  a 16 kHz room has the room side offered as L16 from then on.

rtpengine converts each party's codec to what the server answered, so the
taps need an rtpengine with L16 (tested with 26.3.1.4). One without it
(11.5) skips L16 in the tap's transcode list and offers PCMU, so the
party is recorded at 8 kHz as before. Give your own
`codec` to choose the tap's codecs yourself; it always wins:

```erlang
%% 8 kHz for every party, whatever its codec
{ok, Rec} = chappe_sip_siprec:start(B2b, Srs, #{
    codec => #{transcode => [<<"PCMU">>]}
}).
```

## Pause, resume, stop

```erlang
ok = chappe_sip_siprec:pause(Rec),   %% re-INVITE, every stream a=inactive
ok = chappe_sip_siprec:resume(Rec),  %% re-INVITE, a=sendonly again
ok = chappe_sip_siprec:stop(Rec).    %% BYE, then stopped
```

While paused, the taps are removed from rtpengine, so no media leaves.
The recording also ends, with a BYE, when the call ends (`call_ended`),
when the owner exits, or when the SRS sends BYE (`srs_bye`).

## Party changes

When the call's leg B is replaced (`chappe_sip_b2b:replace_b/3`, a
transfer), the recording taps the new party on the same stream and
re-INVITEs the SRS with metadata where the old callee has its
`disassociate-time` and the new one is associated. The owner gets
`updated`. Call `chappe_sip_siprec:update/1` to check the parties again
yourself.

An UPDATE from the SRS asking for a snapshot is answered 200 and followed
by a re-INVITE with a full snapshot; the owner gets `snapshot`.

## Digits on a recorded call

rtpengine 26.3.1.4 drops a party's audio from the recording after each
RFC 4733 digit the party sends, when the tap converts that party's codec
(a G.722 or Opus party recorded as L16 or PCMU, a PCMA party recorded as
PCMU). The call itself keeps its audio. You need this section when
callers enter digits on a recorded call: a PIN, an IVR menu.

SIPREC of calls that carry RFC 4733 digits requires rtpengine's
`--dtmf-no-suppress` option (or `dtmf-no-suppress = true` in
`rtpengine.conf`), as the chappe_mrf lab and the demo set it:

```sh
rtpengine --dtmf-no-suppress ...
```

Without it, the recording of that party stops after each digit for up to
80000 RTP timestamp units: until the party's next digit starts, or until
its RTP clock has run 80000 units past the start of its last digit. That
is 10 s on G.722 (an 8000 Hz clock), 5 s on L16/16000, 1.7 s on Opus. A
party change does not cut it short: the recording keeps the tap of the
party that stays. A tap the server answers in the party's own codec (PCMU
to PCMU) decodes nothing and is not affected.

The upstream bug, for the record: `packet_dtmf_event()` in rtpengine's
`daemon/codec.c` ends a digit once per media (`media->dtmf_ts`), in the
first sink, the call's own leg. Every other sink of that party, the tap
among them, returns before it clears its own `dtmf_start_ts`, and
`packet_decode()` drops that sink's decoded audio while it is set. The
rtpengine log (`--log-level-core=7 --log-level-transcoding=7`) shows one
`DTMF event packet: ... end 1` per digit where every other event packet
shows twice, then `Resetting decoder DTMF state due to TS discrepancy`
once the 80000 units have passed.

## Keep metadata back

RFC 7865 lets the SRC limit what it sends. Name the parties as you want
them recorded, and drop what the recorder must not see:

```erlang
{ok, Rec} = chappe_sip_siprec:start(B2b, Srs, #{
    participants => #{a => #{aor => <<"sip:agent-7@example.com">>, name => <<"Agent">>}},
    metadata => #{names => false, call_ref => false}
}).
```

`aors => false` sends `sip:anonymous@anonymous.invalid` for every party.

## Record a conference room

A chappe_mix room is recorded as one participant whose one stream is the
whole mix:

```erlang
{ok, Rec} = chappe_sip_siprec:start({room, <<"room-42">>}, Srs,
                                    #{call_ref => RoomRef}).
```

The room must be up; the recording joins it as a sendonly leg and never
creates it, and that leg does not keep the room up. When the last party
leaves (or the room's owner exits) the room ends, and the recording ends
with it: a BYE to the SRS and `stopped` with reason `room_ended`.

The leg offers the room's own format: G.711 for an 8 kHz room, L16/16000
for a 16 kHz room (`rate => 16000`). chappe's own recording server takes
L16 and stores the mix at 16 kHz. A server that takes G.711 alone has no
stream it can take and refuses the session (chappe's: 488 and
`{error, no_streams}`), so the owner gets `stopped` with
`{rejected, 488}`. The room and its parties go on.

## Be the recording server

On a route that takes `siprec`, `chappe_sip_siprec_srs:serve/3` answers
the RS, receives each stream and writes it to the recording store:

```erlang
ok = chappe_sip:handle(<<"INVITE">>, fun(Req, Res) ->
    case chappe_sip_siprec_srs:serve(Req, Res, #{store => default}) of
        {ok, Srs} -> chappe_sip_siprec_srs:run(Srs);
        {error, not_recording_session} -> chappe_sip_res:send(Res, 403);
        {error, _} -> ok
    end
end, #{option_tags => [<<"siprec">>]}).
```

Each stream becomes one recording of the store, under the `call_ref` from
the metadata, with the stream's senders as its parties. `store => default`
is the `siprec_store` setting, `chappe_audio_store` of the chappe_audio
app, which must run on this node (a stream it cannot open is refused with
port 0); find the recordings with `chappe_audio_store:find(CallRef)`. Any
module with its `open/2`, `write/2` and `close/2` works. To take
the audio yourself, give `sink => Pid` instead: the process gets
`{chappe_sip_siprec_rtp, Stream, {audio, Pcm}}`, 16-bit little-endian PCM.

### Choose the codecs

`codecs` lists what the server takes, in order of preference: `l16`,
`pcmu`, `pcma`. Each stream is answered with the first of them that it
offers: L16 alone (mono, at the rate of its `a=rtpmap`, 16 kHz for an HD
call), or G.711 with each law of `codecs` it offers. The recording is at
the stream's rate.

| Sink | Default `codecs` | What you get |
|---|---|---|
| `store => _` | `[l16, pcmu, pcma]` | 16 kHz files for an HD call, 8 kHz for a G.711 one |
| `sink => Pid` | `[pcmu, pcma]` | 8 kHz G.711, as before, unless you ask for `l16` |

Keep a store at 8 kHz for every call:

```erlang
{ok, Srs} = chappe_sip_siprec_srs:serve(Req, Res, #{
    store => default,
    codecs => [pcmu, pcma]
}),
chappe_sip_siprec_srs:run(Srs).
```

A process that takes L16 hears each stream's format before its audio,
G.711 streams and streams that start over included:

```erlang
{ok, Srs} = chappe_sip_siprec_srs:serve(Req, Res, #{
    sink => self(),
    codecs => [l16, pcmu, pcma]
}),
receive
    {chappe_sip_siprec_rtp, Stream, {format, #{rate := Rate, channels := 1}}} ->
        Rate
end.
```

A codec it does not know (`g722`, an empty list) is `{error, badarg}`, and
the INVITE gets 500.

The server's RTP receivers run under the chappe_audio application, an
optional dependency of chappe_sip: without it running on the node, every
stream is refused 488 and `serve/3` returns `{error, no_audio}`.

A stream the server cannot take (not PCMU or PCMA, past `max_streams`, no
free port) is answered with port 0. When no stream is left, `serve/3`
refuses the INVITE with 488 and returns `{error, no_streams}`, so you never
hold an empty session. Its Warning says why: 305 (Incompatible media
format) when the audio came in no codec the server takes or found no port,
304 (Media type not available) when no audio came, 302 when the streams
were SRTP it cannot take (`{error, srtp}`, see below).

`run/1` carries the session until the BYE and answers the client's
re-offers (see below). It hands the metadata of each request it accepts
(a party change, a pause) to the notify process (`notify => Pid`, else the
sink):

```erlang
receive
    {chappe_sip_siprec_srs, Dialog, {metadata, Doc}} ->
        chappe_sip_siprec_meta:senders(Doc);
    {chappe_sip_siprec_srs, Dialog, {stopped, _Why}} ->
        done
end.
```

### When the client re-offers

You do nothing: `run/1` answers each re-INVITE, and each UPDATE with an
SDP offer, with one m-line per offered stream (RFC 3264). What the client
changes, and what the server does:

- **Pause and resume.** A paused stream keeps its receiver and is answered
  `a=inactive`; it is answered `a=recvonly` again when the client resumes.
- **A stream added.** It gets a receiver of its own, or port 0 past
  `max_streams`.
- **A stream removed** (port 0). Its receiver stops and the answer keeps
  port 0.
- **Fewer m-lines than the session.** Refused 488; the session stays as it
  was.
- **The sender moves** (another address or port). The receiver learns the
  new source as at the start, and drops packets from the old one for 1 s.
  With `rtp_source => learn` too: a party change re-taps the party in
  rtpengine, which then sends from another port.
- **Another codec at the same rate** (G.711 laws, L16 on another payload
  type). The stream keeps its receiver and its recording, and the answer
  follows the offer's formats in its order.
- **A codec of another rate** (L16/16000 to PCMU). The stream closes its
  recording and opens a new one on a new receiver. With `notify => Pid`,
  that process gets
  `{chappe_sip_siprec_srs, Dialog, {restarted, #{label, pid, format}}}`;
  a sink alone is not told.
- **No codec of `codecs` left.** The stream stops (port 0).
- **RTP to SRTP, or back** (RTP/AVP to RTP/SAVP). The stream starts over as
  a new one, with a new recording.
- **SRTP in a re-offer.** Keys are taken only when the request that carries
  them came over TLS or WSS, judged per request, not on the INVITE's
  transport; otherwise the stream stops (port 0), even when the key is
  unchanged. `keys_over_tls => false` turns this check off.
- **`a=rtcp-mux` added or dropped**, or `a=rtcp` moved. The receiver
  restarts with the new RTCP plan.
- **UPDATE.** An UPDATE with SDP gets SDP in its 200; one with the metadata
  alone gets an empty 200. A re-INVITE with no offer gets the current SDP.

The full rules are in the [SIPREC design](../design/siprec.md#run1).

### Bind the receivers to a port range

Each stream's receiver binds any free UDP port by default. Behind Docker or
a NAT that forwards only a range, give `rtp_ports`, and advertise the
address the client reaches:

```erlang
{ok, Srs} = chappe_sip_siprec_srs:serve(Req, Res, #{
    store => default,
    ip => {0, 0, 0, 0},
    advertise => <<"203.0.113.7">>,
    rtp_ports => {40000, 40100}
}),
chappe_sip_siprec_srs:run(Srs).
```

Each stream takes a free port of the range, starting at a random one and
skipping the ports in use. A stream that finds none is refused with port 0,
as a stream the server cannot take. To set it once for every recording
server of the node, use the `siprec_rtp_ports` setting (see
[configuration](../configuration.md)); `rtp_ports` overrides it. A range
that is not `{Min, Max}` with `0 < Min =< Max < 65536` is
`{error, badarg}`, and the INVITE gets 500.

A stream whose offer has `a=rtcp-mux` takes one port, its RTCP on the RTP
port. Any other stream takes two, an even port for RTP and the one above it
for RTCP (RFC 3550 11), so the range needs that pair free. Size the range
for `max_streams` times the sessions you serve at once, twice over for
clients that do not mux RTCP.

### RTCP from the recording server

You need nothing to turn it on: each stream reads the client's RTCP and
sends it receiver reports (RFC 7866 8.1.1), so the client learns what the
server loses.

- An offer with `a=rtcp-mux` gets `a=rtcp-mux` back, and RTCP stays on the
  RTP port (RFC 5761).
- Without it, RTCP goes to the port above the RTP port. The answer says
  nothing about it, as that is the default. When the offer's `a=rtcp`
  names another port or address (RFC 3605), the reports go there until the
  client's own RTCP arrives; then they go back where it came from
  (symmetric RTCP).
- Every stream of one recording session carries the same random CNAME
  (RFC 7022), so the client can tie them together.
- On an SRTP stream the reports are SRTCP under the key of the server's own
  `a=crypto` line. A re-INVITE that changes the client's key gets a new
  server key, and the reports follow it.
- A re-INVITE that adds or drops `a=rtcp-mux`, or moves `a=rtcp`, on a
  stream restarts that stream's receiver on a new port, as a change of
  profile does; its recording starts again, and a `notify` process gets
  `restarted`.

Read what a stream heard from its source:

```erlang
#{streams := [#{pid := Stream} | _]} = Srs,
#{rtcp_sent := _, rtcp_received := _, sources := _} =
    chappe_audio_rtp:stats(Stream).
```

## Keep the recording as secure as the call

RFC 7866 12 asks the recording session to be at least as secure as the
call. You get that by default:

- A call with a leg over TLS is recorded only to a `sips:` (or
  `;transport=tls`) recording server. A plain one is refused before any
  INVITE leaves:

```erlang
{error, {insecure_srs, tls}} =
    chappe_sip_siprec:start(B2b, <<"sip:srs@10.0.0.30">>, #{}),
{ok, Rec} = chappe_sip_siprec:start(B2b, <<"sips:srs@10.0.0.30">>, #{}).
```

- A call with an SRTP leg has every tap offered as `RTP/SAVP`, with keys
  rtpengine makes for the recording (not the call's). A recording server
  without SRTP refuses the streams and the recording stops. So does
  chappe's own recording server when the keys reach it over plain SIP:
  record SRTP calls to a `sips:` SRS.

When the recording server sits on a network you trust, lift both with
`allow_downgrade => true`.

As the recording server, each stream takes RTP only from the address the
client's SDP gives for it, latched to the first source there; give
`rtp_source => learn` for a client behind a NAT that writes its private
address.

### Take SRTP as the recording server

`serve/3` takes `RTP/SAVP` and `RTP/SAVPF` streams keyed with SDES
(RFC 7866 12.2), and decrypts them itself: no rtpengine is needed on the
receive side. You need nothing in your handler, but the keys must come over
TLS: RFC 4568 8.3 requires the SDP that carries them to be encrypted, so an
SRTP stream offered over UDP, TCP or plain WebSocket is rejected with port
0, even to a `sips:` URI, and the offer gets 488 when no stream is left. Point your
recording client at a `sips:` URI over TLS (or WSS). On a network you trust, take keys over
plain SIP with `keys_over_tls => false`:

```erlang
{ok, Srs} = chappe_sip_siprec_srs:serve(Req, Res, #{
    store => default,
    keys_over_tls => false
}),
chappe_sip_siprec_srs:run(Srs).
```

For each secure stream the server takes the first `a=crypto` line it
supports, answers it with a line of its own (the same tag and suite, a key
of its own that protects only its RTCP reports, since it sends no media),
and authenticates,
checks for replay and decrypts each packet before it is decoded. A
re-INVITE with a new key gives the stream the new key.

- Taken: `AES_CM_128_HMAC_SHA1_80` and `AES_CM_128_HMAC_SHA1_32`, the
  `inline` key, one master key with or without a lifetime and an MKI,
  `WSH`, `KDR=0`.
- Refused (the stream gets port 0, and the offer 488 when nothing is
  left): F8, AES-256 and AEAD suites, several master keys, a key
  derivation rate, `UNENCRYPTED_SRTP`, `UNENCRYPTED_SRTCP`,
  `UNAUTHENTICATED_SRTP`, `FEC_KEY`, DTLS-SRTP (`UDP/TLS/RTP/SAVP`).
- Dropped and counted, never decoded: a forged packet, a replayed one, one
  past the key's lifetime, a packet of a fifth SSRC. The stream latches to
  its source only once a packet authenticates. The first drop is logged,
  then one line per 10 s; read the counters with
  `chappe_audio_rtp:stats/1`:

```erlang
#{streams := [#{pid := Stream} | _]} = Srs,
#{packets := _, failed := _, replayed := _} =
    chappe_audio_rtp:stats(Stream).
```

### What is encrypted where

| Path | Protected by | Notes |
|---|---|---|
| The call's signalling | TLS on each leg that uses it | the recording needs a `sips:` SRS when a leg is TLS |
| The call's media | SRTP, in rtpengine | chappe never touches it |
| The RS signalling, client to server | TLS when the SRS URI is `sips:` | it carries the metadata and, with SRTP, the keys |
| The RS media | SRTP, encrypted by rtpengine with keys of the recording, decrypted by chappe's SRS | a different key from the call's (RFC 7866 12.2) |
| The recording at rest | nothing in chappe | the store module decides |

TLS keeps the SDES keys secret on the way, which is why the server takes
them only over TLS unless you say otherwise. SRTP keeps the audio secret
and authentic between rtpengine and the SRS: a packet nobody keyed is
dropped.

## Run it from another node

The recording runs on the node that holds the call; `start/3` can be
called from any node with the call's `b2b` handle (from
`chappe_sip:calls/1`), and the events reach the caller there.

```erlang
{ok, #{b2b := [B2b]}} = chappe_sip:calls(#{call_ref => Ref}),
{ok, Rec} = chappe_sip_siprec:start(B2b, Srs, #{}),
{ok, #{siprec := [Rec]}} = chappe_sip:calls(#{call_ref => Ref}).
```

## Notes

- A recording server that does not answer within `answer_timeout` (default
  `siprec_answer_timeout_ms`, 10 s) gets a CANCEL, or a BYE when it was a
  re-INVITE, and the owner `stopped` with `{srs, timeout}`.
- One call has at most `siprec_max_per_call` recordings (2); one more is
  `{error, too_many}`.
- A recording that crashes sends no event: monitor `Rec`. Its RS dialog
  sends the BYE, the call's media session removes its rtpengine taps, and
  the call goes on.
- RFC 7866 6.1.2 asks the SRC to tell the parties they are recorded.
  chappe sends no `a=record`: play a prompt (chappe_mrf, rtpengine play) or
  rely on an agreement.
- Each tap is transcoded by rtpengine (to PCMU, or L16 and PCMU for a
  wideband party) unless `codec` says otherwise, which needs an rtpengine
  built with transcoding, and with L16 for HD (26.3.1.4 has it; 11.5, the
  Ubuntu 24.04 package, has none).
- A one-party tap names its party with rtpengine's `from-tag` string, not a
  one-item `from-tags` list: rtpengine 26.3 changes `--` to `=` in the
  items of that list, so a tag holding `--` is not found there.

## Where it lives

- Modules: `chappe_sip_siprec` (the client), `chappe_sip_siprec_peer`
  (what the recording server sends in the client's dialog),
  `chappe_sip_siprec_meta` (metadata), `chappe_sip_siprec_srs` (the
  server side), `chappe_sip_siprec_srs_stream` (one recorded stream),
  `chappe_audio_rtp` (its receiver), `chappe_audio_rtcp` (the receiver's
  RTCP reports), `chappe_audio_srtp` (SRTP decryption, in chappe_audio),
  `chappe_sip_sdes` (`a=crypto` lines), `chappe_sip_multipart`.
- Tests: `chappe_sip_siprec_SUITE` (the RTCP cases are `server_rtcp_mux`,
  `server_rtcp_port` and `server_srtcp_report`; HD: `server_takes_l16`,
  `server_codecs`, `server_sink_gets_format`, `server_reoffer_changes_rate`,
  `hd_party_offered_l16`, `retap_after_move_offers_l16`,
  `room_16khz_recorded`), `chappe_sip_siprec_meta_tests`,
  `chappe_sip_siprec_tap_tests`, `chappe_audio_srtp_tests`,
  `chappe_audio_rtp_SUITE`, `chappe_audio_rtp_tests` (L16),
  `chappe_sip_sdes_tests`, `chappe_sip_siprec_live_SUITE` (`make interop`;
  HD: `hd_call_recorded`, `l16_call_recorded`).
- Specs: RFC 7866 (updated by RFC 9806), RFC 7865, RFC 6341, RFC 3711,
  RFC 4568, RFC 3550, RFC 5761, RFC 3605, RFC 7022, RFC 3551 (L16). Why a
  16 kHz room is recorded as L16: [decision 0017](https://github.com/benoitc/chappe/blob/main/docs/decisions/0017-chappe-mix-16khz-l16.md). Why chappe decrypts SRTP itself here:
  [decision 0009](https://github.com/benoitc/chappe/blob/main/docs/decisions/0009-srtp-in-erlang.md).
