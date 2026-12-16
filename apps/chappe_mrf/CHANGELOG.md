# Changelog

All notable changes to chappe_mrf, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Fixed

- Conference move/rehome helpers (`chappe_mrf_conf_move`), REFER dial and
  nested-REFER helpers (`chappe_mrf_conf_refer_dial`,
  `chappe_mrf_conf_refer_uac`), and the V.18 TX PCM pump
  (`chappe_mrf_v18_pump` under `chappe_mrf_v18_pump_sup`) now run as
  supervised temporary children under `chappe_mrf_sup` with owner monitors
  and a bounded job pool (`max_jobs`, default 2048).

## [0.2.0] - 2026-12-15

### Breaking

- `chappe_esl` is now an optional application at runtime
  (`optional_applications` in `chappe_mrf.app.src`), so releases that do
  not use FreeSWITCH can omit `chappe_esl` from their boot list.
  Endpoints default to the native `chappe_audio_ep` backend when no
  FreeSWITCH ESL nodes are configured (`backend => fs` selects FreeSWITCH
  explicitly).
- A 16 kHz native room now answers a caller that lists PCMU first but
  also offers G.722 or Opus in wideband, whether it dials in directly or
  enters a PIN first; before, it got PCMU. 8 kHz rooms keep the caller's
  order.
- A conference backend of your own must update its dial callback: it now
  receives the REFER operation it dials for, so the room can report the
  outcome to every referrer and refuse a second dial of the same party,
  and the separate dial-out callback is gone. The two backends chappe
  ships are updated.
- In a conference without focus, a member's REFER handed to the room as
  a request in its dialog is now refused: the member's call carries its
  transfer out once the room agrees. A call you answer yourself and hand
  to such a room must be made with the transfer notify mode instead.

### Fixed

- Callers on Opus in a 16 kHz native room got a thin stream from
  rtpengine, its own low default, so they heard the room at a lower
  quality than the other callers. rtpengine is now asked for 48 kbit/s,
  which in the lab gives about 32 kbit/s while someone talks, against 22
  before. The room's `opus_bitrate` option and the application setting
  of the same name change it, or leave rtpengine its own rate.
- A party that a REFER brought into a native room kept its call when it
  was taken out of the room (kicked, made to leave, or removed by a
  REFER with method=BYE): it no longer heard the room, but its phone
  stayed connected to FreeSWITCH until the room ended. Its call now ends
  as it leaves.
- A caller in a conference room who put the call on hold had the call's
  hold music played into the room, so every member heard it. Every join
  to a room, native or FreeSWITCH, now keeps music out of it: a call, a
  caller the room answers, and an endpoint a call is bridged to.
- When an endpoint's owner exits, the endpoint's session recordings are
  now stopped at once, through FreeSWITCH's api. Before, each stop waited
  its turn behind what the endpoint was playing, up to a minute, and the
  channel was hung up only after.
- A caller bridged from an endpoint to a phone, or onto another endpoint,
  could be sent a codec it never agreed to and hear nothing. It now keeps
  the codec it was answered with, so an HD caller stays HD when the new
  party takes its codec, and rtpengine converts when the new party takes
  another one.
- A call joined to a native conference could be hung up when the join's
  timeout came just as the call was moving into the room: the room gave
  up on the join and cut the call's new leg, ending the call. A join that
  is that far along now gets a few more seconds to finish, and the call
  either gets in or keeps the leg it had.
- A party a native conference dials (by REFER) was offered only the codec
  of the room's media endpoint, G.722 in a 16 kHz room, so a phone
  without it refused the call. It is now offered Opus, G.722, PCMU and
  PCMA, wideband first in a 16 kHz room and G.711 first in an 8 kHz one;
  a conference option changes the list, and a new function gives it to a
  dial function of your own. The dial string a REFER policy sees now
  starts with that codec list. FreeSWITCH conferences still offer their
  profile's codecs.
- A party a REFER brings into a native conference was a member, and could
  be heard, while it was still ringing; it now joins only once it
  answers, and a party that does not answer leaves the room as it was.
- A REFER could bring a party into a locked or full FreeSWITCH
  conference; both backends now check the lock and the member limit
  before dialing, counting the parties being dialed.
- A REFER sent again for the same party dialed it a second time; it now
  hears the outcome of the first one. Asking to add someone who is
  already in answers at once.
