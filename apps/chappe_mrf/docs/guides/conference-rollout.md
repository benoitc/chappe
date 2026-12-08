# Roll native rooms out, and back

This guide moves your conferences from FreeSWITCH rooms (`fs`) to native
rooms (chappe_mix behind rtpengine), and back if you need to. Read it
before you turn native rooms on in production, and keep it at hand for
the day a native room misbehaves and you want new rooms on FreeSWITCH
again while the running ones finish.

## When to use it

- You run fs rooms today and want to try native ones on part of your
  traffic first.
- Native rooms run, and you want to send every new room to FreeSWITCH
  without cutting a call.

## Pre-flight checklist (16 kHz native rooms)

Before routing live traffic to native 16 kHz rooms, verify the media
plane:

- **rtpengine version:** L16/16000 support is required (tested on
  mr26.3.1.4; upstream tags carry it from mr13.4.1.1; Ubuntu 24.04's
  11.5.1.18 has no L16). Start rtpengine with
  `--audio-player=play-media` if rooms play prompts.
- **Port range:** widen rtpengine's UDP port range for the expected peak
  of anchored calls (each caller holds an RTP/RTCP pair on both sides of
  the anchor; running out of ports fails new joins).
- **Opus bitrate:** keep `opus_bitrate` at its default (`48000`) so
  rtpengine encodes wideband Opus toward Opus listeners instead of its
  default ~22 kbit/s.
- **CPU headroom:** in a 16 kHz native room, rtpengine transcodes every
  caller to and from L16, including PCMU legs. Indicative numbers on
  Linux (`apps/chappe_mix/test/audit/PERF.md`): about 0.02 BEAM cores
  per 4-party room and about 0.015 rtpengine cores per 4-party room of
  PCMU callers (more for Opus/G.722). Confirm CPU headroom on your host
  before widening the canary.

## Give each room the options of both backends

The `conference_backend` setting picks the backend of a room started
without a `backend` option. Each backend ignores the other's options, so
one map serves both:

```erlang
Opts = #{
    %% native: a 16 kHz mixer, callers and mixer on rtpengine's host side
    rate => 16000,
    anchor_params => #{b => #{direction => [<<"host">>, <<"host">>]}},
    dial_endpoint => #{node => fs1},
    %% fs: the node and its 16 kHz conference profile
    node => fs1,
    profile => <<"wideband">>,
    bridge => #{anchor_params => ToFs},
    %% both
    focus => true
},
{ok, Conf} = chappe_mrf:conference(Name, Opts).
```

A room the setting sends to fs, or to a backend module of yours, takes
no rate: its rate is its profile's, so name the profile that matches. A
room given `backend => fs` and a `rate` is still refused with
`{error, {unsupported, rate}}`, and so is a `rate` without `backend` when
the setting says native and an fs room of that name runs already.
`chappe_mrf:dial_codecs/1` follows the setting too: `inherit` while it
says fs.

A setting that is not `native`, `fs` or a backend module that loads
refuses every room started without `backend`, with
`{error, {bad_setting, conference_backend}}`; a bad `backend` option is
`{error, {bad_option, backend}}`.

## Roll out by room or dialed number

Pick the backend per room or dialed number while you try native: leave
the setting at `fs`, and give `backend => native` to the rooms or
numbers you move first.

```erlang
ok = application:set_env(chappe_mrf, conference_backend, fs),
{ok, Trial} = chappe_mrf:conference(<<"team-a">>, Opts#{backend => native}),
{ok, Other} = chappe_mrf:conference(<<"team-b">>, Opts).  %% fs
```

To gate by dialed number in your INVITE handler, add `backend => native`
only for the canary list while keeping one options map for both
backends:

```erlang
RoomOpts =
    case lists:member(DialedUser, CanaryNumbers) of
        true -> Opts#{backend => native};
        false -> Opts
    end,
{ok, Conf} = chappe_mrf:conference(DialedUser, RoomOpts).
```

Once the canary holds, set the setting to `native` (the default) and
drop the per-room `backend`:

```erlang
%% sys.config
[{chappe_mrf, [{conference_backend, native}]}].
```

## What to watch during canary

Check both the mixer's own counters and rtpengine while canary rooms run:

```erlang
%% Mixer room process stats and per-leg counters
#{overruns := Overruns, late := LateHist} = chappe_mix:stats(MixConf),
Legs = [
    maps:with(
        [id, lost, concealed, late, dropped, underruns, prefill, prefill_shrunk],
        L
    )
 || L <- chappe_mix:legs(MixConf)
].
```

- **Tick health (`stats/1`):** `overruns` should stay 0 (sustained
  overruns mean the scheduler is saturated) and p99 tick lateness inside
  5 ms.
- **Leg health (`legs/1`):** `dropped` (jitter-buffer depth overflows)
  should stay 0 on normal links; `lost` and `concealed` track network
  loss; `prefill` growing and staying at `depth - 1` indicates sustained
  jitter or a shifted upstream clock.
- **rtpengine:** watch CPU utilization, active sessions, and free UDP
  ports; watch logs for `Ran out of ports` or codec negotiation errors.
- **Qualification baseline:** compare against the measured quality
  margins and known caveats in
  [`apps/chappe_mix/test/audit/QUALITY.md`](https://github.com/benoitc/chappe/blob/main/apps/chappe_mix/test/audit/QUALITY.md).

## Roll back

Roll back immediately if you see sustained tick `overruns`, rising
`dropped` frames across rooms, rtpengine CPU or port exhaustion, or
listener audio complaints.

Set the setting to `fs` on every node that opens rooms:

```erlang
ok = application:set_env(chappe_mrf, conference_backend, fs).
```

Every room started from then on runs on FreeSWITCH. The native rooms that
run already keep running, with their members and their calls, and end as
they always do: when you stop them or their owner exits. A caller who
joins a running native room by its name lands in that room, not in a new
fs one.

Watch the native list drain:

```erlang
chappe_mrf:rooms().
%% #{native => [<<"team-a">>], fs => [<<"team-b">>, <<"team-c">>]}
```

`rooms/0` lists the rooms running on this node, by backend. When
`native` is empty, no native room runs here any more.

## Notes

- The setting is read as each room starts. Changing it never moves a
  running room: there is no move from native to fs.
- On a cluster, set it on every node: a room starts on the node that
  claims its name, with that node's setting.
- A backend that cannot start (an fs node down, say) fails the new rooms
  as a room given that backend would. Running rooms are not touched.
- A room keeps the backend it started on in its options, so a room that
  takes its members over on another node (a cluster handoff) keeps it
  too.

## Where it lives

- Setting: `conference_backend`, in
  [configuration](../configuration.md#application-environment).
- Code: `chappe_mrf_conf_backend:listed/2` (the backend of a room as it
  starts) and `rooms/0`.
- Tests: `chappe_mrf_SUITE` (`conference_backend_setting`,
  `rooms_by_backend`), and `chappe_mrf_continuous_live_SUITE`, whose fs
  case opens its room through the setting.
