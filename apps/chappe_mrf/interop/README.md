# chappe_mrf lab

This lab runs chappe_mrf against rtpengine and two real FreeSWITCH media
servers. The CT suite is the chappe node, on your machine; its callers and
callees are small softphones on the host whose audio goes through rtpengine.
Run it when you change endpoints, bridging, recording, either conference
backend, or how a node going down is handled.

## What it proves

`apps/chappe_mrf/test/chappe_mrf_live_SUITE.erl`. Prompts are wav files of one
marker tone each, written to the shared `/media`, so a caller tells which
prompt played by the tone it hears.

| Case | Proves |
|---|---|
| `ivr_menu` | the menu plays, the caller presses 2 (RFC 2833 through rtpengine), `play_collect` returns it, the branch's prompt plays |
| `bridge_sip_target` | `bridge/3` to a SIP callee: audio both ways, no re-INVITE to the caller, the endpoint's channel goes |
| `fork_same_flags_second_answers` | after a menu, `bridge/3` with `{parallel, Dests}` to two softphones: the caller hears the endpoint while they ring, the second answers, audio both ways, the first gets a CANCEL, no re-INVITE to the caller |
| `fork_own_flags_second_answers`, `fork_own_flags_first_answers` | the same with flags of their own, so one rtpengine offer per via-branch, each branch winning in turn |
| `fork_same_flags_failed_then_bridge`, `fork_own_flags_failed_then_bridge` | every branch busy: the caller stays on the endpoint, audio both ways, and the next fork works |
| `fork_same_flags_failed_keeps_callee`, `fork_own_flags_failed_keeps_callee` | the old B is a softphone: after a failed fork, audio both ways |
| `failed_bridge_other_interface` | a failed bridge naming another rtpengine interface: the endpoint still hears the caller |
| `fork_again_after_win`, `fork_fails_after_win` | own-flags fork after own-flags fork on one call, each reusing the via-branches of the last: the winner has audio both ways, also when the next fork fails |
| `reinvite_after_win` | after a win, a re-INVITE from either side goes through with audio both ways |
| `fork_after_create_b2bua_fork` | a call begun as an own-flags fork of `create_b2bua/4` forks again |
| `endpoint_bridge` | `create_endpoint/1`, then `bridge/3` moves the caller onto it |
| `record_playback` | `record/3` writes the caller's audio; playing it back returns the caller's tone |
| `native_conference` | three callers in a chappe_mix room behind rtpengine: audio, a room prompt, mute, kick, talker events, the room outlives its first caller |
| `native_endpoint` | an endpoint in a native room, re-INVITEd to the mixer through rtpengine |
| `fs_conference` | three callers in a mod_conference room, each entering a PIN; moderator kick |
| `endpoint_verbs` | a missing file is `not_found`, `play_info` reports the time played and honours `limit_secs`, the owner gets playback events, `say` plays mod_say_en's files, `speak` runs mod_flite, `detect_tones` hears the caller's 700 Hz, variables and mute |
| `fs_conference_record_transfer` | an fs room is recorded to a file, mute comes back as an event, a member moves to another room and is heard there, `max_members` refuses the next join |
| `native_conference_transfer` | a member of a native room moves to another one and is heard there, without a re-INVITE |
| `owner_killed` | the owner of an endpoint dies with an audio fork running: fork stopped, channel killed, caller gets a BYE |
| `node_down_failover` | fs1 stops under a live endpoint: its owner hears `node_down`, the next caller lands on fs2 |

`chappe_mrf_SUITE` runs the same flows on fakes (`test/chappe_mrf_fake.erl`)
and claims the `MRF-` compliance rows, so they hold without docker. This lab
checks that the fakes tell the truth.

## Services

`docker-compose.yml`, compose project `chappe-mrf`:

