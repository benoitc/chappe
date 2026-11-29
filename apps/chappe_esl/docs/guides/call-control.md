# Control a call

`chappe_esl_call` drives one FreeSWITCH channel: it runs dialplan
applications and waits for each to finish, collects digits, records, and
tells you about DTMF and the hangup. You need it when Erlang decides what
happens on a call (an IVR, a voicemail, a media bridge) instead of the XML
dialplan.

## When to use it

- Your dialplan hands a channel to Erlang with `socket <host>:<port> async
  full`, and you want to play, collect and record on it.
- You hold an inbound connection and a channel uuid, and want to drive that
  channel.
- You need to know when an application finished, not only that FreeSWITCH
  accepted it.

## Start a call process from an outbound handler

Start the listener as in [Outbound connections](outbound.md), then start a
call process in the handler:

```erlang
-module(my_ivr).
-behaviour(chappe_esl_handler).
-export([handle_channel/3]).

handle_channel(Conn, _Channel, _Args) ->
    {ok, Call} = chappe_esl_call:start(Conn, #{}),
    ok = chappe_esl_call:answer(Call),
    {ok, _} = chappe_esl_call:playback(Call, "/sounds/welcome.wav"),
    ok = chappe_esl_call:hangup(Call).
```

The call process becomes the connection's controlling process and sends
`myevents`. The handler process is its owner: it receives the call's
messages, and the call is cleaned up when it exits.

To let another process own the call, pass it and return from the handler:

```erlang
handle_channel(Conn, _Channel, Owner) ->
    {ok, Call} = chappe_esl_call:start(Conn, #{owner => Owner}),
    Owner ! {new_call, Call},
    ok.
```

The connection stays open after the handler returns, because it now follows
the call process.

## Start a call process on an inbound connection

Pass the channel uuid:

```erlang
{ok, Conn} = chappe_esl:connect(#{host => "fs1", port => 8021}),
{ok, Call} = chappe_esl_call:start(Conn, #{uuid => Uuid}).
```

The call sets a `Unique-ID` filter and subscribes to every event, so use one
connection per call.

## Run an application and wait for it

```erlang
{ok, Event} = chappe_esl_call:exec(Call, "playback", "/sounds/menu.wav"),
<<"FILE PLAYED">> =
    chappe_esl_event:header(<<"Application-Response">>, Event).
```

`exec/4` takes options:

```erlang
{error, timeout} =
    chappe_esl_call:exec(Call, "park", "", #{timeout => 5000}),
{ok, AppUuid} =
    chappe_esl_call:exec(Call, "playback", "/sounds/hold.wav", #{wait => false}).
```

With `wait => false` the completion arrives later as
`{chappe_esl_call, Call, {complete, <<"playback">>, Event}}`. When the caller
and the owner are different processes, it can reach the owner before the caller
gets its `{ok, AppUuid}`.

## Collect digits

```erlang
{ok, Digits} = chappe_esl_call:play_and_get_digits(Call, #{
    file => <<"/sounds/enter-pin.wav">>,
    min => 4,
    max => 4,
    tries => 3,
    timeout => 5000,
    terminators => <<"#">>
}).
```

`Digits` is `<<>>` when the caller entered nothing.

## Let a key stop a playback

Give `playback/3` the keys that stop it. The completion event names the key
that did, `<<>>` when the file played to the end:

```erlang
{ok, Ev} = chappe_esl_call:playback(Call, "/sounds/menu.wav",
                                    #{terminators => <<"0123456789*#">>}),
case chappe_esl_event:header(<<"variable_playback_terminator_used">>, Ev) of
    <<>> -> played;
    Key -> {stopped, Key}
end.
```

The keys go with that one playback: the argument starts with
`%[playback_terminators=...]`, which FreeSWITCH reads as variables of that
application only, so the channel's variables are left alone. Without
`terminators`, FreeSWITCH stops a playback on `*` unless the channel sets
`playback_terminators`. The owner still gets `{dtmf, Key}`. A playback
given `terminators` keeps `event-lock` (`lock => false` is refused): no
other application runs inside it and changes the key it reports.

Stop what the channel plays from your code:

```erlang
ok = chappe_esl_call:break(Call),        % uuid_break
ok = chappe_esl_call:break(Call, all).   % uuid_break all: the queue goes too
```

