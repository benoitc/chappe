# Answer a caller with a menu

`chappe_mrf:connect_caller/3` answers an incoming INVITE by bridging it,
anchored in rtpengine, to a FreeSWITCH node, and gives you the node's
channel as an endpoint. Use it for an IVR, a voicemail or any call where
Erlang decides what the caller hears.

## When to use it

- The caller should hear prompts and press digits before anything else.
- You record or stream the caller's audio.
- You want to move the caller somewhere else afterwards (see
  [Bridge a caller](bridge.md)).

## Connect the caller

Call it from the INVITE handler. The handler then drives the endpoint:

```erlang
ok = chappe_sip:invite(fun(Req, Res) ->
    {ok, Ep, B2b} = chappe_mrf:connect_caller(Req, Res, #{}),
    menu(Ep, B2b)
end).
```

chappe_esl picks the node (`node_select/1`, fewest sessions first); the
other up nodes follow on 408, 503 or a transport error. Pass `node => fs1`
to pin one, or `select => #{tags => [ivr]}`.

The call runs in its own process (`chappe_sip_b2b:relay_async/2`), so the
handler is free. The handler owns the endpoint: when it exits, the channel
is killed.

## Play a menu and collect a digit

```erlang
menu(Ep, B2b) ->
    case chappe_mrf:play_collect(Ep, #{file => <<"/media/menu.wav">>,
                                       max => 1, timeout => 8000}) of
        {ok, <<"1">>} -> chappe_mrf:play(Ep, <<"/media/sales.wav">>);
        {ok, <<"9">>} -> chappe_sip_b2b:hangup(B2b, #{});
        {ok, _} -> menu(Ep, B2b)
    end.
```

`play_collect/2` takes `min`, `max`, `tries`, `timeout`, `terminators`,
`invalid_file` and `digit_timeout`; `{ok, <<>>}` means no digit came. With
`result => full` you also get the terminator pressed and the last entry
the `regexp` refused:

```erlang
{ok, #{digits := Pin, terminator := <<"#">>, invalid := <<>>}} =
    chappe_mrf:play_collect(Ep, #{file => <<"/media/pin.wav">>, max => 6,
                                  regexp => <<"\\d{4,6}">>, result => full}).
```

## Let the caller stop a prompt

A caller who knows the menu presses a key while the prompt plays. Give
`play/3` the keys that stop it:

```erlang
case chappe_mrf:play(Ep, [<<"/media/welcome.wav">>, <<"/media/menu.wav">>],
                     #{terminators => <<"0123456789*#">>}) of
    {ok, {stopped, Key}} -> choose(Ep, Key);
    ok -> menu(Ep)
end.
```

- `{ok, {stopped, Key}}`: the caller pressed `Key`, the prompt stopped at
  once, and the rest of the list did not play.
- `ok`: the prompt played to the end.
- A key not in `terminators` does not stop it.
- The owner still gets `{chappe_mrf, Ep, {dtmf, Key}}` for every key.

The keys go with that one playback (`%[playback_terminators=...]` before
the file): no channel variable changes, so another process driving the
endpoint is not affected. Without `terminators`, `play/3` returns `ok` as
before, and FreeSWITCH stops a playback on `*` unless the channel sets
`playback_terminators`.

To stop a prompt from your own code, for example when a timer fires:

```erlang
ok = chappe_mrf:stop_play(Ep).
```

The `play/3` waiting on it returns `ok` as if the prompt had ended, and a
list stops there: the files after it do not play, even when the stop
comes between two files. A prompt sent but not started yet is stopped
once it starts. `stop_play(Ep, all)` also drops the commands queued
behind it; each gets `{error, flushed}`.

`terminators` keep FreeSWITCH's event lock (`lock => false` is refused):
no other application runs inside the prompt, so the key `play/3` returns
is the one that stopped it.

## Know how a prompt played

`play/3` returns `{error, not_found}` for a file the node cannot find.
`play_info/3` also tells you how long it played:

```erlang
{ok, #{ms := Ms, response := <<"FILE PLAYED">>}} =
    chappe_mrf:play_info(Ep, <<"/media/news.wav">>, #{offset => 8000 * 30,
                                                      limit_secs => 20}).
```

`offset` starts that many samples into the file (30 s of an 8 kHz file
here); `limit_secs` (2 or more) stops it after that many seconds.

## Record and play back

```erlang
ok = chappe_mrf:record(Ep, <<"/media/msg-42.wav">>, #{max_secs => 30}),
ok = chappe_mrf:play(Ep, <<"/media/msg-42.wav">>).
```

The path is on the FreeSWITCH node.

## Leave a voicemail

Play the greeting, beep, record until the caller presses `#`, then play
the message back:

