# Put a caller on hold with music

`chappe_mrf:hold/2` plays music to the caller of an endpoint until you call
`unhold/1`, for example while your code looks up an account or waits for an
agent. The music comes from FreeSWITCH, on the endpoint's own channel, so
the caller hears it in its own codec: wideband for G.722 and Opus, 8 kHz for
PCMU.

## When to use it

- The caller waits on an endpoint and should not hear silence.
- You want the music FreeSWITCH is configured with, or a file of your own.

## Configure the music on FreeSWITCH

Load mod_local_stream and give it one `moh` stream per rate, each reading a
folder of wav files at that rate:

```xml
<configuration name="modules.conf">
  <modules>
    <load module="mod_sndfile"/>
    <load module="mod_local_stream"/>
  </modules>
</configuration>

<configuration name="local_stream.conf">
  <directory name="moh/8000" path="/media/moh/8000">
    <param name="rate" value="8000"/>
    <param name="channels" value="1"/>
    <param name="interval" value="20"/>
    <param name="timer-name" value="soft"/>
  </directory>
  <directory name="moh/16000" path="/media/moh/16000">
    <param name="rate" value="16000"/>
    <param name="channels" value="1"/>
    <param name="interval" value="20"/>
    <param name="timer-name" value="soft"/>
  </directory>
  <directory name="moh/48000" path="/media/moh/48000">
    <param name="rate" value="48000"/>
    <param name="channels" value="1"/>
    <param name="interval" value="20"/>
    <param name="timer-name" value="soft"/>
  </directory>
</configuration>
```

Make `local_stream://moh` the default music, in the global variables:

```xml
<X-PRE-PROCESS cmd="set" data="hold_music=local_stream://moh"/>
```

`local_stream://moh` plays `moh/<rate>` at the channel's rate when there is
one: a G.722 caller (16 kHz) hears `moh/16000`, an Opus caller (48 kHz)
`moh/48000`, a PCMU caller `moh/8000`, none of them resampled. Give each
folder music recorded at its rate: an 8 kHz file played to an HD caller
sounds narrowband.

mod_local_stream plays the files of a folder in turn, then pauses 1 s
before it starts the folder over, and a caller on hold hears that second
of silence. The stream runs from the module's load, so the pause comes
once per length of the folder: with one short file alone in it, every
few seconds. Make the folder last: put many tracks in it, or a playlist,
a `.loc` file that lists one file path per line, repeated for hours:

```sh
mkdir -p /media/moh-src/16000
cp music-16k.wav /media/moh-src/16000/music.wav
for i in $(seq 3600); do echo /media/moh-src/16000/music.wav; done \
    > /media/moh/16000/music.loc
```

Keep the files out of the `moh` folder itself, which then holds the
playlist alone. The chappe_mrf lab and the demo do this for each rate.

The folders must exist when FreeSWITCH starts: mod_local_stream drops a
stream whose folder it cannot open. An empty folder is fine, it is read
again every second.

## Let the endpoint send frames when idle

The music replaces what the endpoint's channel sends (FreeSWITCH's
`uuid_displace`). The `socket` application parks the channel, and a parked
channel sends frames only when `send_silence_when_idle` is set before park
starts. Set it in the extension that hands calls to chappe_mrf:

```xml
<extension name="mrf">
  <condition field="destination_number" expression="^mrf$">
    <action application="set" data="send_silence_when_idle=-1"/>
    <action application="socket" data="10.0.0.5:8084 async full"/>
  </condition>
</extension>
```

Without it the caller would hear nothing, so `hold/2` returns
`{error, {not_set, send_silence_when_idle}}`.

## Hold and resume

```erlang
ok = chappe_mrf:hold(Ep, #{}),
Account = lookup(Caller),
ok = chappe_mrf:unhold(Ep),
ok = chappe_mrf:play(Ep, <<"/media/thanks.wav">>).
```

Pass `music` for another stream, or a file by its absolute path with its
extension; a file plays in a loop:

```erlang
ok = chappe_mrf:hold(Ep, #{music => <<"/media/queue-music.wav">>}).
```

| Result | Meaning |
|---|---|
| `ok` | FreeSWITCH opened the music; the caller hears it. |
| `{error, {music, Reply}}` | FreeSWITCH could not open it: a missing file, a stream it does not know (`-ERR Cannot displace session!`). |
| `{error, {not_set, send_silence_when_idle}}` | The node's dialplan does not set it, see above. |
| `{error, already_held}` | The hold of an earlier `hold/2` still runs. |
| `{error, not_held}` | `unhold/1` with no hold running. |
| `{error, hangup}` | `hold/2` or `unhold/1` after the call hung up. |
| `{error, {bad_option, music}}` | `music` is empty, has a line break, holds `${`, is a relative path or a file with no extension. |
| `{error, {bad_option, hold_music}}` | The node's `hold_music` is not a music `hold/2` takes. |

## Know when a hold ends without unhold

No command waits behind the music. Whatever you send while held stops it
first: a prompt plays at once, a recording starts. A hangup goes out at
once, with no stop: FreeSWITCH drops the music with the channel. The
owner hears every hold that ends other than by `unhold/1`, once the music
stopped:

```erlang
receive
    {chappe_mrf, Ep, {unheld, {exec, App}}} -> {ended_by, App};
    {chappe_mrf, Ep, {unheld, stopped}} -> stop_play;
    {chappe_mrf, Ep, {unheld, ended}} -> music_gone;
    {chappe_mrf, Ep, {unheld, hangup}} -> hung_up
end.
```

| `Why` | The hold ended because |
|---|---|
| `{exec, App}` | a command was sent while held (`<<"playback">>`, `<<"record">>`, ...) |
| `stopped` | `stop_play/1,2` was called; with `all` everything else stops too |
| `ended` | the node no longer had the music when the hold ended (it was removed another way) |
| `hangup` | the call hung up while held |

After any of them but `hangup`, `hold/2` works again.

## Notes

- With no `music` and no `hold_music` on the node, the caller hears
  silence and stays held until `unhold/1` or another command.
- The music is a media bug, not an application: no key stops it, nothing
  queues behind it, and the owner sees no playback events for it. The
  owner still gets `{chappe_mrf, Ep, {dtmf, Digit}}`, so a caller can press
  a key to leave the queue. FreeSWITCH does not pass on what the caller
  says while held.
- `destroy/1`, or the owner's exit, ends the call at once, held or not.
- No channel variable changes, so nothing is left for another process
  driving the endpoint.
- The caller sees no re-INVITE. `modify(Ep, hold)` is FreeSWITCH's
  `uuid_hold` instead: FreeSWITCH re-INVITEs the caller with `sendonly`
  and sends it nothing, since `uuid_hold` plays its music only to a
  channel bridged to this one, and an endpoint's caller is not.

## Where it lives

- Modules: `chappe_mrf` (`hold/2`, `unhold/1`), `chappe_esl_call`
  (`hold/2`, `unhold/1`: `uuid_displace` start and stop, and how a hold
  ends)
- Tests: `apps/chappe_mrf/test/chappe_mrf_SUITE.erl` (fakes),
  `apps/chappe_esl/test/chappe_esl_live_SUITE.erl` (`call_hold_music` and
  the other `call_hold_*` cases)
- Lab: the chappe_mrf lab FreeSWITCH config,
  `apps/chappe_mrf/interop/conf/freeswitch.xml`