- A REFER to a conference's address dropped the call it asked to replace
  (Replaces) and the Referred-By on the way to the party.
- Removing a member by REFER picked the first member with a matching
  address; it now takes the member the roster names, refuses an
  ambiguous request (485), never looks at other conferences, and tells a
  referrer it does not trust nothing about who is in.
- When a conference ends, the REFERs still under way now get a final
  answer (487) and their calls are given up.
- A member joining a FreeSWITCH conference now shows in its roster.
- The call a REFER asked to replace (Replaces) now reaches the party the
  conference dials: FreeSWITCH never sent it the way it was passed. A
  party's early media no longer makes it a member before it answers.
- A conference policy that fails on a REFER it did not expect no longer
  takes the conference and its calls down: the REFER is refused. The same
  holds for a conference's dial function that fails on a target.
- A REFER target or Replaces ending in a line break passed the check on
  what may go into a FreeSWITCH dial string; it is now refused.
- A referrer the conference does not trust can no longer tell whether
  the conference is full.
- A REFER whose answer was never sent no longer holds a place in the
  conference: the room forgets it when the process handling it dies.
- Two REFERs bringing the same party in, from different callers, dial it
  once, and one of them that cannot be answered no longer cancels the
  other; two removals of different members from one caller both happen.
- A Replaces the conference cannot pass on as it is now refuses the
  REFER instead of being dropped, and a REFER asking the conference to
  refer a party passes the referrer's Referred-By on unchanged.
- A conference without focus refuses to dial its own address.
- When the process that finds conferences by name restarted, every room
  lost its name: asking for a room then opened a second one on the same
  mixer while the first still ran, and the end of the first cut the mixer
  under the second. Rooms keep their names across the restart now, and
  endpoints waiting for FreeSWITCH, joins under way and members' calls
  are still found. A room or a join registering itself at that moment no
  longer fails, and a room giving its name up at that moment no longer
  takes it from a new room that just claimed it.
- A native conference join that failed could leave a mixer leg, an
  rtpengine session and a place in the room behind until the room ended,
  and a join whose call to the mixer failed kept its caller waiting 95
  seconds. A failed join now answers at once and gives everything back,
  and an endpoint whose media setup fails no longer ends the room for
  every member. An endpoint whose media FreeSWITCH had already moved to
  the room when its join failed is hung up, since that media is gone. A
  join given something that is neither a call nor an endpoint fails with
  badarg.
- A native conference join cut short by a crash before it finished
  counted against the room's member limit for good. It now fails and
  frees its place.
- A call replacing a conference member that got in late, after its hold
  on the member had run out or passed to another caller, or after the
  member's call was transferred, still hung that member up. It now
  replaces the member only while the hold is its own. A late call is hung
  up instead and the member stays: its join fails as expired, the room
  reports it leaving with the reason expired, and the roster shows it
  removed by the conference. A member that hung up or was removed first
  leaves its place to the call, which stays; one another call already
  replaced does not, so two calls never take one member's place.
- A caller joining a FreeSWITCH conference whose join timeout was above
  15 seconds gave up after 20 seconds, so a member that showed up later
  was in the room while its caller had been told the join timed out. A
  join, and a transfer into such a room, now wait for the room's own
  timeout.
- A native conference answered nothing else while an endpoint was
  joining: as long as the endpoint's FreeSWITCH node took to accept the
  media change, up to 75 seconds, mute, kick, other joins and REFERs to
  the room all waited. The room now answers them meanwhile, and the
  endpoint's join completes when its node answers. A join cut short, or
  one that runs past the join timeout, gives back what it took; when the
  media change was already under way, the endpoint is hung up too, since
  its media may have moved, and one that times out before the change is
  sent leaves the endpoint as it was. The room no longer waits on
  rtpengine either when an endpoint leaves, and an endpoint already in
  the conference, or already joining it, is refused a second join.
- A REFER repeated for a conference operation under way was held with no
  limit, each one keeping a subscription open until the operation ended.
  One operation now holds up to 16 REFERs, counting its repeats and the
  REFERs from others for the same party; the next ones are refused with
  503. A conference option changes the limit.
- The README said that saying numbers and speaking text were not
  supported. They are, and the IVR guide shows how.

### New