When no media application runs (nothing, or a `set` ahead of the prompt),
the break waits for the oldest media request you sent (a playback, a
recording, a prompt collecting digits, with `wait` or not) and stops it
once it starts; it is dropped when that one has already ended by then.
`break/2` with `all` answers the requests it drops `{error, flushed}`.

A list of playbacks stops as a whole with `break_count/1`: give each
playback the count read before the list, and the next one is refused
with `{error, stopped}` once a break came, even between two files:

```erlang
N = chappe_esl_call:break_count(Call),
{ok, _} = chappe_esl_call:playback(Call, "/sounds/a.wav", #{break_count => N}),
%% a break came meanwhile: refused, nothing sent
{error, stopped} =
    chappe_esl_call:playback(Call, "/sounds/b.wav", #{break_count => N}).
```

## Play music on hold

`hold/2` plays music to the caller until `unhold/1`: a stream, or a file by
its absolute path with its extension (looped), by default the channel's
`hold_music`, and silence when there is none:

```erlang
ok = chappe_esl_call:hold(Call, #{music => <<"local_stream://moh">>}),
%% ...
ok = chappe_esl_call:unhold(Call).
```

The music replaces what the channel sends: `uuid_displace <uuid> start
<music> 0 l`, then `stop`. Both are api commands, so the music is no
application, nothing queues behind it and it is never sent again. Not
`uuid_hold`: it stops the channel's audio and plays its music only to a
channel bridged to this one.

A channel the dialplan `socket` application parked sends frames to replace
only when `send_silence_when_idle` was set before it:

```xml
<action application="set" data="send_silence_when_idle=-1"/>
<action application="socket" data="10.0.0.5:8084 async full"/>
```

Without it `hold/2` returns `{error, {not_set, send_silence_when_idle}}`. A
music FreeSWITCH cannot open (a missing file, a stream it does not know) is
`{error, {music, <<"-ERR Cannot displace session!">>}}`.

No application waits behind the music. One you send while held (a
playback, a recording) stops it first, its `uuid_displace stop` on the
wire before the application, and so does `break/1,2` (with `all`, everything
else is broken too). `hangup/1,2` goes out at once, with no stop: the
music goes with the channel. Starts and stops go out one after the other,
each after the one before. The owner hears every hold that ends other
than by `unhold/1`, once the stop ran:

```erlang
receive
    {chappe_esl_call, Call, {unheld, {exec, App}}} -> {ended_by, App};
    {chappe_esl_call, Call, {unheld, stopped}} -> break;
    {chappe_esl_call, Call, {unheld, ended}} -> music_was_gone;
    {chappe_esl_call, Call, {unheld, hangup}} -> hung_up
end.
```

`ended` is a stop that found no music (removed another way). After any
of them `hold/2` works again; after a hangup `hold/2` and `unhold/1`
return `{error, hangup}`.

To stop a session recording at once, whatever the channel runs, use the api
form:

```erlang
ok = chappe_esl_call:record_session_stop(Call, "/recordings/call.wav", #{now => true}).
```

## Record

Record the caller for at most 30 seconds:

```erlang
{ok, _} = chappe_esl_call:record(Call, "/recordings/msg.wav", #{max_secs => 30}).
```

A voicemail: a beep first, the `#` key ends it, and the file at 16 kHz
whatever the codec:

```erlang
{ok, Ev} = chappe_esl_call:record(Call, "/recordings/vm.wav", #{
    beep => true, terminators => <<"#">>, rate => 16000, max_secs => 120
}).
```

`beep` is `true` (half a second at 1 kHz) or a file; one that does not play
returns `{error, {beep, Response}}` and nothing is recorded. `terminators`
and `rate` (`record_sample_rate`) go with this recording only.

Record the whole session in the background:

```erlang
ok = chappe_esl_call:record_session(Call, "/recordings/call.wav"),
%% ...
ok = chappe_esl_call:record_session_stop(Call, "/recordings/call.wav").
```

To record the caller on the left and what FreeSWITCH plays on the right,
pass `stereo => true`. `RECORD_STEREO` goes with this recording only
(`record_session <path> {RECORD_STEREO=true}`): the channel's variables
are left alone, and another recording on the channel is not affected:

```erlang
ok = chappe_esl_call:record_session(Call, "/recordings/call.wav", #{stereo => true}).
```

## Other helpers