```erlang
_ = chappe_mrf:play(Ep, <<"/media/leave-a-message.wav">>),
ok = chappe_mrf:record(Ep, <<"/media/msg-42.wav">>, #{
    beep => true, terminators => <<"#">>, rate => 16000,
    max_secs => 120, silence_thresh => 200, silence_hits => 5
}),
ok = chappe_mrf:play(Ep, <<"/media/msg-42.wav">>),
#{call_ref := CallRef} = chappe_mrf:info(Ep),
{ok, Id} = chappe_mrf_store:adopt(<<"/media/msg-42.wav">>, CallRef, #{}).
```

| Option | Meaning |
|---|---|
| `beep` | `true` plays a half second 1 kHz tone first, a file plays that file. A beep that does not play is `{error, {beep, Response}}`, and nothing is recorded. |
| `terminators` | The keys that end the message. Without it, FreeSWITCH ends it on `*`. |
| `rate` | The file's sample rate, for example 16000 for a wideband message whatever the caller's codec. Without it the file is at the codec's rate: 8000 for PCMU, 16000 for G.722, 48000 for Opus. |

`terminators` and `rate` go with this recording only: the channel's
variables are left alone.

Play the message back before you adopt it. Adopting moves the file out of
the folder FreeSWITCH shares with you, so `record/3` with
`store => default` stores it at once and leaves nothing to play.

## Record the session

Record the whole session, both directions, until `record_session_stop/2`
or the hangup:

```erlang
ok = chappe_mrf:record_session(Ep, <<"/media/call-42.wav">>),
%% ...
ok = chappe_mrf:record_session_stop(Ep, <<"/media/call-42.wav">>).
```

Both directions are mixed into one channel. Pass `stereo => true` to keep
them apart, the caller on the left and what the endpoint plays on the
right:

```erlang
ok = chappe_mrf:record_session(Ep, <<"/media/call-42.wav">>, #{stereo => true}).
```

The file is at the rate of the channel's codec (16000 Hz for a G.722
caller). With `store => default` it goes to the recording store once
FreeSWITCH closes it, see
[record a call](https://github.com/benoitc/chappe/blob/main/apps/chappe_audio/docs/guides/record.md).

## React to events

The owner gets `{chappe_mrf, Ep, Event}`:

```erlang
receive
    {chappe_mrf, Ep, {dtmf, Digit}} -> Digit;
    {chappe_mrf, Ep, {hangup, Cause}} -> Cause;
    {chappe_mrf, Ep, {node_down, Node}} -> Node
end.
```

Ask for more with `events` when you connect the caller or create the
endpoint:

```erlang
{ok, Ep, B2b} = chappe_mrf:connect_caller(Req, Res, #{
    events => [playback_start, playback_stop,
               {custom, <<"mod_audio_fork::connect">>},
               {channel, <<"CHANNEL_BRIDGE">>}]
}),
receive
    {chappe_mrf, Ep, {playback_start, File}} -> File;
    {chappe_mrf, Ep, {playback_stop, File, <<"done">>}} -> File;
    {chappe_mrf, Ep, {custom, Subclass, Ev}} -> {Subclass, Ev};
    {chappe_mrf, Ep, {channel, Name, Ev}} -> {Name, Ev}
end.
```

The call's events (`{chappe_sip_b2b, Ref, Event}`, `{done, Why}` at the
end) go to the `notify` option, the handler by default.

## Other commands