| Service | Ports on the host | Role |
|---|---|---|
| `rtpengine` | NG `MRF_NG_PORT` (17222/udp), RTP `MRF_RTP_MIN`-`MRF_RTP_MAX` (31200-31299/udp) | anchors callers; interface `host` advertised as 127.0.0.1, `docker` as its own address; `--audio-player=play-media`, so a native room's prompt is mixed with the room's audio and the music on hold of a B2B call and of an endpoint (`chappe_mrf:hold/2`) is encoded to the held party's codec; `--dtmf-no-suppress`, so a SIPREC tap keeps a caller's audio after its digits |
| `fs1`, `fs2` | SIP `MRF_FS1_SIP`/`MRF_FS2_SIP` (17081, 17082/udp), ESL `MRF_FS1_ESL`/`MRF_FS2_ESL` (127.0.0.1:17031, 17032) | FreeSWITCH (`chappe-esl-fs:lab`, built from `apps/chappe_esl/interop/freeswitch`) with `conf/freeswitch.xml` (an `en` language on `/media/sounds`, the `chappe_700` tone descriptor, codecs OPUS, G722, PCMU, PCMA in that order, conference profiles `default` at 8 kHz and `wideband` at 16 kHz): the `mrf` extension hands the channel to the chappe_mrf listener at `host.docker.internal:MRF_SOCKET_PORT` |

The chappe node listens for SIP on `MRF_SIP_PORT` (17060) and for outbound
event sockets on `MRF_SOCKET_PORT` (17084), and for the FreeSWITCH audio
forks of the recording suite on `MRF_AUDIO_PORT` (17085), and for the
browser's SIP over WebSocket on `MRF_WS_PORT` (17086). `MRF_MEDIA_DIR`
(`_build/mrf-media`) is `/media` in all three containers. The ports stay below
32768, out of Linux's ephemeral range.

## Run it

```sh
make interop-mrf
```

That runs `apps/chappe_mrf/test/e2e.sh`: it starts the lab and waits for the
FreeSWITCH healthchecks, finds the address rtpengine reaches the host at, runs
the suites with `MRF=1`, and tears the lab down. Without `MRF=1` the suites
skip.

Run one suite, or some cases of one suite:

```sh
MRF_SUITES=chappe_mrf_record_hd_live_SUITE make interop-mrf
MRF_SUITES=chappe_mrf_call_hd_live_SUITE MRF_CASES=webrtc_style_opus \
    make interop-mrf
```

## Keep it up

```sh
MRF_KEEP=1 make interop-mrf
docker compose -p chappe-mrf -f apps/chappe_mrf/interop/docker-compose.yml \
    exec fs1 /usr/local/freeswitch/bin/fs_cli -x 'show channels'
docker compose -p chappe-mrf -f apps/chappe_mrf/interop/docker-compose.yml down
```

To rerun the suite against a lab that is up, export what `e2e.sh` exports
(`MRF=1`, `MRF_MEDIA_IP`, `MRF_MEDIA_DIR`, `MRF_COMPOSE` and any port you
moved) and run
`rebar3 ct --dir apps/chappe_mrf/test --suite chappe_mrf_live_SUITE`.

`MRF_PROJECT` and the `MRF_*` ports move a second copy out of the way of the
first.

## HD rooms

`apps/chappe_mrf/test/chappe_mrf_hd_live_SUITE.erl` (run by `e2e.sh` after
the live suite) calls the room with three lab pjsua through
`apps/chappe_sip/interop/pjsua/hd.sh`, on the host network: A on G.722, B on
Opus, each playing the 16 kHz band probe for part of the call, and C on
PCMU, silent, in the middle. `native_hd_room` runs it in a native room at
`rate => 16000`, `fs_wideband_room` in a mod_conference room on the
`wideband` profile, the reference. Each direction passes the band check of
`chappe_mix_test_tone` with C in and after it left, and C hears both.
`native_hd_endpoint` joins a FreeSWITCH endpoint to a native 16 kHz room
(the node is offered G.722 and G.711, and answers G.722): the endpoint
records A's probe, then plays it to A, and both pass the band check. Its
log has the rtpengine offer and answer on the endpoint's side, flags and
SDP.

