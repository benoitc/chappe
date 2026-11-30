# Handle re-INVITE in a B2BUA

Once a B2BUA call is up, either side can change the session: put the call on
hold, add a stream, move its media, or just refresh it. Each change is a new
offer in a re-INVITE or an UPDATE, and `chappe_sip_b2b:relay/1,2` carries it to
the other leg. Read this when you need to see, rewrite or anchor those
offers, or react to hold.

## What relay does with each offer

- A re-INVITE or UPDATE with a new offer goes to the other leg; its answer,
  or its failure (491 included), comes back to the offering leg.
- A re-INVITE without an offer goes to the other leg without one. That leg's
  offer comes back in your 2xx, and the answer in the ACK goes on in the ACK
  to that leg.
- An UPDATE without an offer, or an offer with the `o=` version its leg sent
  last (RFC 3264 8), is a session refresh: its own leg answers it.
- While the callee rings, an UPDATE in either early dialog goes to the other
  one (RFC 3311). An offer in a PRACK is refused with 488.
- A second offer while one is pending gets 500 with Retry-After.

## Rewrite offers and answers

Give `rewrite_sdp` a 3-arity fun. It gets the leg that sent the SDP, `offer`
or `answer`, and the SDP as the leg sent it. Return the SDP to send on, or
`{reject, Code}` to refuse it.

```erlang
Rewrite = fun
    (a, offer, Sdp) -> strip_video(Sdp);
    (_Leg, _Kind, Sdp) -> Sdp
end,
{ok, Legs} = chappe_sip:create_b2bua(Req, Res, Callee, #{rewrite_sdp => Rewrite}),
chappe_sip_b2b:relay(Legs).
```

The 2-arity `fun(Leg, Sdp)` of earlier releases still works. A refused offer
sends `Code` to the offering leg and nothing to the other one.

## Anchor every offer in rtpengine

With `media => anchor` the call's offers and answers go through one
rtpengine session, the initial ones and every re-offer from either leg, so
the media ports stay where they are for the whole call:

```erlang
chappe_sip:create_b2bua(Req, Res, Callee, #{media => anchor}).
```

When the far leg refuses an anchored re-offer, rtpengine gets that leg's last
good SDP back as the answer, so the next offer goes through. Your
`rewrite_sdp` runs before the anchor and sees each leg's own SDP.

## Late offer

An INVITE without an offer is bridged as one: B's offer comes in its 2xx
and goes to A's 2xx, and A's answer in its ACK goes on in the ACK to B.
With `media => anchor` both go through rtpengine, the offer first.

## React to hold

Pass `notify` to get an event each time a party puts the call on hold (no
stream left receiving, RFC 3264 8.4) or takes it off, once the other party
accepted it:

```erlang
{ok, #{b2b := {_, Ref} = B2b} = Legs} =
    chappe_sip:create_b2bua(Req, Res, Callee, #{
        media => anchor, notify => self()
    }),
spawn_link(fun() -> chappe_sip_b2b:relay(Legs) end),
receive
    {chappe_sip_b2b, Ref, {hold, a}} ->
        ok = chappe_sip_b2b:music(B2b, b, <<"/media/queue.wav">>)
end.
```

The events are `{hold, a | b}` and `{unhold, a | b}`; `a` is the caller.
An event comes with the answer that accepts the offer (the 2xx to the
re-INVITE), not with the offer. When the offer or its answer is refused
(by the other leg, rtpengine or your hook), the call keeps its hold as it
was and you get no event.
For music on hold with no code of your own, use `hold_music` (next
section).

## Play music on hold

On an anchored call, give `hold_music` a media file rtpengine can read.
When one party holds, rtpengine plays the file to the other party until
the hold ends:

```erlang
chappe_sip:create_b2bua(Req, Res, Callee, #{
    media => anchor,
    hold_music => <<"/media/moh-16k.wav">>,
    notify => self()
}).
```

- The music starts once the held party has answered the hold. It loops
  until the resume, and the held party hears it in its own codec: G.722
  and Opus parties in wideband, PCMU parties at 8 kHz. What the holding
  phone still sends is blocked while the music plays.
