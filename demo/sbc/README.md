# Demo SBC

A small SBC built on chappe_sip that you run on your machine and call
through with softphones or a browser. It registers two users, `alice` and
`bob`, bridges calls between them through the B2BUA, decides per call
whether rtpengine anchors the media, and keeps Kamailio and itself pinging
each other with OPTIONS. Use it to see the SBC features work end to end
before you build your own.

By default, **no FreeSWITCH container is started**. `1000` echoes, `1001`
plays a 440 Hz tone and `1002` joins a conference natively on `chappe_audio_ep`
and `chappe_mix`. `2000` is a native IVR built on `chappe_mrf`: a menu that
calls bob, echoes, puts you on hold with music, taps your live audio level,
puts you in a conference, and takes a message. `1003` (`demo-hd`) and `1005`
(`demo-hd-pin`, PIN `4321`) are HD (16 kHz) rooms on `chappe_mix` with native
PIN gating and native SIP UAC REFER add/remove. Set `DEMO_FS=1` to also start
the optional `fs1` and `fs2` FreeSWITCH containers (for `1004` `demo-hd-fs`
and A/B quality comparison).

The node runs in the foreground of `make demo` on your machine; only
`rtpengine` and `kamailio` run in docker by default (`docker-compose.yml`,
with `fs1` and `fs2` behind the `fs` profile). The node's code is one module,
`src/demo_sbc.erl`; its settings, users and passwords are in `demo.config`.

## Start it

```sh
make demo
```

You should see:

```
demo: demo up (native (no FreeSWITCH)): SIP 127.0.0.1:5060, WS 5066, page http://localhost:5067/
demo: peer kamailio is up
```

To also start the optional FreeSWITCH pool (`fs1` and `fs2`, for `1004`
`demo-hd-fs`, IVR option `4` on `mod_conference`, and `demo_sbc:nodes/0`):

```sh
DEMO_FS=1 make demo
```

With `DEMO_FS=1`, each FreeSWITCH node is seen twice, under one name: as a
chappe_esl node (`FreeSWITCH fs1 is up`, its event socket and load) and as a
chappe_sip peer (`peer fs1 is up`, its OPTIONS).

To listen on another address (to call from your phone on the LAN), set
`DEMO_IP` to your machine's LAN address; rtpengine then advertises it too:

```sh
DEMO_IP=192.168.1.10 make demo
```

`DEMO_SIP_PORT`, `DEMO_WS_PORT` and `DEMO_HTTP_PORT` move the node's
ports, and `DEMO_MRF_PORT` the IVR's event socket listener (18084). If
another SIP app already holds 5060 on your machine, the node fails with
`nta_agent_create failed`; move it:

```sh
DEMO_SIP_PORT=5080 make demo
```

The containers keep their ports (rtpengine 22223 and 31000-31100/udp,
Kamailio 15070/udp, fs1 and fs2 15081, 15082/udp and 18031, 18032/tcp).
The RTP range holds about 25 anchored calls; for more, widen it:

```sh
RTPE_PORT_MIN=31000 RTPE_PORT_MAX=32999 make demo
```

Docker publishes each port of the range; with its userland proxy on (the
default), that is one process per port and IP version, so turn the proxy
off (`"userland-proxy": false` in `/etc/docker/daemon.json`) before you
publish thousands.
Stop the node with Ctrl-C, then the containers with `make demo-down`.

## Register two phones

Use Linphone, Zoiper or the bundled page, one per user:

| user  | password     | domain        | server               |
|-------|--------------|---------------|----------------------|
| alice | `alice-demo` | `chappe.demo` | `127.0.0.1:5060` UDP |
| bob   | `bob-demo`   | `chappe.demo` | `127.0.0.1:5060` UDP |

For the browser, open http://localhost:5067/, keep the WebSocket
`ws://localhost:5066/ws`, and press Register. The log shows `registered as
alice`.

## Call each other

Call `bob` from `alice`. The demo log shows the call and its media mode:

```
demo: call 3f2a...@... alice -> bob up, media anchor
```

The mode comes from `chappe_sip_media:bypass/2`:

- a browser on either side: always `anchor` (rtpengine bridges WebRTC to
  plain RTP);
- a softphone whose SDP address is not the address its packets come from
  (it is behind a NAT, Docker Desktop included): `anchor`;