The prompt cases play the probe as a 16 kHz file to silent callers:
`native_room_prompt` into a native 16 kHz room (rtpengine plays it on each
caller's leg), `fs_wideband_prompt` into a `wideband` room, `ivr_prompt_hd`
from an IVR endpoint to each caller in turn. The G.722 and Opus callers
pass the band check from 1 s after the prompt came in, and the PCMU caller
hears 1000 and 2500 Hz above -40 dBFS. `speak_hd` has flite speak to a
G.722 caller, whose recording must hold energy from 4 to 7 kHz no more
than 9 dB below the one from 1 to 3 kHz.

- The suite builds `chappe-conf-pjsua`, shared with the conformance lab,
  through `scripts/lab_image.sh` before its first call. The image carries
  the key of its Dockerfile's directory, so one another checkout built is
  rebuilt, not used: an image without Opus leaves the Opus caller with no
  codec (it offers `m=audio 0`).
- The callers start 2 s apart: two pjsua started in the same second draw the
  same Call-ID and tags.
- pjsua's SIP ports start at `MRF_PJSUA_SIP` (19560, four of them), its RTP
  ports at `MRF_PJSUA_RTP` (19600, 20 per caller), and its containers are
  named `MRF_PJSUA_NAME` (`chappe-hd`) followed by `-a`, `-b`, `-c`.

## PIN rooms

`apps/chappe_mrf/test/chappe_mrf_pin_live_SUITE.erl` (run by `e2e.sh` after
the HD suite) has lab pjsua callers dial a native 16 kHz room that asks a
PIN. They send the digits as RFC 4733 events (`hd.sh -D`), FreeSWITCH (fs1)
plays the prompt and reads them, and chappe moves the call into the mixer.
The prompt is the band probe as a 16 kHz file, so the band check judges it
too.

| Case | Proves |
|---|---|
| `native_pin_g722` | a G.722 caller hears the prompt in wideband, sends the PIN, is moved, and it and an Opus member hear each other in wideband; fs1 had its channel during the PIN and has none after; the caller keeps G.722 (one stream, no re-INVITE, no other payload type). It offers speex/16000 first, which FreeSWITCH does not take: the move must not switch it to speex |
| `native_pin_opus` | the same for an Opus caller, whose digits go as telephone-event/48000 through rtpengine to FreeSWITCH, with a G.722 member |
| `native_pin_pcmu` | a PCMU caller hears the prompt at 8 kHz (1000 and 2500 Hz above -40 dBFS), sends the PIN at telephone-event/8000 and is moved into the 16 kHz room, where it hears a G.722 member and is heard by it |
| `native_pin_wrong` | three wrong PINs: three prompts, the wrong-PIN prompt, the call ends, and rtpengine's calls, the mixer legs, fs1's channels, the endpoints and the room's members are as they were |
| `b2b_pin_wrong_keeps_call` | a call the test's IVR answered (`connect_caller/3`) joins with `pin` and `endpoint`, enters a wrong PIN and gets `{error, bad_pin}`: the call stays on its endpoint, which records the caller and plays to it |
| `handoff_failure_keeps_call` | the IVR's call joins a full room and gets `{error, full}`, its media still working; a caller dials a room that is locked while chappe answers it to the PIN endpoint: it hears the busy tone and its call ends, leaving nothing |

- The callers' recordings and pjsua logs land in the suite's
  `log_private` as `a.wav`, `chappe-hd-a.log`, and the same for `b`.
- To watch fs1 while a case runs, keep the lab up (`MRF_KEEP=1`) and run
  `fs_cli -x 'show channels'` in it, as in [Keep it up](#keep-it-up).

## HD on call paths

`apps/chappe_mrf/test/chappe_mrf_call_hd_live_SUITE.erl` (run by `e2e.sh`
after the PIN suite) puts two or three lab pjsua phones on a B2BUA call
(`chappe_sip:create_b2bua/4`, or the IVR's `connect_caller/3`). Each plays
the band probe (its narrow band tones at 8 kHz) for the whole call and
records what it hears. HD directions pass `band_shape`, PCMU ones have
1000 and 2500 Hz above -40 dBFS. Holds, resumes and transfers come from
the phones themselves (`hd.sh -A`).

| Case | Proves |
|---|---|
| `direct_g722` | `media => direct`: G.722 both ways, no rtpengine call |
| `anchored_g722` | anchored G.722 both ways; a passthrough fork of A's stream carries payload type 9, `G722/8000`, timestamps 160 apart for 20 ms: the 8000 RTP clock, apart from the 16 kHz audio |
| `anchored_opus`, `anchored_pcmu` | Opus both ways; PCMU, the 8 kHz control |
| `opus_to_g722_conversion` | A on Opus only, B on G.722 only, `transcode` toward B: rtpengine converts; B hears A wideband, A hears B narrowband only (rtpengine 26.3 converts G.722 to Opus narrowband, the case holds that limit) |
| `hd_to_pcmu_phone` | A offers G.722 and PCMU, B takes PCMU: both narrowband |
| `hold_resume_g722`, `_opus`, `_pcmu` | A holds and resumes, then B: the four events, each phone on its codec, the band before and after |
| `ivr_bridge_g722_phone`, `ivr_bridge_pcmu_phone` | the IVR bridges the caller to a phone: the FreeSWITCH channel hangs up within 3 s, the caller keeps G.722 (no re-INVITE, no other payload type), rtpengine converts for the PCMU phone |
| `endpoint_bridge_hd` | a caller moved onto a `create_endpoint/1` endpoint hears its 16 kHz prompt in wideband |
| `move_codec_order` | A offers PCMU then G.722, answered G.722; `replace_b/3` to a phone that takes both: A stays G.722, both wideband |
| `transfer_keeps_hd` | B transfers A to C by a blind REFER: A keeps G.722, A and C wideband |
| `room_hold_keeps_codec` | a caller moved into a native 16 kHz room holds and resumes, each re-INVITE listing speex/8000 first: it is answered G.722 each time and stays wideband |
| `webrtc_style_opus` | an ICE and DTLS-SRTP Opus phone (`hd.sh -W`) and a plain Opus one: no conversion, each leg keeps its profile, both wideband |

- Each case ends with rtpengine's calls and the FreeSWITCH channels as they
  were before it.
- Each case's recordings and logs land in a directory of its own under
  `log_private`, named after the case.
- The phones put 127.0.0.1 in their Contact (`hd.sh -C`): the suite's SIP
  socket is bound to loopback, and reaches a phone of the host network
  only there.
- `webrtc_style_opus` waits for A's SRTP: A hears nothing before its
  DTLS-SRTP handshake ends, which its log stamps (`SRTP negotiation
  completes`). A must hear B within 1.5 s of that, and B to A is judged
  on the whole 3 s from 1 s after. `hd.sh -W` limits ICE to one host
  candidate: on a host with many docker bridge networks pjsua offered
  one on each, and one direction of the call stayed garbled.

## HD recording

`apps/chappe_mrf/test/chappe_mrf_record_hd_live_SUITE.erl` (run by
`e2e.sh` last) records and taps the calls of the suites above. The
recording server is chappe's own (`chappe_sip_siprec_srs`), in the suite's
node, on `sip:srs@` for the taps rtpengine sends and `sip:srs-room@` for a
room's leg. It writes each stream to the recording store.

Each phone plays the band probe (its narrow band tones at 8 kHz) and a
pilot tone of its own, its marker: A 700 Hz, B 1300 Hz, C 400 Hz, the IVR
endpoint 1700 Hz. A stream's markers show whose audio it holds. An HD
stream passes `band_shape`, a narrowband one has 1000 and 2500 Hz above
-40 dBFS. A stream the server stored from a call passes `band_shape`
with 6 dB of tolerance, as through a codec: Opus keeps 2500 Hz about
3 dB down beside the party's marker. A marker is heard above -35 dBFS (its median over 200 ms
windows), and another party's is absent when its median is below -45
dBFS and no 500 ms window carries it above -35 dBFS. The suite wraps the
store (its `open/2`, `write/2` and `close/2`) to time each write, so a
stream's audio maps to the clock across a move.

| Case | Proves |
|---|---|
| `siprec_hd_call` | an anchored G.722 call: the client offers L16/16000 and the server answers it; two 16 kHz files, stream 1 holds A's marker alone, stream 2 B's, each wideband; `chappe_sip_b2b:info/1` names G.722 for both legs |
| `siprec_opus_call` | the same on Opus |
| `siprec_pcmu_call` | a PCMU call: no L16 offered, two 8 kHz files with the right markers |
| `siprec_narrowband_srs` | the client offers L16 for an HD call, a server with `codecs => [pcmu]` answers no L16 and records it at 8 kHz, both markers present |
| `siprec_across_move` | a G.722 caller recorded on an IVR endpoint playing marker 1, then moved into a native 16 kHz room where b plays marker 2: one session, one file per stream; stream 1 is the caller's probe, wideband, with no silence over 200 ms and no audio lost at the move, and no window of it carries marker 1; stream 2 holds marker 1 then marker 2, each once, in that order on the clock, each wideband, and the caller's marker in none of its windows; the re-INVITE's metadata disassociates the endpoint and names the room as stream 2's sender; after the move B's leg is on the room's L16 |
| `siprec_hd_room` | a native 16 kHz room with a G.722 and an Opus member is recorded at 16 kHz, its leg answered L16: A's marker, then B's, each wideband |
| `siprec_8k_room` | an 8 kHz room is recorded at 8 kHz, both members' markers and narrow band present |
| `tap_wideband_and_narrowband` | two subscriptions on the caller of an anchored G.722 call: L16/16000 into a `chappe_audio_rtp` receiver (told 16000 Hz, wideband) and the default PCMU one (narrowband); `replace_b/3` moves leg B to C, and both taps go on with no silence over 200 ms, no audio lost, and C's marker in none of their windows |
| `play_into_hd_call` | `chappe_sip_media:play/2` of the 16 kHz probe reaches a G.722 caller wideband; `duck/2` silences the caller toward B for 3 s and `unduck/2` brings it back |
| `fs_record_session_stereo_hd` | `record_session/3` with `stereo => true` on a G.722 caller: 16000 Hz, two channels, the caller's probe on the left, the endpoint's prompt on the right |
| `fs_fork_hd` | a stereo fork into the store with the default rate: 16000 Hz, two channels, the caller on the left; the fork is open until the caller moves to a phone, and closes within 5 s of the move, with the FreeSWITCH channel |

- Each case ends with rtpengine's calls and the FreeSWITCH channels as they
  were, and every recording the server opened closed and in the store.
- The recording server learns each stream's source (`rtp_source =>
  learn`): on Linux rtpengine's RTP comes from its container's address,
  not the 127.0.0.1 of its SDP.
- The recording sessions the node sends itself are larger than sofia's
  default UDP limit, so they would go over TCP to its own SIP port, and
  stopping the stack would leave that port in TIME_WAIT, where the next
  suite's stack cannot listen. The suite restarts the stack with
  `udp_mtu => 8192` at its start: loopback carries them over UDP.
- `MRF_AUDIO_PORT` (17085) is the chappe_audio listener `fs_fork_hd`
  forks to, at `ws://host.docker.internal:MRF_AUDIO_PORT`.

## HD media services

`apps/chappe_mrf/test/chappe_mrf_services_hd_live_SUITE.erl` (run by
`e2e.sh` last) proves the everyday FreeSWITCH services in HD with lab
pjsua phones on G.722, Opus and PCMU: barge-in, echo, music on hold from
rtpengine on a B2B call and on an endpoint, and a voicemail played back
at once. Each phone plays the band probe and its marker, as in the
recording suite; the music, one 16 kHz file of 4 s in `/media`, carries
the probe and a marker of its own (1500 Hz), so a recording shows whose
audio it holds.

A span that should carry audio passes `band_shape` with 6 dB of tolerance
at 16 kHz (1000 and 2500 Hz above -40 dBFS at 8 kHz), keeps the probe's
1000 Hz above -30 dBFS, and has no dropout over 40 ms
(`chappe_mix_test_tone:wav_gaps/3`). The gap check finds silence the
sender sends: pjsua's packet loss concealment fills a lost packet of a
steady tone with more of it, so network loss does not show. A phone's
log stamps its first media update, where its recording starts, and each
digit it sends, so a prompt's stop is timed against the digit in the
phone's own clock. Every time is bounded on both sides: an event seen
before its cause fails.

| Case | Proves |
|---|---|
| `barge_in_g722`, `_opus`, `_pcmu` | a 20 s prompt with `terminators => <<"#">>`: 5 reaches the node and the prompt goes on for 1 s at least, heard with no dropout until #; # stops it after the phone sent it and within 300 ms of its RFC 4733 end packet (180 ms after its first, which pjsua logs: its digits last 200 ms), and `play/3` returns `{ok, {stopped, <<"#">>}}`. Each call was answered one telephone-event, `/48000` for Opus, so the Opus phone sent its digits on the 48 kHz clock |
| `stop_play_from_app` | the app stops a prompt with `stop_play/1` after 4 s: FreeSWITCH's PLAYBACK_STOP says `break`, and it and `play/3`'s `ok` come after the app asked and within 300 ms of `stop_play/1` returning; the caller heard the prompt as long as FreeSWITCH played it (PLAYBACK_START to PLAYBACK_STOP), within 300 ms |
| `echo_g722`, `_opus`, `_pcmu` | FreeSWITCH's `echo` on the IVR endpoint sends the phone its own probe and marker back: band, level, no dropout from 2 s to 10 s |
| `b2b_moh_g722`, `_opus`, `_pcmu` | an anchored call with `hold_music` (a 16 kHz file): while A holds, B hears the music once, 4 s at least, with its band (narrowband for PCMU), level and no dropout, and none of A's marker; A again within 500 ms of the music's end, and no music after; the owner gets the hold once B answered it, `{music, b, on}`, `{music, b, off}` as rtpengine takes the resume, and the resume once B answered it. The music is where its marker (1500 Hz, in no probe or phone) is heard and A's is not: A's audio garbled by Opus on a loaded host puts energy in every bin, but still carries A's marker |
| `b2b_moh_inactive` | A holds with `a=inactive` (pjsua does when it only receives: B's answer reaches it sendonly through `rewrite_sdp`): B gets the hold as `a=sendonly`, answers `a=recvonly` and hears the music, then A |
| `b2b_moh_off` | the same G.722 call without `hold_music` is as before: the hold and the resume, no music event and no music, both phones wideband before the hold and after the resume, on G.722 |
| `moh_g722`, `_opus`, `_pcmu` | `hold/2` on the IVR's endpoint with the 16 kHz music for 7 s: rtpengine plays it to the caller, who hears it with its band (narrowband for PCMU), level and no dropout across the seams of its loop, then after `unhold/1` the endpoint's next prompt within 500 ms of the music's end, and no music. The ESL commands of the case, traced, hold no hold and no displace: FreeSWITCH is told nothing |
| `voicemail_g722`, `_opus`, `_pcmu` | `record/3` with `beep`, `terminators => <<"#">>` and, for Opus, `rate => 16000`: the caller hears the beep (1000 Hz alone, 300 to 800 ms), the recording ends after # and within 1 s of it, the file is 16000 Hz (8000 for PCMU) with the caller's band, level and no dropout; played back at once the caller hears it the same way, and the file is adopted into the store |

- Each case ends with no rtpengine call and no FreeSWITCH channel. A
  case that fails hangs up its calls, stops its handlers, kills the
  FreeSWITCH channels and deletes the rtpengine calls left in
  `end_per_testcase`, so the next one starts on an empty lab.
- The IVR's handler owns the endpoint and passes its events to the case:
  an endpoint whose owner lives keeps its channel 30 s after the hangup.

## A browser

`apps/chappe_mrf/test/chappe_mrf_browser_live_SUITE.erl` (run by `e2e.sh`
last) puts a real browser on a call: headless Chromium from the image in
`browser/` runs JsSIP over the node's WebSocket transport
(`ws://127.0.0.1:MRF_WS_PORT/ws`), plays the band probe as its microphone
and records what it hears with WebAudio at 16 kHz. Its leg is ICE and
DTLS-SRTP, anchored in rtpengine. A lab pjsua is the other party. Each
direction is judged once the browser's DTLS-SRTP handshake ended: at
that point of the browser's recording, and at the same instant of the
phone's (the phone's log and the browser's put on the host's clock).
The far end must be heard within 1.5 s of it, then a whole 3 s window
from 1 s after is judged.

| Case | Proves |
|---|---|
| `browser_to_g722_phone` | an anchored B2B call from the browser, offering Opus alone, to a G.722 pjsua: rtpengine converts both ways; the phone hears the browser wideband, the browser hears the phone narrowband only (the rtpengine 26.3 limit `opus_to_g722_conversion` holds) |
| `browser_in_hd_room` | the browser, with every codec it has (Opus first), and a G.722 pjsua in a native 16 kHz room: each hears the other wideband |

- The browser's log must show its DTLS transport connected, Opus
  received and sent (`codec in audio/opus/48000`, from `getStats`) and
  the call ended by its own hang-up (`state ended local`), and the
  browser must exit 0.
- The browser sends Opus at 64 kbit/s (`browser.sh -b`). At Chromium's
  default 32 kbit/s libopus codes the probe in its hybrid mode, which
  drops its 5000 Hz tone by about 23 dB, on a call from Chromium to
  Chromium too: that is the encoder, not the path. The log keeps the far
  end's SDP as it came, and a case fails when chappe's answer asks for
  less than 64 kbit/s, which the browser's rate would otherwise hide.
- The node's WebSocket listener binds 127.0.0.1 only.
- Each case ends with rtpengine's calls and the FreeSWITCH channels as
  they were before it.
- The browser runs on the host's network, as the pjsua phones do, in a
  container named `MRF_BROWSER_NAME` (`chappe-browser`) with one CPU
  (`MRF_BROWSER_CPUS`). Chromium offers one ICE host candidate, the
  address of the default route, and no mDNS name.
- The image is about 2.6 GB. The suite builds it before its first case
  (`scripts/lab_image.sh browser`); a build that fails fails the suite
  and leaves the node as the next suite expects it.

## Add a case

1. Add the flow to `chappe_mrf_SUITE` first, on `chappe_mrf_fake`, with its
   `%% req:` line, and see it fail on the old code.
2. Add the live case to `chappe_mrf_live_SUITE`. Callers and callees come
   from `test/chappe_mrf_live_ua.erl`. Write a new prompt with its own marker
   tone and assert on the tone the caller hears.
3. If the dialplan needs a new extension, add it to `conf/freeswitch.xml`.
4. A case that stops a node uses `MRF_COMPOSE` (the compose command) to stop
   and start it, as `node_down_failover` does, and leaves it running.

## Troubleshooting

- "the lab did not become healthy": `e2e.sh` prints the compose logs. The
  FreeSWITCH image is large; pull its base once, the digest the
  `FS_IMAGE` argument of `apps/chappe_esl/interop/freeswitch/Dockerfile`
  pins.
- No audio in a case: `MRF_MEDIA_IP` is empty when `host.docker.internal`
  does not resolve inside the rtpengine container. On Linux the compose file
  maps it to `host-gateway`.
- Prompts or recordings missing: `MRF_MEDIA_DIR` must be writable by the
  containers; `e2e.sh` creates it with mode 777 before docker would create it
  as root.
- The ESL ACL is allow-all and the SIP profile unauthenticated: test-only,
  never copy them to a deployment.

See also [docs/contributing/labs.md](../../../docs/contributing/labs.md) and
[docs/contributing/add-mrf-conference-backend.md](../../../docs/contributing/add-mrf-conference-backend.md).