```erlang
ok = chappe_esl_call:set(Call, "language", "fr"),
ok = chappe_esl_call:export(Call, "account", "42"),
ok = chappe_esl_call:send_dtmf(Call, "1234#"),
{ok, _AppUuid} = chappe_esl_call:conference(Call, "sales", #{flags => [moderator]}),
ok = chappe_esl_call:audio_fork_start(Call, "wss://asr.example/ws", #{mix => mono, rate => 16000}),
ok = chappe_esl_call:audio_fork_stop(Call),
{ok, _} = chappe_esl_call:api(Call, "uuid_getvar " ++ Uuid ++ " language"),
ok = chappe_esl_call:hangup(Call, "USER_BUSY").
```

`conference/3` returns once FreeSWITCH accepted the command; its completion
arrives when the member leaves.

## Fork the audio to a websocket

`audio_fork_start/3` sends the channel audio to a websocket server, for
example a speech recognizer. It speaks mod_audio_fork by default. If your
node runs mod_audio_stream instead, pass `module => audio_stream`:

```erlang
ok = chappe_esl_call:audio_fork_start(Call, "wss://asr.example/ws", #{
    module => audio_stream,
    mix => mono,
    rate => 16000,
    metadata => <<"{\"call\": \"42\"}">>
}),
%% ...
ok = chappe_esl_call:audio_fork_stop(Call).
```

| Option | Default | Meaning |
|---|---|---|
| `module` | `audio_fork` | `audio_fork` sends `uuid_audio_fork`, `audio_stream` sends `uuid_audio_stream`. |
| `mix` | `mono` | `mono` (caller only), `mixed` (both in one channel) or `stereo` (one channel each). |
| `rate` | `16000` | Sample rate in Hz. For mod_audio_stream, 8000 and 16000 are sent as `8k` and `16k`. |
| `metadata` | none | Text sent to the server as the first frame. |
| `bugname` | `audio_fork` | mod_audio_fork only: the fork's name, so one channel runs several. mod_audio_stream has one fork per channel and refuses it. |

The call remembers which module and bug name started each fork:
`audio_fork_stop/1` and the cleanup when the owner dies send each its stop.
Any other `module` returns `{error, {bad_option, module}}`.

A stereo fork on mod_audio_stream sends only while both directions carry
audio. This is how FreeSWITCH and mod_audio_stream build the two channels:
with nothing bridged to the channel, or while you play into it (a
`uuid_broadcast` into the other leg), the server gets nothing. To get audio
whenever the caller speaks, fork with `mix => mono` (the caller alone), or
`mix => mixed` for both directions in one channel. mod_audio_stream 1.1
takes only these three mixes.

Pause, resume, talk to the server or stop one fork. The last argument
names the forks (`#{}` for all of them, `#{bugname => B}`, `#{module => M}`):

```erlang
ok = chappe_esl_call:audio_fork_pause(Call, #{bugname => <<"asr">>}),
ok = chappe_esl_call:audio_fork_resume(Call, #{}),
ok = chappe_esl_call:audio_fork_send_text(Call, <<"{\"type\": \"mark\"}">>, #{}),
ok = chappe_esl_call:audio_fork_stop(Call, #{bugname => <<"asr">>}).
```

Pause keeps the WebSocket open and stops the audio. With no fork running
that the selection names, they return `{error, not_forking}`.

## Receive the call's messages

The owner receives:

```erlang
receive
    {chappe_esl_call, Call, {dtmf, Digit}} -> Digit;
    {chappe_esl_call, Call, {hangup, Cause}} -> Cause;
    {chappe_esl_call, Call, {complete, App, Event}} -> {App, Event};
    {chappe_esl_call, Call, {event, Event}} -> chappe_esl_event:name(Event);
    {chappe_esl_call, Call, linger} -> final_events_follow;
    {chappe_esl_call, Call, disconnect} -> nothing_more_coming;
    {chappe_esl_call, Call, closed} -> closed
end.
```

`linger` means the channel hung up, the final events still follow and the
socket stays open. `disconnect` means FreeSWITCH sends nothing more on this
connection. Neither ends a request in flight or the call process: `closed`
does, and it is the only message that says the process stopped. Ignore the
first two if you have no use for them, but do not crash on them.

Start the call with `ref => Ref` (an opaque binary, such as your call's
correlation id) and read it back with `chappe_esl_call:ref/1`. The
messages keep their `{chappe_esl_call, Call, Msg}` shape with or without
a ref, so one `receive` matches them all.

## Run a slow command