- two endpoints in one of the `networks` of `demo.config`: `direct`.

Hang up from either side: the other side gets the BYE, with its Reason.

## Call the native media extensions (and optional FreeSWITCH pool)

Call `1000` (native 16 kHz echo), `1001` (native 440 Hz tone) or `1002`
(`demo-native` 8 kHz conference on `chappe_mix`) from any phone. No
FreeSWITCH container is required.

With `DEMO_FS=1 make demo`, the optional `fs1` and `fs2` FreeSWITCH pool is
also started for `1004` (`demo-hd-fs`) and A/B testing:

```erlang
demo_sbc:calls().
%% [#{call_id => ..., to => <<"1000">>, media => anchor,
%%    fs_node => fs1, fs_uuid => <<"86bb4fb3-...">>}]
demo_sbc:nodes().
%% [{fs1, up, #{sessions => 1, max_sessions => 200, idle_cpu => 98.7}},
%%  {fs2, up, #{sessions => 0, max_sessions => 200, idle_cpu => 99.0}}]
```

Stop fs1 and call again:

```sh
docker compose -f demo/sbc/docker-compose.yml stop fs1
```

The log shows `FreeSWITCH fs1 is down` and `peer fs1 is down`, and the
next call lands on fs2. A call that reaches a node that stopped between two
OPTIONS fails over to the next peer of the pool on its 408 or 503.
`start fs1` brings it back.

Drain a node to stop sending it calls while its calls finish:

```erlang
demo_sbc:drain(fs2).
%% ok, and the log shows: FreeSWITCH fs2 is draining
demo_sbc:resume(fs2).
```

## Call the IVR

Dial `2000` from any phone. `chappe_mrf` anchors the call in rtpengine
against a native 16 kHz `chappe_audio_ep` endpoint (no FreeSWITCH), plays the
menu and waits for a digit:

| digit | what happens |
|-------|--------------|
| 1 | bob's phone rings; once he answers, the IVR endpoint goes and you talk to bob; while bob holds, you hear music from rtpengine |
| 2 | you move to a second native endpoint that echoes you |
| 3 | you join `demo-native`, a conference on chappe_mix behind rtpengine |
| 4 | you enter the PIN `1234` and join `demo-pin` (or `demo-fs` with `DEMO_FS=1`) |
| 7 | you are on hold for 10 s with music from rtpengine, then the menu again |
| 8 | you speak for 10 s while the demo taps live PCM frames and prints your level |
| 9 | you leave a message after the beep and press `#` (or stay silent for 5 s); it is recorded at 16 kHz into `chappe_audio_store`, plays back, then the menu again. The whole exchange is also recorded in stereo |

The prompts are spoken by macOS `say` when it is there (a tone each
otherwise), written at 16 kHz to `_build/demo-media`, which is `/media`
in the FreeSWITCH nodes. An HD phone (G.722 or Opus) hears them in
wideband, a G.711 one at 8 kHz. The log follows the call:

```
demo: call 5c1f...@... in the IVR on fs1
demo: call 5c1f...@...: member 492ae7ba344e194ee9d5 of demo-native
demo: call 5c1f...@... ended {done,a_bye}
```

Your phone never sees a re-INVITE: each move (to bob, to the echo, into a
conference) swaps the leg behind rtpengine.

Call `2000` from two or three phones and press 3 (or 4, then `1234`) on
each: you hear each other. From `make demo-shell`:

```erlang
demo_sbc:confs().
%% [{<<"demo-native">>, native, 2}]
demo_sbc:members(<<"demo-native">>).
%% [#{id => <<"492ae7...">>, name => <<"5c1f...">>, mute => false,
%%    deaf => false, moderator => false, talking => true}, ...]
demo_sbc:kick(<<"demo-native">>, <<"492ae7...">>).
%% ok, and that phone gets a BYE
```

When the last member leaves, `demo-native` stays: `confs()` shows it with
0 members, and the next caller joins the same room. Stop fs1 while a call
is in the IVR (`docker compose -f demo/sbc/docker-compose.yml stop fs1`):
that call ends, and the next `2000` lands on fs2.

A browser can call `2000` too. Option 1 calls bob wherever he registered
(a browser bob gets WebRTC media from rtpengine).