- Native FreeSWITCH-free media endpoints (`chappe_audio_ep` backend):
  prompt playback, barge-in and DTMF collection (`play_collect`),
  optional product TTS callback hook on `speak/3`, mono and stereo
  recording with silence detection, echo, live PCM tap, native conference
  PIN collection and configurable `native_ip`, `native_advertise` and
  `native_ports` on `chappe_mrf:start/1` (ADR 0018).
- Native SIP UAC REFER dial-out for `chappe_mix` conferences: dials out
  directly through `chappe_sip_uac` without FreeSWITCH, carrying
  `Replaces`, `isfocus` and the full `Referred-By` header unchanged
  (closes compliance deviation `MRF-23`).
- `demo/sbc` runs natively without FreeSWITCH by default (`DEMO_FS=1`
  enables the optional FreeSWITCH compose profile).
- Native conference rooms now accept opt-in `rate => 48000` (fullband
  `L16/48000` with 10 ms packetization toward rtpengine) alongside `8000` and
  `16000`.
- A supervisor can whisper to one member of a room: that member hears
  the supervisor, nobody else does, and the supervisor still hears the
  whole room. Members who join later do not hear it either. When the
  member or the supervisor leaves, the whisper ends and you are told; a
  supervisor left without its member stays unheard until you change it.
  A supervisor moved to another room takes its whisper along: only its
  member hears it there, or nobody when that member is not in the room,
  and you are told. It works on native and FreeSWITCH rooms.
- A new setting, `conference_backend`, picks where a room started
  without a backend runs: native (the default) or FreeSWITCH. Changing
  it sends the new rooms to the other backend and leaves the running
  ones as they are, so you can go back to FreeSWITCH rooms without
  cutting a call. You can list a node's rooms by backend to watch the
  old ones end. A value that names no backend refuses the rooms it would
  start, with a clear error.
- Choosing who hears whom in a room now works on FreeSWITCH rooms too;
  it was native only.
- The IVR's connect_caller takes the new wideband option: a phone that
  lists PCMU before G.722 or Opus is then answered in wideband, and keeps
  that codec when it is moved into a 16 kHz room. It is off by default.
- A real browser is now tested as a WebRTC caller: headless Chromium,
  on Opus with DTLS-SRTP over chappe's WebSocket transport, calls a
  G.722 phone through rtpengine and joins a 16 kHz room. In the room
  both hear each other in wideband; on the call the phone hears the
  browser in wideband and the browser hears the phone in narrowband, a
  limit of rtpengine 26.3's conversion. This holds with the browser
  sending Opus at 64 kbit/s; at Chrome's default 32 kbit/s its encoder
  drops part of the upper band of the test signal.
- A caller can stop a prompt with a key (barge-in): you give the keys,
  and the prompt says which one stopped it. You can also stop a prompt,
  or a whole list of prompts, from your code.
- Music on hold for an endpoint's caller, until you take it off hold:
  rtpengine plays one music file, in the caller's own codec, so HD
  callers hear wideband music and G.711 callers hear it at 8 kHz.
  FreeSWITCH needs no setup for it and is told nothing. A file rtpengine
  cannot play is refused at once. A prompt or a recording sent during
  the hold ends it first; other commands leave it alone. A caller on
  hold keeps the music while you bridge it to another party, and stays
  on hold if that party does not answer. The owner is told how each hold
  ended. The call must go through rtpengine, with its media player on.
- Voicemail: a recording can play a beep first, end when the caller
  presses a key and be written at the rate you ask.
- Without these options, prompts, recordings and holds work as before.
- An endpoint's session recording can be made in stereo: the caller on
  the left and what the endpoint plays on the right, so the two sides can
  be heard or transcribed apart. Without the option it is one channel, as
  before.
- Native conferences can ask callers for a PIN. A caller that dials the
  room enters it on FreeSWITCH, then moves into the native room with the
  codec it was answered with, and FreeSWITCH leaves the call. After the
  last wrong entry the caller hears a failure message and the call ends;
  a caller with the right PIN who still cannot get in (the room filled,
  the move failed, it took too long) hears a busy tone, or a message you
  choose, and the call ends. A call your own IVR sends to the room enters
  the PIN on the IVR's endpoint, and a wrong PIN leaves the call there,
  still working, for your IVR to decide.