`api/2` returns when FreeSWITCH answers, 10 seconds at most. The call process
does not wait with you: your exec timeouts fire, other callers get answers, and
if your process dies the forks stop and the channel is killed.

FreeSWITCH still runs a synchronous `api` on the thread that sends this
connection's events, so a slow one holds back the hangup, DTMF and completions
on the node until it returns. If you need them during a slow command, send it
with `bgapi`, on the connection you gave `start/2`:

```erlang
{ok, _JobUuid} = chappe_esl:bgapi(Conn, ["uuid_broadcast ", Uuid, " /sounds/hold.wav aleg"]).
```

It returns once FreeSWITCH took the command, without its result. If you need the
result, run the command on another connection: `chappe_esl:node_api/2`, or
`chappe_esl:bgapi_await/2` on a connection of your own.

## Without a call process

If your process already controls a connection, `exec/5` waits for one
completion in place. Subscribe to the channel's events first (here an
outbound connection, so the uuid can be `undefined`):

```erlang
ok = chappe_esl:myevents(Conn, plain),
{ok, Event} = chappe_esl_call:exec(Conn, undefined, "answer", "", #{}).
```

Other messages that arrive meanwhile stay in your mailbox.

## Notes

- FreeSWITCH expands `${var}` and, unless `switch.conf` sets
  `api-expansion` to false, `${api(args)}` (`${system(...)}` among them) in
  every application argument before the application runs. The typed
  helpers (`speak`, `say`, `playback`, `play_and_get_digits`, `record`,
  `record_session`, `hold`, `set`, `export`, `multiset`, `send_dtmf`) refuse text
  holding `${` with `{error, {bad_option, Key}}`, so text from a caller or
  a database cannot run commands on the node. `exec/3,4` is raw: what you
  pass is expanded. Set `api-expansion` to false on nodes that do not need
  it.

- Applications run one after the other (`event-lock`). A request queued
  behind a long one waits for it; its timeout counts from when you sent it.
- A timeout stops the application with `uuid_break`: at once when it is
  running, or as soon as it starts when it is still queued. Its late
  completion is dropped. `uuid_break` stops media (playback, prompts,
  record); an application that plays nothing, such as `park`, keeps running.
- With `exec/5`, a timed out application that is running gets `uuid_break`;
  one still queued gets `uuid_break <uuid> all`, which also flushes the
  applications queued behind it. Its late completion stays a plain event in
  your mailbox.
- Requests in flight end with `{error, hangup}` at the hangup and
  `{error, closed}` when the connection goes. Later requests return
  `{error, hangup}`.
- When the owner exits before the hangup, the call stops the audio forks
  (with `uuid_audio_fork` or `uuid_audio_stream`, as they were started) and
  session recordings it started, sends `uuid_kill`, and closes the
  connection. Start it with `cleanup => false` to skip this. `stop/1` closes
  the connection and leaves the channel alone.
- An argument longer than 1024 bytes, or with a line break, is sent in the
  sendmsg body.
- Paths and arguments may contain spaces and quotes: the helpers quote and
  escape them where FreeSWITCH splits arguments (record, record_session,
  play_and_get_digits, uuid_record, the fork metadata). With `exec/3,4` you
  pass the argument string as FreeSWITCH reads it.
- `audio_fork_start/3` needs mod_audio_fork, or mod_audio_stream with
  `module => audio_stream`, on the node. Each module allows one fork per
  channel (mod_audio_fork through its default bug name, `audio_fork`).
- Use mod_audio_stream v1.1.0 or newer: earlier versions compare the
  websocket upgrade response headers case-sensitively, so a server sending
  lowercase names fails with "WebSocket upgrade failed" and gets no audio.
- A fork you start with `api/2` instead is not tracked: stop it yourself.
- A fork counts as started as soon as you ask, so an owner dying before
  FreeSWITCH answers still stops it. A refused start takes it back, unless a
  fork of that module was already running.
- Requests from one process run in the order you make them. Requests made at
  the same time from several processes have no set order on the wire.

## Where it lives

- Modules: `chappe_esl_call` (the call process and typed helpers), `chappe_esl_exec` (the execute and its completion wait); why there are two is in the [design overview](../design/overview.md#call-control-why-two-modules)
- Tests: `apps/chappe_esl/test/chappe_esl_call_SUITE.erl`
- Lab: `make interop-esl` (`chappe_esl_live_SUITE`); chappe_mrf drives it in `make interop-mrf`