## Keep HD when the IVR hands you on

An HD phone keeps the codec it was answered with when the IVR moves its
call: to bob, onto the echo, through a hold. Use these steps to hear that
each move stays wideband, and that a narrowband phone still works.

1. Set alice and bob to G.722 or Opus first (PCMU may stay after them).
   Call `2000` from alice and press 1. You hear the menu in HD, then bob's
   phone rings. Once he answers you hear each other in HD, and
   FreeSWITCH has hung up its channel:

   ```sh
   for n in fs1 fs2; do
       docker compose -f demo/sbc/docker-compose.yml exec $n \
           /usr/local/freeswitch/bin/fs_cli -x 'show channels'
   done
   ```

   The channel is listed for 30 s more, while the IVR's endpoint keeps
   its event socket, then both nodes show `0 total.`
2. Set bob to PCMU only and do it again. You hear each other, at 8 kHz.
   alice's call info still shows G.722: she was answered G.722 by the
   IVR, and rtpengine converts between her and bob.
3. Call `2000` and press 2. The echo plays your own voice back in
   wideband.
4. Press hold on either phone of step 1, then resume. The call comes
   back in HD, on the codec it had. A call alice places to bob directly
   does the same, and the log shows each hold
   ([Put the call on hold](#put-the-call-on-hold)).

Without softphones, call the echo with `hd.sh` playing the band probe
(see [Check the band with pjsua](#check-the-band-with-pjsua)): it presses
2 at 6 s, and records what comes back.

```sh
apps/chappe_sip/interop/pjsua/hd.sh -c G722 -r 16000 -p probe.wav \
    -D 6:2 -d 20 -o out/echo.wav sip:2000@127.0.0.1:5060
```

Judge `out/echo.wav` from 12 s on, as the band check of
[The HD peer](../../docs/contributing/labs.md#the-hd-peer) shows: it
passes, the probe came back in wideband.

- A caller answered PCMU stays PCMU when the IVR hands it to an HD phone:
  the move never re-INVITEs the caller, so it cannot upgrade it.
- [Bridge a caller](../../apps/chappe_mrf/docs/guides/bridge.md#keep-the-callers-codec-hd-included)
  has what the caller keeps and when rtpengine converts.

## Hold, echo and voicemail in HD

The IVR's services keep HD: a key stops a prompt, the echo, music on hold
from rtpengine, and a voicemail. Use these steps to
hear each one in wideband from a G.722 or Opus phone, and at 8 kHz from a
PCMU one.

1. Call `2000` and press a key while the menu plays. The menu stops at
   once (FreeSWITCH's `play_and_get_digits` reads the key).
2. Press 2 for the echo: your voice comes back in wideband.
3. Call again and press 7. You are on hold for 10 s with the demo's
   music in wideband: `chappe_mrf:hold/2` has rtpengine play it to you,
   and FreeSWITCH is told nothing. Then the menu plays again:

   ```
   demo: call 5c1f...@...: on hold for 10 s
   demo: call 5c1f...@...: off hold: ok
   ```

4. Press 1 to reach bob, then press hold on bob's phone. You hear the
   demo's music from rtpengine, in your codec, until bob resumes; then you
   hear bob again. The IVR starts it when bob holds
   (`chappe_sip_b2b:music/3`): its calls carry no `hold_music`, which
   would play into a room when a caller there holds. A call you place to
   bob directly carries `hold_music`, so it holds with music when
   anchored.
5. Call again and press 9. After the prompt and the beep, speak, then
   press `#`. The message plays back at once, in HD, and is stored at
   16 kHz:

   ```
   demo: call 5c1f...@...: recorded /media/msg-0b6e....wav: ok
   demo: call 5c1f...@...: message 20261130-... in the store: [...]
   ```

6. From a PCMU phone the same steps work at 8 kHz: you hear the 8 kHz
   music and your echo at 8 kHz, and your message is stored at 16 kHz
   with the narrow band your phone sent.

- The music is the demo's own: an 8 s arpeggio written at start as one
  16 kHz file, `_build/demo-media/demo-moh.wav`, which rtpengine reads as
  `/media/demo-moh.wav`. rtpengine's `--audio-player=play-media` encodes
  it to your codec: wideband for G.722 and Opus, 8 kHz for G.711
  ([Music on hold](../../apps/chappe_mrf/docs/guides/music-on-hold.md)).
- `apps/chappe_mrf/test/chappe_mrf_services_hd_live_SUITE.erl` proves the
  same steps with pjsua phones (`make interop-mrf`).

## Talk in an HD room

Dial `1003` or `1004` to land in a 16 kHz conference room, with no IVR in
front: the room answers your call itself. Use them to hear what wideband
audio changes in a conference, and to compare chappe's room with the stock
FreeSWITCH one.

| number | room | what mixes it |
|--------|------|---------------|
| 1003 | `demo-hd` | chappe_mix at 16 kHz behind rtpengine: rtpengine converts each caller (G.722, Opus or PCMU) to the room's L16 and back |
| 1004 | `demo-hd-fs` | mod_conference on its `wideband` profile (16 kHz), each caller bridged to a FreeSWITCH node through rtpengine |

A 16 kHz room needs an rtpengine with the L16 codec, 13.4 or later; the
demo's is built from `mr26.3.1.4` (`apps/chappe_rtpengine/interop`).

1. Set two phones to G.722 or Opus only, or use the browser page for one
   of them (a WebRTC peer, which sends Opus). Set a third phone to PCMU
   only.
2. Call `1003` from the two HD phones. The log shows each one join:

   ```
   demo: call 9c1e...@...: member 3f5a... of demo-hd
   demo: demo-hd: {joined,<<"3f5a...">>,#{id => <<"3f5a...">>,name => <<"9c1e...">>,uri => <<"sip:alice@chappe.demo">>,...}}
   ```

   You hear each other in wideband: "s", "f" and "th" are crisp, and the
   voices sound close, not boxed in.
3. Call `1003` from the PCMU phone. It hears the room, and the room hears
   it, through 8 kHz: it sounds like an ordinary phone call. The two HD
   phones keep hearing each other in wideband.
4. Hang up and do the same on `1004`. The rooms should sound alike;
   listen for level, delay, and quiet syllables or breaths that
   mod_conference's energy gate (`energy-level` 100) leaves out.

From `make demo-shell`:

```erlang
demo_sbc:confs().
%% [{<<"demo-hd">>, native, 3}, {<<"demo-hd-fs">>, fs, 0}]
demo_sbc:members(<<"demo-hd">>).
```

`apps/chappe_mix/test/audit/QUALITY.md` has the two rooms measured
against each other with speech clips.

### Add and remove members by REFER

Both rooms are focus rooms (RFC 4579): their URI, `sip:demo-hd@<the
node>` (and `sip:demo-hd-fs@...`), takes REFERs that bring a party in or
remove a member. Two senders may REFER them: the users registered here,
and the demo shell, whose REFERs carry a random token made at start as
their From user. A party brought in must be a user or a number of the
demo (`users` and `extensions` in `demo.config`); any other sender or
target gets 403. The From is not authenticated (see
[Notes](#notes)). A room's roster (a SUBSCRIBE to its URI, the
conference package) goes to registered users only, on the same From.

From a phone in the room, press transfer and dial `bob` (registered). Your
phone sends the REFER in its call with the room, the room dials bob from
the FreeSWITCH pool through this node, and bob's phone rings:

```
demo: demo-hd: REFER add sip:bob@chappe.demo from <sip:alice@chappe.demo>: allowed
demo: call fab7...: dialed out by demo-hd
demo: demo-hd: {joined,<<"9f00...">>,#{id => <<"9f00...">>,name => <<"sip:bob@chappe.demo">>,...}}
```

Most phones hang up once a blind transfer succeeds: dial `1003` again to
come back.

From `make demo-shell`, the same REFER, sent by the node to the room's
URI, with each NOTIFY it gets back:

```erlang
demo_sbc:refer_add(<<"demo-hd">>, <<"sip:bob@chappe.demo">>).
%% REFER sip:demo-hd@127.0.0.1:5060: 200
%% NOTIFY 100
%% NOTIFY 200 (done)
%% {ok,200}
demo_sbc:refer_remove(<<"demo-hd">>, <<"sip:bob@chappe.demo">>).
%% REFER sip:demo-hd@127.0.0.1:5060: 200
%% NOTIFY 100
%% NOTIFY 200 (done)
%% {ok,200}
```

The removal sends Refer-To `<sip:bob@chappe.demo;method=BYE>`: bob's phone
gets a BYE and the log shows `{left,<<"9f00...">>,kicked}`. Bob's phone is
offered Opus, G.722, PCMU and PCMA, so a PCMU phone can be brought in too
(narrowband, as when it calls). The pool calls every party through this
node, which routes it as any call: it never calls out. A party that is
neither a user nor a number of the demo (`sip:someone@10.0.0.7:5060`) is
refused:

```erlang
demo_sbc:refer_add(<<"demo-hd">>, <<"sip:someone@10.0.0.7:5060">>).
%% REFER sip:demo-hd@127.0.0.1:5060: 403
%% {ok,403}
```

A party that does not answer gives its status in the final NOTIFY (480,
486, 408 after 30 s), and the room stays as it was.

### Check the band with pjsua

Without phones, `apps/chappe_sip/interop/pjsua/hd.sh` places one call
with one codec, plays a wav and records what it hears. Write the band
probe and judge the recordings as
[The HD peer](../../docs/contributing/labs.md#the-hd-peer) shows, then
call the room from two of them, the second 2 s later (two pjsua started in
the same second draw the same Call-ID):

```sh
hd.sh -c G722 -r 16000 -p probe.wav -o out/a.wav -d 20 \
    -l 25060 -m 25100 sip:1003@127.0.0.1:5060 &
sleep 2
hd.sh -c opus -r 16000 -p probe.wav -o out/b.wav -d 16 \
    -l 25062 -m 25200 sip:1003@127.0.0.1:5060
```

Each recording holds the other caller's probe (a room never sends you
your own voice): judge `out/a.wav` from 5 s on and `out/b.wav` from 3 s
on. Both pass on `1003` and on `1004`.

## Enter a PIN for an HD room

Dial `1005` to reach `demo-hd-pin`, a chappe_mix room at 16 kHz like
`1003` that asks for a PIN, `4321` (`hd_rooms` in `demo.config`). Use it to
see a caller enter a PIN on FreeSWITCH and then move into chappe's own
mixer, keeping its HD codec, with FreeSWITCH out of the call.

1. Call `1005` from a G.722 or Opus phone. A FreeSWITCH node of the pool
   answers and asks, in wideband, "Welcome to the HD room. Enter its PIN."
   (a tone when the demo has no macOS `say`).
2. Press `4321` (RFC 2833 digits, your phone's default). The log shows
   you join:

   ```
   demo: call 5d2a...@...: member 8c11... of demo-hd-pin
   ```

   You are in the room, with the sound of `1003`. Call `1005` from a
   second phone and you hear each other in wideband; a PCMU phone gets in
   too, narrowband.
3. Check that FreeSWITCH left the call: your channel was there while you
   typed, and is gone once you are in.

   ```sh
   for n in fs1 fs2; do
       docker compose -f demo/sbc/docker-compose.yml exec $n \
           /usr/local/freeswitch/bin/fs_cli -x 'show channels'
   done
   ```

4. Call again and press a wrong PIN three times: each try asks again,
   then you hear "That PIN is not right. Goodbye." and the call ends. The
   room is as it was.

Without phones, place the call with `hd.sh`, which sends the digits 4 s
in as RFC 4733 events (`-D`), and records what it hears:

```sh
apps/chappe_sip/interop/pjsua/hd.sh -c G722 -r 16000 -D 4:4321 \
    -d 20 -o out/pin.wav sip:1005@127.0.0.1:5060
```

`out/pin.wav` holds the prompt, then the room. To hear the room's band,
have a second `hd.sh` in the room play the band probe (`-p probe.wav`, as
in [Check the band with pjsua](#check-the-band-with-pjsua), with its own
`-D 4:4321`, `-l` and `-m`, started 2 s apart), and judge the first
caller's recording from a few seconds after its PIN.

- The PIN prompt is a 16 kHz file, so an HD phone hears it in HD;
  FreeSWITCH converts it for a PCMU phone.
- The prompt plays on FreeSWITCH, not in the room: rtpengine's
  `--audio-player` plays no part in it.
- A caller that cannot get in after the right PIN (the room was locked,
  or the move failed) hears a busy tone and the call ends.
- [Ask callers for a PIN](../../apps/chappe_mrf/docs/guides/conference.md#ask-callers-for-a-pin)
  has the options, and the IVR's own way to send a call to such a room.

## Follow one call from the PIN to a coached room

This walkthrough chains, on one call, what the sections above show one at
a time: a caller enters a PIN on the pool, as at `2000`, and moves into an
HD room; a second HD phone is brought in by REFER; a G.711 phone dials
in; a supervisor whispers to the first caller; the G.711 phone is removed
by REFER. Use it to see the pieces hold together.
`chappe_mrf_continuous_live_SUITE` runs the same flow with pjsua phones,
and records the first caller through SIPREC (`make interop-mrf`).

1. alice (G.722 or Opus) calls `1005`, hears the PIN prompt in wideband
   and presses `4321`. She is in `demo-hd-pin`:

   ```
   demo: call 5d2a...@...: member 8c11... of demo-hd-pin
   ```

2. Bring bob in by REFER: from alice's phone (transfer, dial `bob`), or
   from `make demo-shell`:

   ```erlang
   demo_sbc:refer_add(<<"demo-hd-pin">>, <<"sip:bob@chappe.demo">>).
   %% REFER sip:demo-hd-pin@127.0.0.1:5060: 200
   %% NOTIFY 200 (done)
   ```

   Once bob answers, alice and bob hear each other in wideband.
3. A PCMU-only phone calls `1005` and presses `4321`. It hears the room
   and the room hears it, narrowband; alice and bob keep their band.
4. A fourth phone, the supervisor, calls `1005` and presses `4321`. Find
   the members' ids, mute the supervisor so the room does not hear it,
   and have alice alone hear it:

   ```erlang
   demo_sbc:members(<<"demo-hd-pin">>).
   {_, Room} = lists:keyfind(<<"demo-hd-pin">>, 1, chappe_mrf:conferences()).
   ok = chappe_mrf_conf:mute(Room, <<"5e0c...">>).
   demo_sbc:whisper(<<"demo-hd-pin">>, <<"5e0c...">>, <<"8c11...">>).
   %% ok
   ok = chappe_mrf_conf:unmute(Room, <<"5e0c...">>).
   ```

   alice hears the supervisor; bob and the PCMU phone do not, and the
   supervisor still hears everyone. `demo_sbc:unwhisper(<<"demo-hd-pin">>,
   <<"5e0c...">>)` lets the whole room hear it again. If alice hangs up
   first, the log shows `{whisper_ended,<<"5e0c...">>,<<"8c11...">>}` and
   the supervisor stays unheard.
5. Remove the PCMU phone by REFER with `method=BYE`, naming it by its
   endpoint entity, as the roster shows it (the room's URI and
   `;member=` its id):

   ```erlang
   demo_sbc:refer_remove(<<"demo-hd-pin">>,
       <<"sip:demo-hd-pin@127.0.0.1:5060;member=4b7e...">>).
   %% NOTIFY 200 (done)
   ```

   The phone gets a BYE and the log shows `{left,<<"4b7e...">>,kicked}`.
   alice, bob and the supervisor stay in, alice still coached.

### Send new rooms to FreeSWITCH

The HD rooms of `1003` and `1005` start without a `backend` option, so
chappe_mrf's `conference_backend` setting picks it, and they carry the
options of both backends. From `make demo-shell`, with the walkthrough's
room still running:

```erlang
application:set_env(chappe_mrf, conference_backend, fs).
chappe_mrf:rooms().
%% #{fs => [], native => [<<"demo-hd-pin">>]}
```

Call `1003`: `demo-hd` opens on FreeSWITCH (mod_conference's `wideband`
profile), and `demo-hd-pin` keeps running on chappe_mix with its members:

```erlang
chappe_mrf:rooms().
%% #{fs => [<<"demo-hd">>], native => [<<"demo-hd-pin">>]}
```

An HD room of the demo runs until you stop it, empty or not. Once its
members have left, stop it (`chappe_mrf_conf:stop(Room)`): the native
list is empty, and the next `1005` opens on FreeSWITCH too. Set the
setting back to `native` to undo it.
[Roll native rooms out, and back](../../apps/chappe_mrf/docs/guides/conference-rollout.md)
has the rest.

## See your voice level, and find the recordings

Press 8 in the IVR and speak. FreeSWITCH forks your audio (mod_audio_fork)
into chappe_audio on port 18090 (`DEMO_AUDIO_PORT`), and the log prints a
level line twice a second:

```
demo: call 5c1f...@...: forking to ws://host.docker.internal:18090/audio/9b0e...
demo: call 5c1f...@...: fork connected from {{192,168,65,1},53012}
demo: call 5c1f...@...: fork metadata {"call":"75a5294a0517ae328579"}
demo: call 5c1f...@...:  -23.4 dBFS ##################
demo: call 5c1f...@...:  -71.0 dBFS
demo: call 5c1f...@...: fork closed (peer_closed); recordings: [#{id => ..., source => <<"fork">>, ...}]
```

The fork is also written to the recording store, at 16 kHz mono. With 9,
the message you record is adopted into the store once it has played
back, and so is the stereo recording of the whole exchange, once
FreeSWITCH has closed it (16 kHz from an HD phone, 8 kHz from a G.711
one):

```
demo: call 5c1f...@...: recorded /media/msg-0b6e....wav
demo: call 5c1f...@...: the session, in stereo, in the store: 20261114-...
demo: call 5c1f...@...: message 20261114-... in the store: [...]
```

They land in `demo/sbc/recordings/YYYY/MM/DD/<call_ref>/`, each `.wav`
with its `.json` next to it. Find them by the call's ref from `make
demo-shell`:

```erlang
demo_sbc:recordings(<<"75a5294a0517ae328579">>).
%% [#{id => <<"20261114-...">>, source => <<"fork">>, duration_ms => 10020,
%%    path => <<"demo/sbc/recordings/2026/11/14/75a5.../20261114-....wav">>},
%%  #{id => <<"20261114-...">>, source => <<"freeswitch">>, ...}]
```

## Record a call with SIPREC

Register bob, then dial `3001` from alice. The demo calls bob with the
media anchored in rtpengine and records the call: it taps each party in
rtpengine and sends a SIPREC INVITE to its own recording server, the route
`sip:srs@` of the same node. The recording server writes each party's
stream to the recording store, next to the fork and the messages:

```
demo: call 7a1e...@... alice -> bob up, media anchor
demo: call 7a1e...@... recorded to sip:srs@127.0.0.1:5060
demo: recording 5b0c...: 2 streams
demo: recording 5b0c... ended: demo_sbc:recordings(<<"5b0c...">>)
```

Talk, hang up, and list them from `make demo-shell` with the ref the log
printed:

```erlang
demo_sbc:recordings(<<"5b0c...">>).
%% [#{id => <<"20261114-...">>, source => <<"siprec">>, duration_ms => 6000,
%%    path => <<"demo/sbc/recordings/2026/11/14/5b0c.../20261114-....wav">>},
%%  #{id => <<"20261114-...">>, source => <<"siprec">>, ...}]
```

Each file is one party (16-bit, mono; `afplay` plays it), with its JSON
next to it naming the party. Its rate follows the party's codec:

1. Set alice to G.722 or Opus only, and call `3001`. The recording
   client offers the recording server L16 at 16 kHz for her, and the
   server takes it. Her stream is stored at 16 kHz; `find/1` shows the
   format:

   ```erlang
   [maps:with([parties, format], R) || R <- chappe_audio_store:find(<<"5b0c...">>)].
   %% [#{parties => [<<"sip:alice@chappe.demo">>],
   %%    format => #{encoding => <<"L16">>, rate => 16000, channels => 1}},
   %%  #{parties => [<<"sip:bob@chappe.demo">>], format => #{rate => ..., ...}}]
   ```

   bob's stream is 16 kHz too when his phone is on an HD codec.
2. Set alice to PCMU only and call again. Her stream is 8 kHz: no L16 is
   offered for a narrowband party.

Without a softphone for alice, call `3001` with `hd.sh` playing the band
probe (see [Check the band with pjsua](#check-the-band-with-pjsua)); bob
answers on his phone:

```sh
apps/chappe_sip/interop/pjsua/hd.sh -c G722 -r 16000 -p probe.wav \
    -d 12 -o out/3001.wav sip:3001@127.0.0.1:5060
```

Judge the caller's stored stream, the `path` of the one naming the
caller, from 2 s in, as the band check of
[The HD peer](../../docs/contributing/labs.md#the-hd-peer) shows: it
passes, the recording kept the whole band. The same call with `-c PCMU
-r 8000` stores an 8 kHz stream.

## Put the call on hold

Press hold on either phone. The log shows the event the B2BUA sends:

```
demo: call [<<"3f2a...">>]: {hold,a}
```

Unhold shows `{unhold,a}`; the callee's side is `b`.

## Switch the media of a live call

Open a shell on the node:

```sh
make demo-shell
```

Then:

```erlang
demo_sbc:calls().
%% [#{call_id => <<"3f2a...">>, from => <<"alice">>, to => <<"bob">>, media => anchor}]
demo_sbc:direct(<<"3f2a...">>).
%% ok
demo_sbc:anchor(<<"3f2a...">>).
%% ok
```

Each switch re-INVITEs the caller without an offer and carries its new
offer to the callee, through rtpengine or around it. The call keeps going.

## Watch the peers

```erlang
demo_sbc:peers().
%% [{fs1, up, 200}, {fs2, up, 200}, {kamailio, up, 200}]
```

Stop Kamailio and watch it go down after two missed OPTIONS:

```sh
docker compose -f demo/sbc/docker-compose.yml stop kamailio
```

The log shows `peer kamailio is down`; `start kamailio` brings it back up.
Calling `kamailio` sends the call to it, and you get its 404.

## Replay it without a softphone

`run-sipp.sh` plays bob (registers and answers) and alice (calls, holds,
unholds, keeps the call up 20 s, then hangs up) with SIPp in docker:

```sh
demo/sbc/run-sipp.sh
```

While the call is up, `demo_sbc:direct/1` and `demo_sbc:anchor/1` from
`make demo-shell` switch its media. It ends with `done rc=0`, and the demo
log shows the call, `{hold,a}` and `{unhold,a}`.

## Notes

- The passwords in `demo.config` are for this machine only.
- A phone behind a NAT (SIPp in Docker Desktop, say) sends a Contact the
  node cannot reach. The node sends its requests where the phone's REGISTER
  or INVITE came from instead, so calls, hold, media switches and the
  OPTIONS keepalive work all the same.
- Registered UDP contacts get an OPTIONS every 30 s (the registrar's
  `qualify_interval_ms`); a phone that stops answering loses its
  registration, and the log says so.
- `route/1` in `demo_sbc.erl` maps a dialled user to where the call goes:
  a registered user, a number of the FreeSWITCH pool (`extensions` in
  `demo.config`), or one of `routes`.
- `run-sipp.sh 1000` calls the pool with SIPp.
- Nothing but REGISTER is authenticated. Anyone who reaches the node's
  SIP port (`DEMO_IP` on your LAN, say) can:
  - call the registered users, the FreeSWITCH numbers, the IVR (which
    calls bob), `3001` (which records a call to bob) and the HD rooms;
  - REFER an HD room as a registered user, by putting that user in the
    From (`refer_policy/2` in `demo_sbc.erl` trusts it): bring in a user
    or a number of the demo, or remove a member. It cannot make the pool
    call anyone outside the demo, and it cannot pass as the demo shell
    without its token, which never leaves the node;
  - read an HD room's roster (who is in, from which address) the same
    way;
  - take a member's place in an HD room with an INVITE whose Replaces
    names that member's call with the room, by putting a registered user
    in the From or the Referred-By (`replaces_policy/2` trusts the same
    senders as `refer_policy/2`). The room checks only that the Replaces
    names a member's call (its Call-ID and both tags), which a party to
    that call or one it told knows.

  Before the demo leaves your machine, change the passwords, keep the
  node on a network you trust, and authenticate INVITE, REFER and
  SUBSCRIBE (digest).
- The IVR listens for the FreeSWITCH event sockets on 18084
  (`DEMO_MRF_PORT`, `mrf_port` in `demo.config`); `make demo` passes the
  same port to the containers. The pool connects from the docker network,
  so the listener binds every interface and takes only loopback and
  docker's address pools (`mrf_ip`, `mrf_allow`; `DEMO_MRF_IP`,
  `DEMO_MRF_ALLOW` win).
- Text to speech is out of scope: the menu is a wav file. See
  `apps/chappe_mrf/docs` to build your own IVR.
