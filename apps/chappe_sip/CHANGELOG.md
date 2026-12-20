# Changelog

All notable changes to chappe_sip, newest first. The umbrella's
[CHANGELOG](https://github.com/benoitc/chappe/blob/main/CHANGELOG.md)
says how apps are released.

## [Unreleased]

### Fixed

- RTP/RTCP multiplexing SDP negotiation (`chappe_sip_sdp`,
  `chappe_sip_media_mix`, `chappe_sip_media_mix_sdp`,
  `chappe_sip_siprec_srs_stream`, `chappe_sip_rtt_sdp`) now follows RFC 5761
  Section 4, RFC 8035 Section 3.1, and RFC 8858 Sections 4.2 to 4.4: parses
  `a=rtcp-mux` and `a=rtcp-mux-only` distinctly (instead of prefix-matching),
  excludes conflicting RTP payload types 64..95 whenever RTCP mux is active,
  never emits `a=rtcp-mux-only` or unsolicited `a=rtcp-mux` in answers,
  rejects `a=rtcp-mux-only` offers with port 0 when mux is not accepted or
  `a=rtcp-mux` is missing, falls back to a separate RTP/RTCP port pair when
  a fallback-capable mixer offer gets a non-mux answer, and supports
  `mux_only => true` exclusive-mux mixer offers that refuse non-mux answers.
- SDP IPv4/IPv6 offer/answer handling (`chappe_sip_sdp`,
  `chappe_sip_dialog_offer`, `chappe_sip_media_mix`,
  `chappe_sip_media_mix_sdp`, `chappe_sip_siprec_srs`,
  `chappe_sip_siprec_srs_stream`) now follows RFC 6157 Section 4.1:
  validates `c=IN IP4`/`IP6` address families, recognizes `.invalid`
  domains on `IN IP6` as hold/unspecified addresses, emits `IN IP6` in
  SIPREC SRS answers for IPv6 addresses instead of hardcoding `IN IP4`, and
  refuses cross-family IPv4/IPv6 offers and answers.
- Asserted-identity and `name-addr` handling (`chappe_sip_hdr`,
  `chappe_sip_b2b_hdr`, `chappe_sip_uac_req`) now follows RFC 5876 Sections
  1, 4.1, 4.5, and 5 and RFC 8217 Sections 3 and 4: `P-Asserted-Identity`
  and `P-Preferred-Identity` relayed by the B2BUA drop unsupported URI
  schemes and duplicate `sip`/`sips` or `tel` entries, never emit both
  headers on the same outgoing request, and exclude both headers from
  proxied responses; `valid_name_addr/1` rejects unbracketed `addr-spec`
  values containing commas or question marks, and UAC `From`/`To` builders
  enclose bare URIs containing `,`, `;`, or `?` in angle brackets.
- Dialog re-INVITE and target-refresh handling (`chappe_sip_dialog_fsm`,
  `chappe_sip_dialog_offer`, `chappe_sip_dialog_route`,
  `chappe_sip_dialog_out`, `chappe_sip_dialog_st`, `chappe_sip_dialog_sub`,
  `chappe_sip_uac_early`, `chappe_sip_engine_events`) now follows RFC 6141
  Sections 3.8, 4.6, 4.7, 4.9, and 5.4: refreshes `remote_target` across all
  five target-refresh methods (`INVITE`, `UPDATE`, `SUBSCRIBE`, `NOTIFY`,
  `REFER`) including session-timer refreshes and subscription refreshes,
  commits incoming and outgoing target refreshes on reliable 1xx responses
  without reverting on a later error response, leaves `remote_target`
  unchanged on unreliable 1xx responses (including existing early dialogs),
  routes `CANCEL` of claimed in-dialog re-INVITEs to the dialog FSM so
  pending server re-INVITE state is cleared, and suppresses Timer H teardown
  when a higher-CSeq re-INVITE supersedes a target-changing re-INVITE whose
  2xx was never ACKed.
- SIP message body and multipart MIME handling (`chappe_sip_multipart`,
  `chappe_sip_request_worker`, `chappe_sip_dialog_route`,
  `chappe_sip_uac_sdp`, `chappe_sip_b2b`) now follows RFC 5621 Sections
  4.2, 6.1, 8.3, 8.4, and 9.4: parses nested multiparts with bounded depth
  (4) and total parts (16), treats unknown `multipart/*` subtypes as
  `multipart/mixed`, picks the last understood alternative in
  `multipart/alternative` (including in UAC and B2BUA responses), honors
  outer `handling` on `multipart/alternative`, validates in-dialog
  re-INVITE/UPDATE bodies, rejects malformed multiparts with 400 and
  unsupported required inner parts or unreferenced `by-reference` parts
  with 415, and no longer inspects bodies on proxy routes.
- Non-INVITE server transactions and proxy forwarding now enforce RFC 4320
  Sections 4.1 and 4.2: 101..199 provisionals and 408 timeouts are refused
  or absorbed on non-INVITE requests across UAS, WebSocket, and proxy paths,
  100 Trying is never relayed by the in-dialog proxy, early 100 Trying over
  UDP non-INVITE is refused before Timer E reaches T2, unanswered non-INVITE
  server transactions automatically send 100 Trying once Timer E reaches T2
  (unless discarded or already answered), and forked non-INVITE proxies no
  longer enter the INVITE-only RFC 6026 Accepted state to forward late 2xx
  responses.
- Stateful proxy loop detection (`chappe_sip_proxy_rules`) now includes
  `Route` headers in the loop-detection branch hash and uses port 5061 as
  the default `Via` port for TLS/WSS (RFC 5393 Section 4.2), and proxied
  requests now enforce `Max-Breadth` (default and ceiling `proxy_max_breadth`
  = 60, split across parallel branches, reclaimed at most once on final
  response, never decremented per hop, returning `440 Max-Breadth Exceeded`
  when insufficient for parallel forking and `400` on invalid values;
  RFC 5393 Sections 5.3 and 6.2).
- SIP URI and `Via` host parsing (`chappe_sip_uri`, `chappe_sip_hdr`) now
  enforce RFC 3986 `<IPv6address>` and `<IPv4address>` grammar (RFC 5954
  Section 4.1), rejecting malformed literals such as extra colons,
  out-of-range octets, and leading zeros with 400 on SIP Request-URIs, and
  URI comparison, canonical AORs, and proxy address checks now match
  binary-equivalent IPv6 addresses in RFC 5952 canonical form (RFC 5954
  Sections 4.2 and 5).
- Digest authentication (`chappe_sip_digest`) now rejects `Authorization`
  headers carrying both `username` and `username*` (RFC 7616 Section 3.4,
  400 at the registrar, ESC, and Replaces checks), requires `nc` to be
  exactly 8 ASCII hex digits (RFC 7616 Section 3.5), and scans all
  `Authorization` headers when verifying requests with multiple schemes
  (RFC 8898 Section 2.1.1).
- B2BUA `Reason` header relay (`chappe_sip_b2b_hdr:reason_headers/1`) now
  drops values with empty or invalid protocol tokens instead of copying them
  onto the other leg (RFC 3326 Section 4).
- `chappe_sip_dialog:notify/2` on a subscription dialog now rejects an
  explicit `event` that does not match the subscription's `Event` header
  with `{error, event_mismatch}` (RFC 6665 Section 3.2.1).
- Enforced NOTIFY authorization directly in the subscriber and REFER
  protocol paths (`chappe_sip_notify_auth`): subscriptions and sent REFERs
  now support RFC 3261 Section 22.2 Digest challenges (`notify_auth`) or
  custom verifiers, enforce peer source-IP, flow, and TLS non-downgrade
  binding by default, verify `Call-ID` and remote tag on out-of-dialog
  REFER NOTIFYs, and reject unclaimed in-dialog NOTIFYs with 481
  (RFC 6665 Section 4.1.3).
- Client transport (`nta`) now discards UDP responses whose `Content-Length`
  exceeds the datagram body (or that fail message framing) instead of
  delivering them to the client transaction (RFC 3261 Section 18.3).
- Client transports (both the native `nta` transport and the WebSocket
  transport) now verify the top `Via` `sent-by` host, port, and protocol
  before matching SIP responses to client transactions, and discard
  responses carrying more than one `Via` header value on UAC transactions
  while keeping multi-`Via` responses working for proxied transactions
  (RFC 3261 Sections 8.1.3.3, 17.1.3, and 18.1.2).
- B2BUA reliable provisional response relay now buffers B-side reliable 1xx
  responses in a bounded O(1) FIFO queue (`b2b_max_reliable_provisionals`,
  default 16) preserving RFC 3262 Section 3 RSeq order, holds B-side PRACK
  until the provisional is accepted so overflowing responses are never
  acknowledged, enforces the 64*T1 PRACK wait timeout
  (`b2b_prack_timeout_ms`) with a 504 response, rejects queue overflow
  deterministically with 500 plus a bounded metric and event, and releases
  queued provisionals and branch monitors on final response, CANCEL, owner
  death, or UAC child failure.
- Event publication agents (`chappe_sip_publisher`) now buffer pending
  modifications in a bounded O(1) queue (`publisher_max_queue`, default 16)
  with synchronous admission and body-size checks (`publisher_max_body_size`,
  default 65536 bytes), rejecting excess updates with `{error, overloaded}`
  or `{error, body_too_large}` while preserving the RFC 3903 Section 4
  single-in-flight PUBLISH rule, superseding queued updates on `unpublish/1`
  or owner exit, and clearing pending state on failure.
- Per-watcher NOTIFY senders for `chappe_sip_notifier` and
  `chappe_sip_focus` now run as temporary children under
  `chappe_sip_notify_sender_sup` (`chappe_sip_notify_sender`), monitoring
  both their owner and subscription dialog, enforcing a bounded queue
  (`notify_sender_max_queue`, default 16) with full-state coalescing for
  presence/MWI, and isolating sender crashes without killing the notifier
  or conference owner.
- Proxy 2xx-ACK forwarders, B2BUA INFO/early-UPDATE/manual-ACK helpers,
  and asynchronous dialog cleanup jobs now run as bounded temporary
  children under `chappe_sip_job_sup` (`max_ack_workers`, default 1024;
  `max_sip_jobs`, default 4096), with owner monitoring on B2BUA helper
  jobs and crash recovery for early UPDATE relays.
- Removed all process-dictionary state from `chappe_sip_request_worker` /
  `chappe_sip_proxy` (response handle now carried explicitly in
  `chappe_sip_req`), `chappe_sip_b2b` (hunt state moved to supervised ETS
  table `chappe_sip_b2b_hunt` with worker monitoring), and
  `chappe_sip_subscriber` (registry keys stored in FSM state with cleanup
  on normal stop, init failure, exception, owner death, and supervisor
  shutdown).

## [0.4.0] - 2026-12-15

### Breaking

- A call into a 16 kHz room now answers a caller that lists PCMU first
  but also offers G.722 or Opus in wideband; before, it got PCMU. The
  room's flags carry the new wideband option, so remove it from them to
  keep the caller's order.
- Moving a call to a party that takes none of the caller's current codecs
  now needs an rtpengine that can transcode (the stock packages can).
  Without it the move is refused and the call stays with the old party.
- chappe's SIPREC recording server now writes HD calls as 16 kHz
  recordings when the recording client offers 16 kHz linear audio, which
  chappe's own client does for parties on G.722, Opus or another wideband
  codec. Limit the server's codecs to PCMU and PCMA to keep every
  recording at 8 kHz. A server that hands the audio to your process stays
  at 8 kHz unless you ask for 16 kHz.

### New

- B2BUA T.38 fax relay and gateway policy (`t38 => passthrough | reject |
  gateway | force`, or options map): relays mid-call `m=audio` to
  `m=image udptl t38` re-INVITEs, strips audio-only rtpengine options on
  UDPTL legs, falls back automatically to the rtpengine T.38/G.711
  gateway when the peer answers `488`/`606` or `m=image 0`, decodes
  automatically toward WebRTC peers, emits `{t38, active | rejected |
  ended}` events and reports T.38 status in `chappe_sip_b2b:info/1`.
- RFC 4103 Real-Time Text SDP negotiation (`chappe_sip_rtt_sdp`): parses
  and negotiates `m=text` offers with `t140/1000` and RFC 2198 `red/1000`
  alongside audio streams, falling back to plain T.140 when RED is
  absent.
- Opt-in 48 kHz fullband conference rooms (`rate => 48000`):
  `chappe_sip_media` accepts `48000` in room joins and config, negotiates
  `L16/48000` with `a=ptime:10`, and `mixer_params/2,3` asks rtpengine for
  `L16/48000/1`, `telephone-event/48000`, and `ptime => 10`.
- An anchored B2BUA call can now prefer wideband codecs: with the new
  `prefer_wideband` option, a phone that lists PCMU before G.722 or Opus
  is answered with the wideband codec. Only the first offer changes, the
  caller's own SDP is untouched, and the option is off by default.
- The WebSocket listener can bind one address instead of every
  interface, loopback say, for WS and WSS alike.
- A conference focus now handles a REFER that asks it to refer a
  participant into the conference (a Refer-To with method=REFER, RFC 4579
  5.7); before, such a REFER was refused with 403, although the guide
  said it worked. A REFER of that kind with no Refer-To of its own is
  refused with 400.
- You can read what a REFER to a focus asks for without answering it,
  including the dialog a Target-Dialog header names and who sent the
  REFER, so you can tell a repeated REFER from a new one.
- A REFER accepted outside any dialog can be answered with the
  conference's own address as its contact, so the participant knows it
  talks to the conference.
- HD conference rooms: a room can mix at 16 kHz instead of 8 kHz, so
  callers on G.722 or Opus hear each other in wideband while G.711
  callers still join. The media facade gives the rtpengine settings that
  convert each caller to the room's audio. These rooms need an rtpengine
  with the L16 codec: tested with 26.3.1.4; 11.5 (Ubuntu 24.04's package)
  has none, and upstream releases have it from 13.4.1.1 on.

- SIPREC records HD calls in HD. For a party on a wideband codec, chappe's
  recording client also offers the recording server 16 kHz linear audio
  beside PCMU, and chappe's recording server takes it. A recording server
  that takes only G.711 keeps getting PCMU, and a G.711 party is recorded
  at 8 kHz as before. When a party changes, the new one is offered in its
  own band.
- A 16 kHz conference room can be recorded with SIPREC, at 16 kHz, by a
  recording server that takes 16 kHz linear audio, chappe's own among
  them. A server that takes only G.711 refuses it and the room goes on.
- The call details of a B2BUA call now list the codecs each leg was
  answered with.
- Music on hold for calls bridged through rtpengine. Give the call a music
  file and, when one party holds, the other hears it until the hold ends,
  in its own codec: wideband on G.722 and Opus, 8 kHz on G.711. Before,
  the held party heard silence. A party that holds with "inactive" is
  passed on as "send only", so the other party can receive the music.
  Your app is told when the music starts and stops, and when rtpengine
  cannot play the file; the hold goes through either way. The party that
  stays on a call keeps hearing its music while the other party changes
  (a transfer, a new callee ringing), and keeps it if the change fails.
  Without the option, holds work as before.
- Your app can start and stop music to either party of a bridged call
  itself, for a queue or a park. It can also play music to whoever faces
  a call leg it knows, in the call that carries that leg now, even after
  a transfer moved it, and it learns at once when rtpengine refuses the
  file.

### Changed

- A room keeps the rate it was created with: a join asking for another
  rate is refused. In a 16 kHz room, an answer that moves the audio to another payload
  type than the mixer offered is refused: the far end would drop what the
  mixer sends.

### Fixed

- Callers on Opus in a 16 kHz room got a thin stream from rtpengine,
  because rtpengine was never asked for a bitrate and used its own low
  default. The room's flags now ask it for 48 kbit/s, which in the lab
  gives about 32 kbit/s while someone talks, against 22 before. You can
  pick another bitrate, or leave rtpengine its own. If
  you lay your own codec flags over the room's, check that they keep
  this request.
- A SIPREC recording lost up to 10 s of a G.722 caller's audio (1.7 s for
  Opus) after the caller entered digits, a PIN say, because of an
  rtpengine 26.3 bug. The SIPREC guide now says to run rtpengine with its
  dtmf-no-suppress option, which avoids it.
- A caller moved into a conference room who put the call on hold had the
  hold music played into the room, so every member heard it. You can now
  mark a party as a conference when you create or move a call, or on a
  running call, and a party that answers as a conference focus counts as
  one, also after a transfer. No music is ever played toward that party:
  a hold plays nothing, and a request to play music there is refused.
- A hold or a resume that failed on a bridged call still counted, as if
  it had gone through: the other party refused it (two re-INVITEs that
  crossed, a 488), your SDP hook or rtpengine refused it or its answer,
  or a switch to direct media it came with failed. The call now keeps its
  hold as it was.
- Your app was told of a hold or a resume as soon as a party asked for
  it, before the other party had accepted it. It is now told once the
  other party accepted it, and nothing at all when it is refused.
- When a bridged call moved to a new party (a replaced leg, a transfer),
  the party that stayed could be reported as holding the call, only
  because it had answered the other party's hold with "inactive". A
  party now holds the call only by its own offers.
- A SIPREC stream recorded by chappe's server could go silent after a
  party change when the server learns where each stream comes from (as
  it must behind Docker's NAT): the client taps the new party from
  another port, and the stream stayed with the old one. It now follows
  the new source and stays one recording.
- A call moved to a new party that rtpengine converts it for, a 16 kHz
  conference room for one, could leave the caller hearing nothing. When
  the caller had offered several codecs and been answered with one that
  was not its first, rtpengine switched what it sent the caller to its
  first codec, which the caller had never agreed to and could not play.
  The caller now keeps the codec it was answered with.
- A call moved to a new party (a bridge from an IVR, a replaced leg, a
  transfer) could be sent a codec the caller never agreed to, which some
  phones play as silence or noise. The caller now keeps its codec on every
  move, and rtpengine converts when the new party picks another one.
- A member of a 16 kHz conference room that put the call on hold and
  resumed it could come back narrowband. It now keeps the codec it was
  using.
- Ending a call the proxy anchored on rtpengine no longer waits on a reply
  that may not arrive: the proxy asks rtpengine to leave the call
  statistics out of the delete reply, which could otherwise be split into
  IP fragments that some networks drop.

## [0.3.0] - 2026-11-23

### Before you upgrade

- Use Erlang/OTP 29.1.2 or later.
- Replace the removed functions listed under Breaking, and call
  `chappe_sip_flow:ensure_secret/0` instead of
  `chappe_sip_route:ensure_secret/0`.
- Drop `ws`, `wss` and `*` from native and TLS contacts, fix
  invalid start options, and keep the message size limit between 1 KiB and
  64 MiB, or the start fails.
- Reload the SIP engine library with `chappe_sip_nif:replace/0`
  while the stack is stopped.
- Build the registrar with `chappe_sip:registrar/1`, and give it
  `auth` or set `allow_unauthenticated => true`, or it fails to start.
- Remove `freeswitch` from the `chappe_sip_media` configuration;
  run conferences on chappe_mix and drive FreeSWITCH through chappe_mrf.

### Breaking

- Erlang/OTP 29.1.2 or later is required: earlier OTP 29 releases let a
  TLS 1.3 server be impersonated (CVE-2026-89422) or a resumed session skip
  authentication (CVE-2026-105236).
- Removed: `chappe_sip:registrar/0`, `chappe_sip:bye/1` and `update/1`,
  `chappe_sip_engine:unhandle/1`, `respond/3` and `unreg_handle/1`,
  `chappe_sip_msg:new_response/3`, `chappe_sip_req:can_form_dialog/1` and
  `chappe_sip_res:final_ref/1`.
- Moved: `chappe_sip_route:ensure_secret/0` is now
  `chappe_sip_flow:ensure_secret/0`.
- sofia's own WebSocket transport is never opened: a native or TLS contact
  naming `ws`, `wss` or `*` fails the start, and a TLS contact naming no
  transport binds TLS only. The `ws` and `wss` options serve WebSocket.
- An invalid start option fails the start instead of being ignored, and
  the message size limit must be between 1 KiB and 64 MiB.
- An in-place upgrade of the SIP engine library is refused, as it could
  leave the stack unable to start or unload the library under a live call.
  Use `chappe_sip_nif:replace/0` with the stack stopped.
- A registrar with no `auth` fails to start unless you set
  `allow_unauthenticated => true`. Before, it accepted unauthenticated
  REGISTER requests by default.
- The FreeSWITCH media backend of `chappe_sip_media` is removed
  (`chappe_sip_media_freeswitch`, `chappe_sip_media_esl_mgr`), and a media
  configuration naming `freeswitch` returns an error. Conferences run on
  chappe_mix; FreeSWITCH is driven through chappe_mrf.

### New

- Several nodes, with chappe_cluster in the release as
  `{chappe_cluster, load}`: the registrar runs on every node, a device can
  be called from any node, concurrent registrations are never lost, and
  with most nodes unreachable a registration is refused with a retry delay
  while calls go on. A TCP, TLS or WebSocket device whose node stops is
  unreachable until it registers again. A trunk can be pinged from one node
  for all, and message-waiting updates reach subscribers on every node.
- Call correlation: one reference per call, on every leg, call record and
  Homer capture. You can pass your own and find a call's processes from any
  node.
- SIPREC: record a call or a native room to a recording server, with pause,
  resume and party changes, or act as a recording server that hands each
  stream and its metadata to your app and writes it to the recording store.
  The recording server takes its audio through chappe_audio, which must run
  on the node, and refuses an offer with no stream it can take with 488.
- The SIPREC recording server takes SRTP (keys over TLS or WSS only, unless
  you mark the network trusted), answers re-offers as RFC 3264 asks
  (pause, added and removed streams, UPDATE offers, moves and codec
  changes), sends and reads RTCP as RFC 7866 asks (a stream without shared
  RTCP takes two ports), and can bind its ports within a range for
  containers.
- B2BUA forking and hunting: ring all of a user's devices at once, each with
  its own flow, headers and rtpengine flags, learn which one answered, or
  take over every failure and try the next target unseen by the caller.
  Registrar bindings say which flow reaches each device.
- B2BUA leg control: hear the outgoing INVITE, provisional answers and early
  dialogs and cancel while ringing, add headers to the caller's answer,
  follow redirects, compute offer, credentials and answer from a function,
  end a call with a reason, and receive or forward REFER, INFO (DTMF) and
  MESSAGE.
- B2BUA moves: move an anchored call to another callee or a media server
  without the caller noticing, across networks, to several destinations at
  once (first answer wins, the caller stays if none does), choosing who the
  new callee sees as calling.
- B2BUA caller identity: the identity you set for the outgoing leg is
  checked, so untrusted text cannot add SIP headers; a bad value is never
  sent and you get an error.
- B2BUA transfers: blind or attended, on either leg, FreeSWITCH-bridged
  calls included, through your policy or your app. Without a policy, a
  transfer to another network is refused and transfers per call are
  bounded. A REFER to a conference focus adds or removes a participant.
- B2BUA media: one option anchors a whole call in rtpengine, a helper picks
  direct or anchored per call, and a live call can switch. An SRTP caller
  stays encrypted unless your app chooses otherwise. The SDP hook
  tells offers from answers. INVITE and re-INVITE without an offer work end
  to end, UPDATE crosses while ringing, and hold and unhold reach your app.
- B2BUA: a call can run in its own process; a background call runs
  supervised and hangs up when its named owner dies.
- Dialogs report hold, unhold, session refreshes and in-dialog PUBLISH, and
  their state changes can be followed. Middleware can hand data to the
  request handler.
- A registration client that keeps a registration to a carrier alive.
- Presence and message-waiting: PUBLISH is taken only from authenticated
  users for their own address, unless your app decides otherwise or you
  allow unauthenticated PUBLISH, and stored publications are capped.
- Peers watched with OPTIONS and picked by priority, turn or weight; a call
  to a group fails over on 408, 503 or a transport error. The registrar can
  keep UDP contacts open with OPTIONS.
- A guard against scanners, unwanted networks and floods, with rules on any
  header and per transport; a dropped source costs no memory.
- The proxy follows redirects within limits and can drop a silent branch
  early.
- Prometheus metrics for requests, responses, dialogs, registrations and
  peers, optionally on their own port.
- 1:1 NAT: a listen address can advertise a public address and show the
  local one to the networks you list.
- Start options for SIP timers, an outbound proxy or preloaded route, TCP
  keep-alives, the size past which a request goes over TCP, and node
  aliases.
- Registrations record their transport, and requests, call records and
  registrations over WebSocket say WS or WSS.
- `chappe_sip_media:publish/2,3` anchors a call with no second leg,
  `chappe_sip_media:subscribe/2` reports the tapped streams, and
  `chappe_sip:create_uac/2` takes a body that is not SDP.

### Fixed

- Security: bundled sofia-sip 1.13.19 fixes a DNS answer that froze
  outbound routing (CVE-2026-116792), memory corruption in sofia's
  WebSocket transport (CVE-2026-116791) and a multipart over-read
  (CVE-2026-110658). Its unused WebSocket and HTTP code is no longer built.
- Security: livery 0.14 and instrument 2.0 bring a hackney without its five
  published flaws and an ssl_verify_fun that matches wildcards correctly.
- Security: digest authentication refuses a request whose Request-URI was
  changed after signing; before, only user, host and port were compared.
- The SIP engine refuses NUL bytes in headers, bodies, routes and options
  instead of cutting them short, refuses a message it cannot allocate
  instead of sending it incomplete, and no longer crashes the node on a
  refused start. Three sofia-sip parser bugs are patched at build time.
- Over UDP the first retransmission ignored T1 and came after a second.
- With a separate TLS contact, the ACK of a failed re-INVITE and a CANCEL
  could be lost; they now leave from the address the request used.
- A proxy listening on two transports record-routed only one side.
- A proxy kept every late answer, so a peer could grow its memory.
- A UA with a private Contact address is now reached where its requests
  come from.
- Cancelling a request after the stack stopped crashed it, and hold missed
  media lines in an SDP with mixed line endings.
- A request handler that ended normally after answering was logged as a
  crash.

## [0.2.0]

chappe_sip moved into the chappe umbrella at this version (the umbrella's
0.1.0). The move:

Initial chappe umbrella. The SIP/media platform, previously the separate
`enki_sipserver`, `enki_rtpengine`, and `enki_esl` repositories, is consolidated
here and rebranded with the `chappe_` prefix:

- `chappe_sip` (was `enki_sipserver`) - SIP application server on sofia-sip via a
  plain-C NIF; UAS/UAC/B2BUA/proxy/registrar, WebSocket, TLS, PRACK, the
  `chappe_sip_media` control-plane facade, the media-anchoring proxy, and request
  source-IP exposure. Public API module stays `chappe_sip`.
- `chappe_rtpengine` (was `enki_rtpengine`) - rtpengine NG client. Facade module
  renamed to `chappe_rtpengine`.
- `chappe_esl` (was `enki_esl`) - FreeSWITCH ESL client. Facade module renamed to
  `chappe_esl`.

Notable in this move:
- sofia-sip is vendored (no git submodule), so the NIF builds from a clean
  clone with no network.
- Apps live in one umbrella and reference each other by name (no cross-repo git
  deps); each is published to hex independently.
- Internal module prefixes (`chappe_sip_*`, `chappe_rtpengine_*`, `chappe_esl_*`) and the public `chappe_sip`
  facade now carry the `chappe_` brand, matching their app names (they were
  `esip`/`esip_*`, `rtpe_*`, and `esl_*`).

Before the umbrella, as `enki_sipserver`:

### Added
- Media control plane (`chappe_sip_media`): a capability-based facade over the
  external media engines. rtpengine (via `chappe_rtpengine`) anchors/relays media
  with `offer/2`, `answer/2`, plus `play`, `record`, `dtmf`, `subscribe` (tap a
  party's media to an external consumer), and `duck` (block/silence a party
  while a prompt plays). FreeSWITCH (via `chappe_esl`) drives a channel over ESL
  for `conference`. The media libraries are dormant unless a `media` config is
  passed to `chappe_sip:start/1`.
- Media-anchoring proxy: `chappe_sip:proxy_request/3` gains an opt-in `media` option
  that anchors SDP through rtpengine (offer on the forwarded request, answer on
  1xx/2xx replies, release on the in-dialog BYE) while preserving the Call-ID.
  Additive: a plain proxy without the option is byte-identical to before.
- Request source address surfaced to handlers: `chappe_sip_req:source_ip/1` and
  `source_port/1`, taken from the transport peer via the NIF (the trust anchor
  for a source-IP ACL; the Via sent-by is spoofable).

### Changed
- `test/asan/run.sh` seeds the private media deps from the host so the offline
  AddressSanitizer container does not try to re-fetch them.

### Notes
- Consuming chappe_sip as a git dependency does not build its C NIF (rebar3
  does not fetch the `sofia-sip` submodule and no prebuilt binary is shipped);
  use rebar3 `_checkouts` or a vendored build until this is resolved.
  Resolved in the umbrella [0.1.0]: sofia-sip is vendored. The FreeSWITCH
  `conference` backend was later replaced by chappe_mix.

## [0.1.0]

- Baseline: RFC 3261 UAS/UAC/B2BUA/proxy/registrar over sofia-sip's `nta` via a
  plain-C NIF; SIP-over-WebSocket (RFC 7118); TLS listener; PRACK/100rel;
  RFC 3261/4475 compliance work (total parser, handling MUSTs, dialog route set,
  in-dialog CSeq).
