# Configuration

This page lists what you can set in chappe_mrf: the application environment
keys, the options of `connect_caller/3` and `create_endpoint/1`, and the
conference options. Read it when you wire chappe_mrf into a release or tune
a call or a room.

chappe_mrf also needs chappe_sip started with rtpengine (and chappe_mix for
native rooms) under `media`, and FreeSWITCH nodes in chappe_esl
(`chappe_esl:node_add/2` or the `nodes` env of chappe_esl). Each node needs
the `mrf` dialplan extension shown in the [README](../README.md).

## Application environment

In a release that runs rooms on a cluster, include chappe_cluster without
starting it; chappe_mrf starts it in cluster mode, and in `none` mode
nothing of it runs:

```erlang
%% rebar.config, relx
{release, {my_app, "1.0.0"}, [chappe_mrf, {chappe_cluster, load}, my_app]}.
```

| Key | Default | What it does |
|---|---|---|
| `esl_port` | unset | Port of the outbound socket listener FreeSWITCH connects back to. Set, the listener starts with the application. |
| `esl_ip` | `{127, 0, 0, 1}` | Address the listener binds. Set it to the interface FreeSWITCH reaches you on when FreeSWITCH runs on another host. |
| `esl_allow` | unset (any peer) | CIDR networks or addresses (strings or binaries) FreeSWITCH connects from. A peer outside is closed right after accept. |
| `cluster` | `none` | `none`: each node opens its own rooms. `chappe_cluster`: a room name has one owner in the region, and `conference/2` on any node returns that room ([conference guide](guides/conference.md#run-rooms-on-a-cluster)). chappe_mrf starts chappe_cluster when it starts, so it stops after chappe_mrf; configure it (its `voters`). It runs as a temporary application: if it crashes, the node stays up, and its rooms see their leases lost (no new member, their members move once a room of the name can open elsewhere). A release without chappe_cluster fails the start with `{cluster, {chappe_cluster_not_installed, _}}`; any other value with `{cluster, {badarg, Value}}`. |
| `start_timeout` | `10000` | On a cluster, the most `conference/2` waits in all for the region and for a room still starting elsewhere; then `{error, timeout}`. |
| `claim_timeout` | `1000` | Milliseconds a room's start waits for the region's answer to its claim, with `cluster => chappe_cluster`. |
| `drain_ms` | `5000` | On a cluster, how long a clean stop of chappe_mrf spends handing its rooms off to live nodes, in all. |
| `rehome_ms` | `30000` | On a cluster, how long a room that lost its lease keeps trying to move its members to the room that owns its name next. |
| `shared_dir` | unset | `#{freeswitch => Dir, local => Dir}`: the folder FreeSWITCH records into, as the node and as this host see it. Recordings asked with `store => default` must be in it; unset, both paths are the same. |
| `conference_backend` | `native` | The backend of a room started without a `backend` option: `native`, `fs` or a backend module of yours. It is read as each room starts, so changing it at run time routes the new rooms only; the running ones keep theirs. Any other value refuses those rooms with `{error, {bad_setting, conference_backend}}`. `chappe_mrf:rooms/0` lists the rooms of this node by backend ([rollout guide](guides/conference-rollout.md)). |
| `opus_bitrate` | `48000` | The bitrate, in bit/s, of the Opus rtpengine sends an Opus caller of a native 16 kHz room, for a room started without an `opus_bitrate` option. `none` leaves rtpengine its own default, about 22 kbit/s while someone talks. It is read as each room starts, so changing it at run time applies to the new rooms only. Any value but `none` or bits per second within Opus's range (6000 to 510000) refuses every room started without the option, whatever its backend or rate, as a bad `conference_backend` does, with `{error, {bad_setting, opus_bitrate}}` ([conference guide](guides/conference.md#run-an-hd-16-khz-native-room)). |
| `hold_music` | unset | The music `hold/2` plays when it is given no `music`: a file rtpengine reads (a non-empty binary), at 16 or 48 kHz so every codec gets it in its band. Unset, `hold/2` without `music` is `{error, no_music}` ([music on hold guide](guides/music-on-hold.md)). |

```erlang
%% sys.config
[{chappe_mrf, [
    {esl_port, 8084},
    {esl_ip, {10, 0, 0, 5}},
    {esl_allow, ["10.0.0.8", "10.0.0.9"]}
]}].
```

The same at run time, after `chappe_sip:start/1` (it also installs the
loopback INVITE middleware native rooms need):

```erlang
ok = chappe_mrf:start(#{
    esl_port => 8084,
    esl_ip => {10, 0, 0, 5},
    esl_allow => [<<"10.0.0.8">>, <<"10.0.0.9">>]
}).
```

The listener binds 127.0.0.1 by default: the outbound socket has no
authentication, so it does not open to the network unless you say so. Keep
a firewall rule that lets only your FreeSWITCH hosts reach the port too. A
bad `esl_ip` or `esl_allow` returns `{error, {bad_option, ip | allow}}`.

When a listener started by chappe_mrf already runs on `esl_port` (from the
app env, or an earlier `start/1`), `start/1` keeps it only if you ask for
the same `esl_ip` and `esl_allow`. Otherwise it returns
`{error, {listener_running, RunningOpts}}` and the running listener stays
as it is: stop it with `chappe_mrf:stop_listener/0`, then start again.
See [Outbound connections](https://github.com/benoitc/chappe/blob/main/apps/chappe_esl/docs/guides/outbound.md).

## Record options

`record/3`, `record_session/3` and `chappe_mrf_conf:record/3` take, beside
FreeSWITCH's own options:

| Key | Default | What it does |
|---|---|---|
| `store` | unset | `default` adopts the finished file into the recording store (chappe_audio). `record/3` then returns `{ok, Id}`; a session recording, once FreeSWITCH closed it (RECORD_STOP), sends the owner `{recorded, Id}`, and a room's (on mod_conference's stop-recording) the room's listeners `{recorded, Path, {ok, Id}}`. The file is taken in by a job of the store, never in the endpoint or the room. |
| `ref` | the endpoint's call_ref (else its id); the room's name | The call_ref the recording is filed under. |
| `parties` | `[]` | Who is on the call, for the sidecar. |
| `stereo` | `false` | `record_session/3` only. `true` records two channels, the caller on the left and what the endpoint plays on the right, instead of both mixed into one. It goes with that recording only (FreeSWITCH's `RECORD_STEREO`); the channel's variables are left alone. Anything but a boolean is `{error, {bad_option, stereo}}`. |

See [Record a call](https://github.com/benoitc/chappe/blob/main/apps/chappe_audio/docs/guides/record.md).

## connect_caller/3 options

| Key | Default | What it does |
|---|---|---|
| `owner` | the caller | Gets the endpoint's events. |
| `notify` | the owner | Gets the call's `{chappe_sip_b2b, Ref, Event}`. |
| `node` | none | Use this chappe_esl node only, no failover. |
| `select` | `#{}` | `chappe_esl:node_select/1` options for the first node; other up nodes follow. |
| `targets` | none | `[{Node, SipUri}]` to try, bypassing chappe_esl. |
| `user` | `<<"mrf">>` | User of the INVITE to the node (the dialplan extension). |
| `attach_timeout` | `10000` | Milliseconds to wait for the outbound socket. |
| `relay` | `#{}` | Options of `chappe_sip_b2b:relay_async/2`. |
| `media` | `anchor` | Media mode of the B2BUA. Any other `chappe_sip_b2b:create_b2bua/4` option passes through too. |
| `b_headers` | `[]` | Extra headers on the INVITE; `X-Chappe-Call` is added. |

## create_endpoint/1 options

`owner`, `node`, `select`, `targets`, `user` and `attach_timeout` as above,
and:

| Key | Default | What it does |
|---|---|---|
| `sdp` | `chappe_mrf:inactive_sdp()` | The offer to the node. |
| `headers` | `[]` | Extra headers; `X-Chappe-Call` is added. |
| `timeout` | `32000` | Milliseconds for the INVITE. |

## Conference options

Passed to `chappe_mrf:conference/2`.

| Key | Backend | Default | What it does |
|---|---|---|---|
| `backend` | both | the `conference_backend` setting (`native`) | `native` (chappe_mix), `fs` (mod_conference) or a backend module; anything else is `{error, {bad_option, backend}}`. Each backend leaves the other's options alone; a room the setting sends to fs or to a module of yours takes no `rate` (fs: its profile's). |
| `owner` | both | none | The conference stops when it exits; unset, it runs until `chappe_mrf_conf:stop/1`. |
| `notify` | both | the caller | Gets `{chappe_mrf_conf, Conf, Event}`. |
| `anchor_params` | native | `#{}` | rtpengine flags (`#{a, b => map()}`) for a caller moved into the mixer. |
| `endpoint_params` | native | `#{}` | rtpengine flags between the mixer and an endpoint's node (`#{offer, answer => map()}`). |
| `opus_bitrate` | native | the `opus_bitrate` setting (`48000`) | In a 16 kHz room, the bitrate in bit/s of the Opus rtpengine sends an Opus caller; `none` leaves rtpengine its own. Anything but `none` or bits per second from 6000 to 510000 is `{error, {bad_option, opus_bitrate}}`. |
| `focus` | native | `false` | `true` serves RFC 4575 conference-info. |
| `entity` | native | `sip:Name@<this node>` | Conference URI of the focus. |
| `node` | fs | `chappe_esl:node_select/1` | The node that holds the room. |
| `select` | fs | `#{}` | Options for that selection. |
| `profile` | fs | `<<"default">>` | mod_conference profile. |
| `bridge` | fs | `#{}` | `chappe_mrf:bridge/3` options for a caller joined from a call. |
| `join_timeout` | both | fs: `15000`; native: `95000` | fs: milliseconds a member may take to appear in the room; its `join/3`, and a `transfer/3` into the room, wait that long and 5000 more, so the room answers first. native: milliseconds a join (a call's or an endpoint's) may take, its PIN included; past it the join fails with `{error, timeout}` and the room gives back what it took. A call's join whose loopback the mixer already answered gets 3000 more, as its leg B may be the mixer by then: ending it would end the call. An integer from 1 to `95000` on both; any other value is refused with `{error, {bad_option, join_timeout}}`. |
| `refer_policy` | both | none | `fun(Info) -> boolean() \| {reject, Code}` for a REFER to the room; unset, REFERs are refused 403. |
| `replaces_policy` | both | the member itself or a caller it referred | `fun(Info) -> boolean()` for a call whose Replaces names a member; `false` or a crash is 403. Never anonymous callers by default. |
| `dial` | both | `[^^:absolute_codec_string=<dial_codecs>]sofia/<dial_profile>/<target>`, the codec block left out with `inherit` | `fun(Target) -> iodata()`: the dial string of a party a REFER adds; one that crashes refuses the REFER 403. |
| `dial_profile` | both | `<<"external">>` | The sofia profile of the default dial string. |
| `dial_codecs` | both | native: `<<"OPUS,G722,PCMU,PCMA">>` at 16 kHz, `<<"PCMU,PCMA,G722,OPUS">>` at 8 kHz; fs: `inherit` | The codecs the default dial string offers the party, as its leg's `absolute_codec_string`; `inherit` leaves them to FreeSWITCH. Codec names joined by commas, else `{error, {bad_option, dial_codecs}}`. |
| `dial_timeout` | both | `30000` | Milliseconds the added party has to answer. |
| `dial_endpoint` | native | `#{}` | `create_endpoint/1` options (`node`, `select`, `targets`) of the endpoint that dials it. |
| `refer_attach_max` | both | `16` | How many REFERs one REFER operation holds while it runs: the first, its repeats and REFERs from other origins for the same party. Past it a REFER gets 503. A positive integer, else `{error, {bad_option, refer_attach_max}}`. |

Join options (`chappe_mrf_conf:join/3`): `name`, `mute`, `deaf`,
`moderator`, `uri` (who the member is, for a REFER's `method=BYE`); on fs
also `flags`.

PIN options, on both backends unless marked
([Ask callers for a PIN](guides/conference.md#ask-callers-for-a-pin)):

| Key | Default | What it does |
|---|---|---|
| `pin` | none | The PIN the caller enters before it joins: digits and `*`, a binary or an integer. |
| `pin_prompt` | `silence_stream://250` | The file that asks for it. |
| `pin_tries` | `3` | How many entries the caller has; then `{error, bad_pin}`. |
| `pin_timeout` | `5000` | Milliseconds FreeSWITCH waits for one entry. |
| `pin_fail_prompt` | none | Played after the last wrong entry, before the call ends, where the room made the endpoint (fs; native, a caller joined from its INVITE). |
| `join_fail_prompt` | `tone_stream://%(500,500,480,620);loops=3`, a busy tone | native, `{call, Req, Res}`: played when the caller does not get in for any other reason (the room filled or locked meanwhile, the move into the mixer failing, the deadline), before the call ends. |
| `pin_endpoint` | `chappe_esl:node_select/1` | native, `{call, Req, Res}`: `connect_caller/3` options (`node`, `select`, `targets`, `user`, `attach_timeout`, `anchor_params`) of the endpoint the caller enters the PIN on. |
| `endpoint` | none | native, a call: the endpoint the call is on, where the caller enters the PIN. Required with `pin`, else `{error, {bad_option, endpoint}}`. |

When the PIN is wrong:

- a caller that dialed the room (`{call, Req, Res}`, or a call an fs
  room bridged into an endpoint of its own) hears `pin_fail_prompt` and
  its call ends;
- a call your IVR sent to a native room with `endpoint` stays on that
  endpoint, and `join/3` returns `{error, bad_pin}`.

When the PIN is right but the caller does not get in (the room filled or
locked meanwhile, the move into the mixer failing, the deadline):

- a caller that dialed a native room hears `join_fail_prompt` and its
  call ends; nothing is left of it: endpoint, rtpengine session, loopback
  token, place in the room;
- a call your IVR sent stays on its endpoint, and `join/3` returns the
  error.

A PIN option of the wrong kind is `{error, {bad_option, Key}}`.

## Where it lives

- App env: `chappe_mrf_app:start/2`
- Call and endpoint options: `chappe_mrf:connect_caller/3`,
  `chappe_mrf:create_endpoint/1`
- Conference options: `chappe_mrf_conf:start/2`, `chappe_mrf_conf.hrl`
