# Control a live B2BUA call

Once `create_b2bua/4` has bridged a call, your application can still act on
it: end it with a cause, answer the in-dialog requests the far ends send,
forward DTMF INFO, move leg B to another callee, play music to a party, or
hand the whole call to a process of its own. Read this when the call is up and your service needs to
do more than relay it until a BYE.

## When to use it

- You end calls from your own logic (a billing limit, an operator action).
- Your service answers REFER, MESSAGE or INFO itself instead of letting the
  dialog refuse or accept them.
- You move the caller to another destination (a media server, an agent)
  without the caller seeing a re-INVITE.
- The process that set the call up must stay free, for example to drive a
  FreeSWITCH channel while the call runs.
- A phone lists PCMU before G.722 or Opus and you want it answered in
  wideband.

## Get the call handle

Every control call takes the `b2b` handle that `create_b2bua/4` returns in
its result map. The process running `relay/1,2` answers these calls, so you
call them from another process.

```erlang
{ok, #{b2b := B2b} = Legs} = chappe_sip:create_b2bua(Req, Res, Callee, #{}),
Controller ! {call_up, B2b},
chappe_sip_b2b:relay(Legs).
```

Read what the call is doing:

```erlang
#{media := Mode, hold := #{a := HoldA, b := HoldB}, call_id := CallId} =
    chappe_sip_b2b:info(B2b).
```

## Hang up with a cause

`hangup/2` sends a BYE on both legs, with an RFC 3326 Reason and any extra
headers. `relay/1,2` then returns `{done, hangup}`.

```erlang
ok = chappe_sip_b2b:hangup(B2b, #{reason => <<"Q.850;cause=16">>,
                                  headers => [{<<"X-Why">>, <<"limit">>}]}).
```

## Answer in-dialog requests yourself

Name the requests you want with `requests`, and give a `notify` process.
Each one arrives as `{chappe_sip_b2b, Ref, {request, Leg, Method, Req, Res}}`,
where `Leg` is `a` or `b`. Answer it with `chappe_sip_res:send/3`.

```erlang
{ok, #{b2b := {_, Ref}} = Legs} =
    chappe_sip:create_b2bua(Req, Res, Callee,
                            #{requests => [refer, message], notify => self()}),
{ok, _} = chappe_sip_b2b:relay_async(Legs, #{}),
receive
    {chappe_sip_b2b, Ref, {request, a, refer, ReferReq, ReferRes}} ->
        %% 200, never 202 (RFC 7647 5)
        _ = chappe_sip_res:send(ReferRes, 200, #{reason => <<"OK">>}),
        transfer(ReferReq)
end.
```

The names are `refer`, `info`, `message`, `notify` and `options`. Without a
notify process the call answers them as a dialog does: REFER 603, the
others 200.

## Forward DTMF INFO

`relay_info => true` sends an INFO from one leg (SIP INFO DTMF, RFC 6086) to
the other, and its final response back.

```erlang
chappe_sip:create_b2bua(Req, Res, Callee, #{relay_info => true}).
```

## Run the call in its own process

`relay/1,2` blocks the process that calls it. `relay_async/2` moves both
dialogs and the rtpengine session to a new process and returns the handle at
once, so your handler can go on (to drive a media server on the call, say).
Call it from the process that ran `create_b2bua/4`.

```erlang
{ok, Legs} = chappe_sip:create_b2bua(Req, Res, Callee, #{media => anchor}),
{ok, {_Pid, Ref} = B2b} = chappe_sip_b2b:relay_async(Legs, #{notify => self()}),
drive_media_server(B2b),
receive {chappe_sip_b2b, Ref, {done, Result}} -> Result end.
```

`Result` is what `relay/2` would have returned, such as `{done, a_bye}`.

The call has no owner unless you name one: `owner => Pid` hangs it up when
`Pid` dies. The notify process is never the owner by default, since it is
often the handler that made the call and returns at once.

## Answer a caller in wideband

rtpengine answers an offer with the first codec it can use, so a phone that
lists PCMU before G.722 or Opus gets PCMU even when the other side takes
G.722. Pass `prefer_wideband => true` to put the caller's wideband codecs
first in the offer rtpengine gets.

