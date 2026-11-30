# Put a caller on hold with music

`chappe_mrf:hold/2` plays music to the caller of an endpoint until you call
`unhold/1`, for example while your code looks up an account or waits for an
agent. rtpengine plays it, on the anchored call that carries the endpoint,
and encodes it into the caller's own codec: wideband for G.722 and Opus,
8 kHz for PCMU. FreeSWITCH is told nothing; its channel keeps running.

## When to use it

- The caller waits on an endpoint and should not hear silence.
- One music file should serve every caller, whatever its codec.

## What it needs

- An anchored call: the endpoint's caller reaches FreeSWITCH through
  rtpengine. `connect_caller/3` anchors by default; a call with
  `media => direct` has no rtpengine to play from.
- rtpengine's media player, so it can encode the file into any codec:

  ```sh
  rtpengine --audio-player=play-media ...
  ```

  or `audio-player = play-media` in `rtpengine.conf`.
- A music file rtpengine can read, on the rtpengine host. One file serves
  every codec: give it at 16 kHz (or 48 kHz), and rtpengine downsamples
  it for 8 kHz callers. An 8 kHz file sounds narrowband to an HD caller.

## Set a default music

Give the application a default, read when `hold/2` has no `music`:

```erlang
ok = application:set_env(chappe_mrf, hold_music, <<"/media/moh-16k.wav">>).
```

Or in `sys.config`:

```erlang
{chappe_mrf, [{hold_music, <<"/media/moh-16k.wav">>}]}
```

## Hold and resume

```erlang
ok = chappe_mrf:hold(Ep, #{}),
Account = lookup(Caller),
ok = chappe_mrf:unhold(Ep),
ok = chappe_mrf:play(Ep, <<"/media/thanks.wav">>).
```

Pass `music` for another file; it loops until `unhold/1`:

```erlang
ok = chappe_mrf:hold(Ep, #{music => <<"/media/queue-music.wav">>}).
```

| Result | Meaning |
|---|---|
| `ok` | rtpengine took the file; the caller hears it. |
| `{error, Why}` | rtpengine refused the file: a missing file, no media player. The caller keeps hearing the endpoint. |
| `{error, timeout}` | The call or rtpengine did not answer within 10 s. The play may still start, so the endpoint counts as held: `unhold/1` stops what plays. |
| `{error, busy}` | A party of the call is changing (a `bridge/2,3`, a transfer). Try again once it is done. |
| `{error, conference}` | The caller is a conference room: no music goes there. |
| `{error, not_anchored}` | The call has direct media. |
| `{error, no_call}` | No call carries the endpoint (a `create_endpoint/1` not bridged yet). |
| `{error, not_found}` | The call no longer carries the endpoint's leg. |
| `{error, noproc}` | The call that carried the endpoint is gone. |
| `{error, no_music}` | No `music` and no `hold_music` set. |
| `{error, already_held}` | The hold of an earlier `hold/2` still runs. |
| `{error, hangup}` | The endpoint's channel hung up. |
| `{error, {bad_option, music}}` | `music` is not a non-empty binary. |
| `{error, {bad_option, hold_music}}` | The application's `hold_music` is not one. |

`unhold/1` returns `ok`, `{error, not_held}` with no hold running, or the
error of the music's stop. When the stop fails, rtpengine may still play
the music, so the endpoint stays held: call `unhold/1` again.

## Know when a hold ends without unhold

An application that puts media on the channel, sent while held, stops
the music first: `play/2,3`, `play_info/3`, `play_collect/2`,
`record/3`, `say/3`, `speak/3`, a join of the endpoint to a FreeSWITCH
room, and `execute/3,4` of `playback`, `endless_playback`,
`play_and_get_digits`, `read`, `record`, `say`, `phrase`, `speak`,
`gentones`, `echo`, `delay_echo`, `conference`, `bridge` or `ivr`. Any
other application, such as `set`, `export` or `unset`, leaves the music
playing. When the music cannot be stopped, the command returns the
stop's error, does not run, and the endpoint stays held.

The owner hears every hold that ends other than by `unhold/1`:

```erlang
receive
    {chappe_mrf, Ep, {unheld, {exec, App}}} -> {ended_by, App};
    {chappe_mrf, Ep, {unheld, stopped}} -> stop_play;
    {chappe_mrf, Ep, {unheld, hangup}} -> hung_up;
    {chappe_mrf, Ep, {unheld, moved}} -> bridged;
    {chappe_mrf, Ep, {unheld, conference}} -> in_a_room;
    {chappe_mrf, Ep, {unheld, replaced}} -> other_music
end.
```

| `Why` | The hold ended because |
|---|---|
| `{exec, App}` | an application that puts media on the channel was sent while held (`<<"playback">>`, `<<"record">>`, `<<"conference">>`, ...) |
| `stopped` | `stop_play/1,2` was called; it stops only the music, and with `all` FreeSWITCH's queue too |
| `hangup` | the channel hung up while held, or `execute/3,4` sent it `hangup` |
| `moved` | a party of the call changed: the caller moved to a new party that answered, or the caller left |
| `conference` | the caller became a conference room |
| `replaced` | your code played other music to the caller, or stopped it, through the call (`chappe_sip_b2b:music/3`) |

After any of them but `hangup`, `hold/2` works again.

## Bridge a held caller

`bridge/2,3` moves the caller to another party while it is held. The
caller keeps hearing the music while the new party rings:

```erlang
ok = chappe_mrf:hold(Ep, #{music => <<"/media/queue-music.wav">>}),
case chappe_mrf:bridge(B2b, <<"sip:agent@10.0.0.9">>) of
    ok -> agent_has_it;
    {error, _} -> still_on_hold
end.
```

- When the new party answers, the music stops and the owner gets
  `{unheld, moved}` before the endpoint's channel goes.
- When the bridge fails (busy, no answer), the music plays on and the
  endpoint is still held: `unhold/1` or another bridge later.
- An attended transfer behaves the same way.

## Notes

- What FreeSWITCH sends the caller is blocked while the music plays, so
  nothing plays under it. The owner still gets
  `{chappe_mrf, Ep, {dtmf, Digit}}`, so a caller can press a key to leave
  the queue.
- The caller sees no re-INVITE, and no channel variable changes.
- The music follows the endpoint's dialog: after an attended transfer
  moved it into another call, the hold plays to whoever faces it there
  (`chappe_sip_b2b:music_to_peer/2`).
- `modify(Ep, hold)` is FreeSWITCH's `uuid_hold` instead: FreeSWITCH
  re-INVITEs the caller with `sendonly` and sends it nothing.

## Where it lives

- Modules: `chappe_mrf` (`hold/2`, `unhold/1`), `chappe_mrf_endpoint` (keeps
  the hold), `chappe_mrf_hold` (how each command ends it),
  `chappe_sip_b2b` (`music_to_peer/2`)
- Tests: `apps/chappe_mrf/test/chappe_mrf_SUITE.erl` (fakes: `hold_*`),
  `apps/chappe_mrf/test/chappe_mrf_services_hd_live_SUITE.erl`
  (`moh_g722`, `moh_opus`, `moh_pcmu`, against the mrf lab)
- Lab: the chappe_mrf lab's rtpengine runs with `--audio-player=play-media`
  (`apps/chappe_mrf/interop/docker-compose.yml`)