- A hold sent with `a=inactive` reaches the held party as `a=sendonly`, so
  it can receive the music. The holding phone still gets `a=inactive` in
  every answer to it (a 183's and the 2xx's). When the held party makes
  an offer of its own and the holding phone answers it `a=inactive`,
  rtpengine is told the holder sends, so the music still flows.
- On resume, the music stops before the resume goes to the other party.
  A hold refresh (another hold offer while held) keeps it playing.
- A party holds by its own offer. Answering the other party's hold with
  `a=inactive` or `a=sendonly` does not count, and a party that holds the
  call itself gets no music.
- A hold or a resume that fails changes nothing: the other party refuses
  it (491 on crossing re-INVITEs, 488), rtpengine or your `rewrite_sdp`
  refuses it or its answer, or a `set_media/2` it came with fails. The
  call keeps its hold and its music, and `notify` hears no hold event.
- On resume, `notify` gets `{music, Leg, off}` as the music stops, then
  `{unhold, Leg}` once the other party answered the resume.
- The music stops when the call ends. While a party changes
  (`replace_b/3`, `replace_leg/4`, a transfer), the music to the party
  leaving stops at once, and the party that stays keeps hearing its
  music while the new party rings: a blind transferee hears the music
  while the transfer target rings. Once the new party answered, music
  your app started toward the party that stayed stops, and the hold's
  music follows the hold as it is then. When the change fails, the music
  plays on.
- `notify` gets `{music, Leg, on | off}`, `Leg` being the party that
  hears it. When rtpengine refuses the file (a missing file, a daemon
  built without transcoding), it gets `{music_failed, Leg, Why}`; the hold
  still goes through, and the held party hears silence. That file is
  not asked again until the hold ends.
- When rtpengine fails to stop the music, `notify` gets `{music_failed,
  Leg, Why}` too, the music stays in `info/1` (rtpengine may still play
  it), and the stop is tried again at the call's next exchange.
- Without `hold_music`, a hold and a resume pass exactly as the phones
  sent them, SDP included.
- `hold_music` is a non-empty binary, or `undefined` for no music.
  `create_b2bua/4` refuses anything else with `{error, {bad_option,
  hold_music}}` before it calls B (A gets 500). `relay/2` and
  `relay_async/2` take it too, over the one given to `create_b2bua/4`
  (`undefined` turns that music off); with a bad one they end the call (a
  BYE to each leg) and return the same error. A direct call plays no
  music.

Music you start with `chappe_sip_b2b:music/3` follows its own rule:

- It replaces the hold's music and plays until you stop it, through a
  resume or a new hold.
- Once you stop it, or rtpengine refuses your file, the hold's music
  comes back if the hold is still on.
- While any music plays to a party, what the other party sends it is
  blocked; that ends when the music stops. Stop the music you started
  when the call resumes, or the two parties do not hear each other.

The file is read by rtpengine, so give a path on the rtpengine host. A
16 kHz file serves every codec: rtpengine resamples it for 8 kHz parties.
To mix the music while the call converts a party, run rtpengine with
`--audio-player=play-media`.