```erlang
{ok, Legs} = chappe_sip:create_b2bua(Req, Res, Callee, #{
    media => anchor,
    prefer_wideband => true
}).
```

- Wideband means Opus, G.722 and L16 at 16 kHz or more. They keep the
  caller's own order, then the other codecs follow as listed,
  telephone-event and comfort noise included.
- Only the call's first offer is reordered. Re-offers and moves keep the
  codec their party uses (see
  [The caller keeps its codec](#the-caller-keeps-its-codec)).
- The caller's own SDP is not changed: it gets rtpengine's answer, as
  before.
- An offer with no wideband codec goes as it is.
- The option is off by default: a plain call keeps the caller's order.

To ask for it toward one leg only, put `prefer_wideband => true` in that
leg's `anchor_params`. `chappe_sip_media:mixer_params(16000, mixer)` has it,
so a call into a 16 kHz room prefers wideband with no option of yours.

```erlang
Mixer = chappe_sip_media:mixer_params(16000, mixer),
{ok, Legs} = chappe_sip:create_b2bua(Req, Res, MixerUri, #{
    media => anchor,
    anchor_params => #{b => Mixer}
}).
```

## Replace leg B

`replace_b/3` moves an anchored call to a new B. The new B gets rtpengine's
offer for A's side of the session, so A keeps its media addresses and sees
no re-INVITE. On a 2xx the old B gets a BYE; on a failure the call keeps the
old B.

```erlang
ok = chappe_sip_b2b:replace_b(B2b, <<"sip:agent7@10.0.0.40">>,
                              #{timer_c => 30000}).
```

The call must be anchored (`media => anchor`): with direct media you get
`{error, not_anchored}`, and `{error, busy}` while another offer of the call
is pending. The notify process gets `{chappe_sip_b2b, Ref, {replaced, b}}`.

To bring in a dialog you already have (a call you placed to a media
server), pass `{dialog, D}`. It gets a re-INVITE with rtpengine's offer, and
the call takes ownership of it.

```erlang
{ok, URef} = chappe_sip_uac:start(MediaServer, #{local_sdp => Sdp}),
{ok, D} = chappe_sip_uac:await(URef, 5000),
ok = chappe_sip_b2b:replace_b(B2b, {dialog, D}, #{}).
```

`anchor_params => #{b => Flags}` puts the new B on another rtpengine
interface, for example a media server on a private network.

### The caller keeps its codec

A never sees the new B's answer, so it keeps the codec it was answered with
on every move: `replace_b/3` to a URI, a dialog or a fork, `replace_leg/4`,
a transfer, and `chappe_mrf:bridge/3`.

- Your `rewrite_sdp` hook sees A's SDP as A sent it. rtpengine then gets
  what the hook returns, cut to that codec and its telephone-event.
- rtpengine is asked to transcode the codecs the cut took out. The new B is
  offered the same codecs as before, A's own first. A codec your hook took
  out stays out.
- rtpengine leaves out of its offer any codec it cannot convert to. A new B
  that only takes such a codec is now offered none it takes, and the move
  fails.
- If the new B picks A's codec, the audio passes through unchanged: HD to HD
  stays HD.
- If it picks another one (PCMA for a PCMU caller, PCMU for a G.722 caller),
  rtpengine converts between the two.
- A caller answered PCMU stays PCMU when it moves to an HD phone. An upgrade
  would need a re-INVITE to A, which the move does not send.

A new B that takes none of A's current codecs needs an rtpengine that can
transcode (the stock packages can). Without it the move is refused and the
call stays with the old B, as for any failed move. When that failed move
had other flags, the old B is offered A's codec the same way.

Your own codec flags toward the new B rule. Pass `codec => #{...}` in
`anchor_params => #{b => Flags}` and rtpengine gets them as you wrote them,
with nothing added: A's SDP is still cut to its codec, but no transcode is
asked for the others.

```erlang
%% a 16 kHz room: rtpengine converts A to L16 whatever A was answered
Mixer = chappe_sip_media:mixer_params(16000, mixer),
ok = chappe_sip_b2b:replace_b(B2b, MixerUri, #{anchor_params => #{b => Mixer}}).
```

### Show the caller to the new B

Without `from`, the INVITE to the new B names your node, so a phone rung after
a menu shows the PBX. Pass the caller's identity, as for `create_b2bua/4`:

```erlang
ok = chappe_sip_b2b:replace_b(B2b, <<"sip:agent7@10.0.0.40">>,
                              #{from => <<"\"Alice\" <sip:alice@example.com>">>}).
```

- It applies to a URI and to every destination of `{parallel, Dests}`; a
  destination has no `from` of its own.
- Leave out the tag: each INVITE adds its own.
- `create_b2bua/4` falls back to A's name and URI, anonymous under user or
  header privacy. `replace_b/3` has no such default, and what you pass goes
  out as it is, so apply the caller's privacy before you set it.
- `{dialog, D}` ignores it: a re-INVITE keeps the identity of its dialog.
- A malformed value returns `{error, badarg}` for any target, and the call
  goes on.

### Ring several destinations

After an IVR, a user with a desk phone and a browser rings on both. Pass
`{parallel, Dests}`, with the same destinations as `create_b2bua/4`: a URI,
or `{Uri, #{flow, headers, anchor_params}}`.

```erlang
{ok, Uri, Flow} = chappe_sip:location_flow(<<"sip:bob@example.com">>),
Dests = [{Uri, #{flow => Flow}}, <<"sip:bob-desk@10.0.0.40">>],
case chappe_sip_b2b:replace_b(B2b, {parallel, Dests}, #{timer_c => 30000}) of
    {ok, #{winner := #{index := I}}} -> {answered, I};
    {error, Why} -> {still_on_old_b, Why}
end.
```

The first 2xx wins. The other branches get a CANCEL, or a BYE if their 2xx
still comes. When every branch fails or `timer_c` passes, the call keeps the
old B, and you can call `replace_b/3` again.

| Result | Meaning |
|---|---|
| `{ok, #{winner := Winner}}` | `Winner` answered: its `uri`, `opts` and `index`, from 1 |
| `{error, #chappe_sip_error{status = 486}}` | the best final of the branches: busy when all are busy |
| `{error, timeout}` | `timer_c` passed; it covers the whole fork, and a 180 does not restart it |
| `{error, call_ended}` | the caller hung up; every branch got a CANCEL |
| `{error, none_up}` | `Dests` is empty |
| `{error, badarg}` | a malformed target or options; the call goes on |

`info/1` follows the call: its `winner` is the destination that answered, and
`undefined` after a replace to a URI or a dialog. If the old B had the call on
hold, the notify process gets `{unhold, b}` when it goes.

Notes on a fork:

- The caller's old B keeps playing to the caller while the branches ring, so
  a media server can play a ring tone.
- A destination over a WebSocket (its URI or its flow) gets WebRTC flags.
  Destinations with different flags need one rtpengine offer each, under its
  own via-branch: the old B then stops hearing the caller while they ring,
  and rtpengine keeps the ports of those offers until the call ends.
- Those separate offers cannot be made on a call whose INVITE had no SDP: you
  get `{error, {rejected, 488}}` and the call goes on.

## Play music to a party

`music/3` has rtpengine play a media file to the party on a leg of an
anchored call, looped until you stop it. Use it for a queue, a park, or a
hold your own logic decides:

```erlang
ok = chappe_sip_b2b:music(B2b, a, <<"/media/queue.wav">>),
%% later
ok = chappe_sip_b2b:music(B2b, a, stop).
```

- The path is read by rtpengine. The party hears the file in its own
  codec; what the other party sends it is blocked while the music plays.
- A second `music/3` toward the same leg replaces what plays there, the
  hold's music (`hold_music`) included.
- `notify` gets `{music, Leg, on | off}`. A file rtpengine refuses gives
  `{error, Why}` and `{music_failed, Leg, Why}`; so does a stop rtpengine
  fails, and the music then stays in `info/1`.
- `{error, not_anchored}` on a direct call, `{error, busy}` while a party
  of the call changes, `{error, badarg}` for an empty file name, and
  `{error, conference}` toward a conference (see [Keep music out of a
  conference](b2bua-reinvite.md#keep-music-out-of-a-conference)).
- A hold or a resume leaves this music playing, and the listener keeps
  hearing only the music: stop it when the call resumes. The end of the
  call stops it. A change of party (`replace_b/3`, a transfer) stops it
  toward the party that leaves at once, and toward the party that stays
  once the new party answered; a change that fails leaves it playing.
- Once you stop it, or rtpengine refuses your file, the hold's music
  comes back if the call is still on hold.
- `info/1` names the file playing toward each leg under `music`.

When you hold a leg's dialog but not the call, `music_to_peer/2` plays to
the party facing that leg, in the call that carries the dialog now (an
attended transfer may have moved it). chappe_mrf's `hold/2` plays to an
endpoint's caller this way:

```erlang
ok = chappe_sip_b2b:music_to_peer(Dialog, <<"/media/queue.wav">>),
%% later
ok = chappe_sip_b2b:music_to_peer(Dialog, stop).
```

It behaves as `music/3` toward that party, and returns rtpengine's answer
to the play: `{error, Why}` when it refuses the file. `{error,
not_found}` when the call no longer carries the dialog on a leg,
`{error, noproc}` once the dialog or its call is gone, `{error, timeout}`
past 10 s (the play may still start then).

The process that called it hears when that music stops other than by a
request of its own:

```erlang
receive
    {chappe_sip_b2b, music_to_peer, {ended, Why}} -> Why
end.
```

`Why` is `moved` (a party of the call changed: the listener left, or the
other party did and the new one answered), `conference` (the listener
became a conference) or `replaced` (`music/3` or another
`music_to_peer/2` stopped it or played in its place).

For music while a party holds, `hold_music` does it all (see [Play music
on hold](b2bua-reinvite.md#play-music-on-hold)).

## Hand a dialog to another process

A dialog sends its events to its owner and watches it. `set_owner/2` moves
both to another process; `on_owner_exit` then applies to the new owner.
`replace_b/3` and `relay_async/2` do this for you.

```erlang
ok = chappe_sip_dialog:set_owner(D, Pid).
```

## Notes

- A control call made from the relay process itself returns
  `{error, relay_process}`.
- `set_media/2` switches a live call between direct and anchored media; see
  [Run an SBC](sbc.md).
- A `chappe_sip_uac:abandon/2` with `headers` puts them on its CANCEL, for a
  branch you give up yourself.

## Where it lives

- Modules: `chappe_sip_b2b` (the API), `chappe_sip_b2b_relay` (the loop that
  answers these calls), `chappe_sip_b2b_requests` (`requests`,
  `relay_info`), `chappe_sip_b2b_replace` (`replace_b/3`),
  `chappe_sip_b2b_async` (`relay_async/2`), `chappe_sip_dialog`
  (`set_owner/2`).
- Tests: `chappe_sip_b2b_relay_SUITE` (`hangup_*`, `requests_*`,
  `relay_info_forwarded`, `replace_b_*`, `replace_leg_a_keeps_b_codec`,
  `transfer_keeps_a_codec`, `fork_replace_*`,
  `relay_async_outlives_handler`), `chappe_sip_webrtc_gateway_SUITE`
  (`replace_b_fork_ws_udp`), `chappe_sip_b2b_moh_SUITE` (`music_*`),
  `chappe_sip_b2b_transfer_SUITE` (`attended_music_to_peer`).
- Music: `chappe_sip_b2b_music` over `chappe_sip_media:play/2` and
  `chappe_sip_media:stop_play/2`.
- The kept codec: `chappe_sip_b2b_media:offer/4` (`{move, Answered}`),
  with `chappe_sip_sdp:answered/2` and `chappe_sip_sdp:codecs/2`.
- Wideband first: `chappe_sip_sdp:prefer_wideband/1`, applied by
  `chappe_sip_media_rtpengine:offer/4`; tests `prefer_wideband_*` in
  `chappe_sip_b2b_relay_SUITE` and `chappe_sip_sdp_tests`,
  `offer_prefer_wideband` in `chappe_sip_media_SUITE`.
- Design: [B2BUA design](../design/b2bua.md).
- Lab: `make interop-sbc` (`apps/chappe_sip/interop/sbc`).