| function | what it does |
|----------|--------------|
| `send_dtmf/2` | send digits to the caller |
| `set/3`, `set/2` | set a channel variable, or a map of them (multiset) |
| `export/3` | set a variable on the channel and the channel it is bridged to |
| `var/2`, `vars/1` | read one variable (`undefined` when unset), or all of them |
| `mute/2`, `unmute/2` | mute what the caller says (`read`) or hears (`write`) |
| `api/2` | run an api command on the endpoint's node |
| `execute/3` | run any dialplan application and wait for it |
| `execute/4` | the same with options; `wait => false` returns `{ok, AppUuid}` at once and the owner gets `{chappe_mrf, Ep, {complete, App, Ev}}` |
| `fork_audio_start/3`, `fork_audio_stop/1` | stream the audio to a WebSocket (mod_audio_fork, or `module => audio_stream`); `bugname` names one of several forks, `mix => stereo` puts the caller left and the node right |
| `fork_audio_pause/1,2`, `fork_audio_resume/1,2` | stop and restart the audio of the forks (all, or `#{bugname => B}`), the WebSocket stays open |
| `fork_audio_send_text/2,3` | send a text frame to the fork's server |
| `stop_play/1,2` | stop what the endpoint plays or records now (`uuid_break`); with `all` also what is queued |
| `hold/2`, `unhold/1` | rtpengine plays music to the caller until `unhold/1`, see [Music on hold](music-on-hold.md) |
| `modify/2` | `hold`, `unhold` (FreeSWITCH's `uuid_hold`: the caller hears silence), or a new SDP on an endpoint of `create_endpoint/1` |
| `destroy/1` | hang up and free the endpoint |

A stereo fork with `module => audio_stream` sends only while both
directions carry audio: FreeSWITCH and mod_audio_stream build it that way.
On an endpoint that is not bridged, or while you play into it, the
WebSocket gets nothing. Use `mix => mono` for the caller alone, or
`mix => mixed` for both directions in one channel, when you need audio
whatever the other side does.

## Say numbers and speak text

`say/3` reads a number, a date or digits with the node's mod_say module
(mod_say_en for English) and its sound files. `speak/3` runs a text to
speech module: mod_flite in the lab, a vendor module in production.

```erlang
ok = chappe_mrf:say(Ep, <<"42">>, #{type => number}),
ok = chappe_mrf:say(Ep, integer_to_binary(erlang:system_time(second)),
                    #{type => current_time}),
ok = chappe_mrf:say(Ep, <<"1234">>, #{type => number, method => iterated}),
ok = chappe_mrf:speak(Ep, <<"Your call is important to us">>,
                      #{engine => <<"flite">>, voice => <<"kal16">>}).
```

`say/3` takes `language` (`<<"en">>`), `type`, `method` (`pronounced`,
`iterated`, `counted`) and `gender`. FreeSWITCH needs the language in its
configuration, with where its sound files are:

```xml
<section name="languages">
  <language name="en" say-module="en" sound-prefix="/usr/share/sounds/en/us/callie">
    <phrases><macros/></phrases>
  </language>
</section>
```

`speak/3` without `engine` and `voice` uses the channel's `tts_engine` and
`tts_voice`.

For HD callers, use a voice that speaks at 16 kHz. mod_flite speaks every
voice at 16 kHz (its `kal` plays `kal16`): a G.722 or Opus caller hears it
in wideband, a PCMU caller at 8 kHz. The same holds for prompt files:
record them at 16 kHz, since FreeSWITCH only resamples an 8 kHz file and
an HD caller hears it narrowband.

## Detect tones and faxes

mod_spandsp listens on the channel and tells the owner what it heard. Tone
descriptors (busy, ringback, a beep) live in the node's `spandsp.conf`:

```erlang
ok = chappe_mrf:detect_tones(Ep, <<"call_progress">>),
ok = chappe_mrf:detect_fax(Ep),
receive
    {chappe_mrf, Ep, {tone, <<"BUSY_TONE">>}} -> busy;
    {chappe_mrf, Ep, {fax, detected}} -> fax
end,
ok = chappe_mrf:stop_detect_tones(Ep).
```

`detect_fax/2` takes `tone` (`cng`, a calling fax, or `ced`, an answering
one) and `timeout` in seconds.

## Follow the call

Give the call's ref and the endpoint carries it: the INVITE to the node has
it as `X-Chappe-Call` (FreeSWITCH logs it as `variable_sip_h_X-Chappe-Call`),
the endpoint's own id goes as `X-Chappe-Endpoint`, and `info/1` returns it.

```erlang
{ok, Ep, B2b} = chappe_mrf:connect_caller(Req, Res, #{call_ref => Ref}),
#{call_ref := Ref} = chappe_mrf:info(Ep).
```

Without it, `X-Chappe-Call` is the endpoint's random id, as before.

## Deploy FreeSWITCH nodes

Turn API expansion off on production nodes, in `switch.conf`:

```xml
<configuration name="switch.conf" description="Core Configuration">
  <settings>
    <param name="api-expansion" value="false"/>
  </settings>
</configuration>
```

FreeSWITCH expands `${var}` in every application argument, and with API
expansion on (its default) also `${api(args)}`, so text that reaches an
application can run an API command such as `system`. The typed helpers
refuse text holding `${`; this setting is the defence in depth for raw
`chappe_mrf:execute/3,4` callers and for dialplans. The chappe labs run with it off.

## Notes

- A command blocks the process that calls it, not the endpoint: digits
  keep reaching the owner during a long playback.

## Where it lives

- Modules: `chappe_mrf` (API), `chappe_mrf_endpoint` (one per channel),
  `chappe_mrf_esl` (the outbound socket handler); commands run on
  `chappe_esl_call`
- Tests: `apps/chappe_mrf/test/chappe_mrf_SUITE.erl` (fakes),
  `chappe_mrf_live_SUITE.erl`
- Lab: `make interop-mrf` (`apps/chappe_mrf/interop/`); the demo SBC has an
  IVR on `2000` (`make demo`)
