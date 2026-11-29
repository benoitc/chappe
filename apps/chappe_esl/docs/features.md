# Features

What chappe_esl does today, and what is planned. Use this to see whether a
capability exists before you reach for it.

## Current

- Inbound connect and authenticate against `mod_event_socket`. A refused
  password returns `{error, {auth_failed, ReplyText}}`; an ACL rejection
  (text/rude-rejection) returns `{error, {rejected, Text}}`.
- `api/2,3` (synchronous, returns the response body). A body starting with
  `-ERR` returns `{error, Text}`; no reply within the timeout returns
  `{error, timeout}` without exiting the caller.
- `bgapi/2` (returns a Job-UUID) and `bgapi_await/2,3` (waits for the
  BACKGROUND_JOB result).
- `subscribe/2` and `events/3` (plain, json, xml formats).
- `execute/3,4` (sendmsg execute with event-lock), `sendmsg/3` (headers only)
  and `sendmsg/4` (headers and a body, Content-Length added).
- `filter/2`, `sendevent/3` and `sendevent/4` (with a body).
- `myevents/2,3` (one channel's events), `nixevent/2` and `noevents/1`.
- A command on a connection that is gone returns `{error, closed}`.
- Event delivery to a controlling process as `{chappe_esl_event, Conn, Event}`,
  with a changeable controlling process. On inbound connections the link moves
  to the new controlling process.
- Log frames delivered as `{chappe_esl_log, Conn, Headers, Body}` when
  FreeSWITCH sends them (there is no `log` command API yet, see Roadmap).
- Per-connection counters via `stats/1`.
- Outbound listener with a per-channel `chappe_esl_handler` behaviour and channel
  data on connect. `linger` is sent after `connect` by default
  (`start_listener/4` with `#{linger => false | Seconds}` to change it).
  The listener binds 127.0.0.1 or the `ip` you give (IPv4 or IPv6), takes
  only the peers in `allow` (CIDR networks, checked right after accept),
  bounds the connections waiting for their channel data (`max_pending`,
  `first_frame_timeout`) and counts what it refuses (`listener_stats/1`),
  with a configurable `backlog`; a bad value is refused. A
  disconnect notice with Content-Disposition `linger` is delivered as
  `{chappe_esl_linger, Conn}`, any other as `{chappe_esl_disconnect, Conn}`.
- Streaming frame parser tolerant of arbitrary TCP chunking. A Content-Length
  that is not a non-negative integer, or a frame over `max_frame_bytes`, closes
  the connection.
- Event decoding: command/reply, api/response, text/event-plain (URL-decoded),
  text/event-json, text/event-xml (raw body), text/disconnect-notice, log/data,
  text/rude-rejection.
- Node registry (`node_add/2`, `node_remove/1`, `nodes/0`, `node_status/1`):
  one supervised connection per FreeSWITCH node, reconnect with exponential
  backoff and jitter, load from HEARTBEAT and channel events, health probes
  (`status`, `show calls count`, `sofia status`), heartbeat timeout. Nodes
  also load from the `nodes` app env.
- Node selection (`node_select/1`) by fewest sessions, most idle CPU or
  weight, skipping nodes that are down, drained (`node_drain/1`) or full,
  filtered by tags.
- `node_api/2` and `node_bgapi/2` on a node's connection; up, down, draining
  and load notices (`node_subscribe/1`) and the node's events
  (`node_events/1`).
- Typed call control (`chappe_esl_call`): `exec/5` sends a sendmsg execute
  with an Event-UUID and waits for the CHANNEL_EXECUTE_COMPLETE carrying it
  as Application-UUID, with a timeout; a timed out application is stopped
  with uuid_break. A call process per channel (outbound,
  or inbound given a uuid) subscribes to the channel's events, matches
  completions to requests and sends its owner DTMF, hangup, unclaimed
  completions and other events. Helpers: answer, playback,
  play_and_get_digits, record, record_session and its stop, send_dtmf, set,
  export, hangup, conference, audio_fork_start and audio_fork_stop (over
  mod_audio_fork, or mod_audio_stream v1.1.0 or newer with
  `module => audio_stream`); paths
  with spaces are quoted. When the owner dies first, forks (each with its
  module's stop) and session recordings stop and the channel is killed.
- An outbound connection handed to another process with
  `set_controlling_process/2` stays open after the handler returns, and ends
  with its new owner.
- Playback results (length, response, a missing file as an error), digit
  collection with its terminator, mute, variables (read, multiset, export),
  an application run without waiting, named audio forks with pause, resume
  and text, say, speak, and tone and fax detection, as call commands.
- A call carries an opaque `ref` (the caller's call reference) and returns
  it in its events.
- Barge-in (`playback/3` with `terminators`, `break/1,2`), music on hold
  on the channel (`hold/2`, `unhold/1`), and voicemail options on
  `record/3` (`beep`, `terminators`, `rate`), each given to that one
  application, never set on the channel.
  [Call control guide](guides/call-control.md#let-a-key-stop-a-playback)
- Requirement catalogue in `docs/compliance/requirements.tsv`.

## Also exported

These functions are exported and supported, but no guide shows them yet.

- `chappe_esl_parser:buffer/1` returns the bytes not yet forming a frame;
  `overflowed/1` says whether a partial frame passed the size bound.

## Roadmap

- Commands without an API yet: `divert_events`, `resume`, `log`, `nolog`,
  `exit`, and `userauth` login. Send them today only by building the bytes
  yourself.
- `bgapi_await/2,3` gaps: it subscribes with `event plain`, which switches the
  connection's event format; it never unsubscribes BACKGROUND_JOB; it cannot
  send a caller-chosen `Job-UUID`.
- TLS event socket connections.
- Structured decoding of event-xml (currently kept raw).
- Automatic reconnect for connections opened with `connect/1` (the node
  registry reconnects its own).