To play music yourself, call `chappe_sip_b2b:music/3` (see [Call
control](b2bua-call-control.md#play-music-to-a-party)).

### Keep music out of a conference

When you move a call into a mixer room, tell `replace_b/3` that the new B
is a conference. No music then goes to it, since every member of the
room would hear it:

```erlang
ok = chappe_sip_b2b:replace_b(B2b, RoomUri, #{conference => true}).
```

- A hold from A reaches the room as A sent it (`a=inactive` stays
  inactive), and nothing plays toward the room.
- Music that played to the old B stops with the move and stays off while
  B is the room.
- `music/3` toward the room returns `{error, conference}`. A `stop` there
  is fine, and A can still be played to.
- A later `replace_b/3` without `conference` makes B a plain party again:
  if A still holds, the hold's music plays to the new B.
- A move that fails keeps the mark the old B had. `conference` is a
  boolean; anything else is `{error, badarg}`.
- chappe_mrf rooms set it when a call joins (`chappe_mrf_conf:join/3`).

The other ways a party becomes a conference:

- `create_b2bua/4` with `conference => true`: B is one from the start.
- A party whose Contact says `isfocus` (RFC 4579 4.2) is one without
  any option: A when its INVITE says so, B or a new party when its 2xx
  says so. That covers a transfer by REFER to a focus room's URI.
- A leg an attended transfer joins to the call stays a conference if it
  was one in the call it came from.
- A party you moved into a room some other way: mark it on the running
  call. The music that plays there stops, and `false` takes the mark off.

```erlang
ok = chappe_sip_b2b:set_conference(B2b, b, true).
```

`set_conference/3` returns `{error, busy}` while a party of the call
changes, and `{error, badarg}` for a leg other than `a` or `b`. When you
hold a leg's dialog but not the call (a transfer may have moved it),
`set_conference/2` marks the leg that carries the dialog, in the call
that carries it now:

```erlang
ok = chappe_sip_b2b:set_conference(Dialog, true).
```

## Hold and resume on a converted leg

On a plain anchored call the two phones renegotiate themselves: a hold or a
resume goes through as the phone sent it, and the other phone answers it.

When rtpengine converts a party, its re-INVITE is answered with the codec it
already uses. A party is converted when your flags toward the other leg mask
every codec, as in front of a 16 kHz room:

```erlang
Mixer = chappe_sip_media:mixer_params(16000, mixer),
ok = chappe_sip_b2b:replace_b(B2b, MixerUri, #{anchor_params => #{b => Mixer}}).
```

- The re-INVITE lists all the phone's codecs again. From that list rtpengine
  would answer with the first codec it can convert, so a phone that lists
  PCMU before G.722 would come back narrowband.
- The relay cuts the re-offer to the codecs the phone uses: the ones in
  both the last SDP it sent and the last one it got, whichever side made
  that offer. rtpengine then answers with the same codec.
- Your `rewrite_sdp` hook still sees the re-offer as the phone sent it;
  the cut applies to what the hook returns.
- A re-offer that no longer lists that codec goes to rtpengine whole.
- Without a mask the re-offer is never cut.

## Re-INVITE without an offer from your code

`chappe_sip_dialog:modify/3` sends one on any dialog. Its 2xx carries the
peer's offer, which you answer in the ACK:

```erlang
{ok, Offer} = chappe_sip_dialog:modify(Dialog, none, #{ack => manual}),
ok = chappe_sip_dialog:ack(Dialog, #{local_sdp => answer_to(Offer)}).
```

`ack => manual` also works with an SDP offer, when you want to send the ACK
yourself.

## SDP hooks and anchoring in detail

- B2BUA SDP and media: `rewrite_sdp => fun(Leg, offer | answer, Sdp)` sees
  each SDP with its leg and kind and may refuse it (`{reject, Code}`); the
  2-arity form still works. `media => direct | anchor | fun(CallInfo)` puts
  the call's offers and answers, re-offers included, through an rtpengine
  session; a refused anchored re-offer gives rtpengine the last good answer
  back. `chappe_sip_media:bypass/2` decides direct or anchored from the two
  sides (WebRTC, address family, NAT, private networks), and
  `chappe_sip_b2b:set_media/2` switches a live call. See
  `docs/guides/b2bua-reinvite.md` and `docs/guides/sbc.md`.

## Notes

- `relay/2` takes `rewrite_sdp`, `notify` and `anchor_params` too, over the
  ones given to `create_b2bua/4`.
- Both legs run their own session timer; refreshes stay on their leg.
- `chappe_sip_b2b:set_media/2` uses the offerless re-INVITE to switch a live
  call between direct and anchored media (see [Run an SBC](sbc.md)).

## Where it lives

- Modules: `chappe_sip_b2b_relay`, `chappe_sip_b2b_media`, `chappe_sip_b2b_music`,
  `chappe_sip_b2b_early`, `chappe_sip_dialog` (`modify/3`, `ack/2`).
- Tests: `chappe_sip_b2b_relay_SUITE` (`reinvite_toward_mixer_keeps_codec`,
  `reinvite_toward_mixer_rewrites_before_the_cut`,
  `reinvite_after_relayed_offer_keeps_codec`, `reinvite_plain_untouched` for
  the converted leg); `chappe_sip_b2b_moh_SUITE` for music on hold.
- Lab: `make interop-sbc` (`apps/chappe_sip/interop/sbc`).