- On both backends, a conference join takes how long the caller has for
  each PIN entry and a message played when its tries ran out, and a PIN
  option of the wrong kind is refused when you join.
- A REFER to a conference is answered only after the room's checks and
  its policy, which now also sees who the referrer is in the room
  (including from the call a Target-Dialog names) and which member a
  removal names.
- The referrer hears when the party rings (180 or 183), when the
  FreeSWITCH node sends those events.
- A focus conference can be asked by REFER to refer a party into it
  (method=REFER): it sends that party a REFER to the conference, and the
  referrer hears how the party answered.
- A caller whose INVITE replaces a member's call (Replaces) takes that
  member's place in the conference, and the member is hung up. By default
  only the member itself or a caller it referred may, never an anonymous
  caller; anyone else is refused, and so is a second caller replacing the
  same member while the first one's call is set up. A member is free
  again when that call fails or its caller goes away.
- A conference takes a replaces policy of its own, which decides who may
  replace a member in place of the default. The REFER policy is never
  asked about it, so a REFER policy that lets every REFER in lets nobody
  replace anyone.
- A member of a conference without focus can transfer itself attended
  (with Replaces) as well as blind; its call carries the transfer out
  once the conference's policy agrees.
- The conference roster shows each participant under its own address,
  one entry per call, marks parties a REFER brought in as dialed out and
  callers referred by someone as referred, keeps callers who asked for
  privacy anonymous, and shows a member who leaves as disconnected before
  it goes.
- HD native rooms: a native conference can mix at 16 kHz, so members on
  G.722 or Opus keep their full band. The room asks rtpengine to convert
  every member to the mixer's audio, which needs its L16 codec (tested
  with 26.3.1.4; 11.5 has none; upstream has it from 13.4.1.1). Settings
  you pass for the anchor and the endpoint still win, codec settings one
  by one, so adding one keeps the room's conversion. Asking for a running
  room at another rate than its own is refused. A FreeSWITCH conference
  refuses the option: its rate comes from its profile.
- A native conference takes a join timeout, as FreeSWITCH conferences
  do: how long a join may take before it fails with a timeout and the
  room gives back what it took, 95 seconds by default and at most. A
  conference given a join timeout that is not a number of milliseconds
  from 1 to 95000 is refused, on either backend.
- HD prompts: a 16 kHz prompt reaches G.722 and Opus callers in
  wideband, played to a 16 kHz native room, to a FreeSWITCH room on a
  16 kHz profile or by the IVR, and PCMU callers at 8 kHz; so does
  speech from FreeSWITCH's flite voices. The guides say to record prompts
  at 16 kHz for HD callers. A prompt in a native room needs rtpengine
  started with its audio player for media playback: without it, G.722
  and Opus members hear the prompt garbled.

## [0.1.0] - 2026-11-23

### New

- Needs Erlang/OTP 29.1.2 or later: earlier OTP 29 releases let a TLS 1.3
  server be impersonated (CVE-2026-89422) or a resumed session skip
  authentication (CVE-2026-105236).
- A new app, a media resource function in the drachtio-fsmrf style: answer
  a caller with a FreeSWITCH endpoint you drive from Erlang, move it to a
  phone or another endpoint unnoticed, and put it in a conference on
  chappe_mix or FreeSWITCH, with mute, kick, lock, PIN and talker events.
  The channel hangs up when its owner dies. Its event socket listener
  listens on 127.0.0.1 unless you set an address and the networks
  FreeSWITCH connects from.
- Endpoints: playback results (duration, how it ended, missing files as
  errors), offsets and time limits, digit terminators and invalid digits,
  mute, variables, asynchronous applications, events to the owner, mod_say,
  text to speech, and tone and fax detection.
- Forks can be named, stereo, paused, resumed and sent text.
- Conferences: record a native room through SIPREC or a FreeSWITCH room
  into the store, set member limits and flags, move members between rooms,
  join a caller not yet answered, and add, remove or transfer members by
  REFER on both backends. Backends are a documented behaviour you can add
  to.
- Rooms across nodes with chappe_cluster: one room per name, moved to a live
  node when its node stops cleanly. After a crash, callers keep their calls
  but lose the room audio until the next caller reopens it. FreeSWITCH rooms
  do not move.
- Endpoints and rooms carry the call's reference in their events.
