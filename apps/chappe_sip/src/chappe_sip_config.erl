%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Application configuration access with defaults.
%%
%% All tunables live here so limits are discoverable in one place.
-module(chappe_sip_config).

-include("chappe_sip.hrl").

-export([
    get/1,
    t1/0,
    set_t1/1,
    t2/0,
    set_t2/1,
    t64/0,
    non_invite_100_ms/0,
    check_cluster/0
]).

-define(T1, {?MODULE, t1}).
-define(T2, {?MODULE, t2}).

%% The `cluster' setting, checked at start: chappe_cluster must be in the
%% release (a release that leaves it out cannot run in cluster mode, and
%% is refused rather than left to fail on the first REGISTER).
-spec check_cluster() ->
    ok | {error, {cluster, {chappe_cluster_not_installed | badarg, term()}}}.
check_cluster() ->
    case application:get_env(chappe_sip, cluster, default(cluster)) of
        none ->
            ok;
        chappe_cluster ->
            case application:load(chappe_cluster) of
                ok ->
                    ok;
                {error, {already_loaded, chappe_cluster}} ->
                    ok;
                {error, Why} ->
                    {error, {cluster, {chappe_cluster_not_installed, Why}}}
            end;
        Other ->
            {error, {cluster, {badarg, Other}}}
    end.

-spec get(atom()) -> term().
get(Key) ->
    application:get_env(chappe_sip, Key, default(Key)).

%% T1 (RFC 3261 17.1.1.1, ms) as the stack runs with it: the sip_timers
%% option of chappe_sip:start/1, else 500. The engine sets it on start.
-spec t1() -> pos_integer().
t1() ->
    persistent_term:get(?T1, 500).

-spec set_t1(pos_integer()) -> ok.
set_t1(T1) when is_integer(T1), T1 > 0 ->
    case persistent_term:get(?T1, undefined) of
        T1 -> ok;
        _ -> persistent_term:put(?T1, T1)
    end.

%% T2 (RFC 3261 17.1.2.2, ms): maximum retransmit interval for non-INVITE
%% requests, 4000 ms by default.
-spec t2() -> pos_integer().
t2() ->
    persistent_term:get(?T2, 4000).

-spec set_t2(pos_integer()) -> ok.
set_t2(T2) when is_integer(T2), T2 > 0 ->
    case persistent_term:get(?T2, undefined) of
        T2 -> ok;
        _ -> persistent_term:put(?T2, T2)
    end.

%% 64*T1: Timers B, F, H, J and M of RFC 3261 and RFC 6026 7.2, for the
%% ones kept in Erlang.
-spec t64() -> pos_integer().
t64() ->
    64 * t1().

%% RFC 4320 4.1: time for a non-INVITE client transaction's Timer E to
%% reset to T2 (7*T1 = 3500 ms for the default T1=500, T2=4000).
-spec non_invite_100_ms() -> pos_integer().
non_invite_100_ms() ->
    timer_e_to_t2(t1(), t2(), 0).

timer_e_to_t2(Step, T2, Acc) when Step < T2 ->
    timer_e_to_t2(Step * 2, T2, Acc + Step);
timer_e_to_t2(_Step, _T2, Acc) ->
    max(Acc, t1()).

%% Engine backend: chappe_sip_nif in production, chappe_sip_engine_fake in tests.
default(engine_mod) -> chappe_sip_nif;
%% Health checking of the engine stack thread.
default(health_interval_ms) -> 5000;
default(health_miss_limit) -> 3;
%% What to do when the engine is declared hung or cannot be restarted:
%% halt (default: heart/systemd restarts the node) | degrade (SIP dead, node up).
default(engine_failure_action) -> halt;
%% Engine start retry backoff while a previous instance tears down.
default(engine_start_retries) -> 10;
%% Limits (enforced from M2 on).
default(max_message_size) -> 262144;
default(max_request_workers) -> 10000;
default(max_ack_workers) -> 1024;
default(max_sip_jobs) -> 4096;
default(max_dialogs) -> 100000;
default(max_uac_transactions) -> 100000;
default(handler_deadline_ms) -> 30000;
%% The same for a non-INVITE request, never more than handler_deadline_ms:
%% its client times out at 64*T1 (32 s).
default(non_invite_deadline_ms) -> 30000;
%% SIP-over-WebSocket. A connection with no inbound traffic for this long is
%% closed (a half-open one left by a crashed browser). WS transactions have no
%% sofia timers, so their RFC 3261 timeouts are here.
default(ws_idle_timeout_ms) -> 600000;
%% The server pings every WS connection this often (infinity: never), well
%% below ws_idle_timeout_ms: a live client answers with a pong, which counts
%% as traffic, so a quiet but active flow is never reaped as idle.
default(ws_ping_interval_ms) -> 30000;
%% Timer B/F (64*T1) of a WS client transaction.
default(ws_client_txn_timeout_ms) -> 64000;
%% Timer C (RFC 3261 16.6): how long a WS client INVITE transaction waits
%% for a final after a provisional; each provisional restarts it.
default(ws_timer_c_ms) -> 180000;
%% Timer H (64*T1, of the stack's T1 unless set): how long a WS INVITE
%% server transaction waits for the ACK of its final (a 2xx is then BYEd,
%% RFC 3261 13.3.1.4).
default(ws_ack_timeout_ms) -> t64();
%% A WS server transaction the app never answers is answered 408 (INVITE)
%% or 500 after this.
default(ws_server_txn_timeout_ms) -> 180000;
%% RFC 3261 13.3.1.1: a WS INVITE server transaction sends its last non-100
%% provisional again this often until the final, as nta does on UDP, TCP
%% and TLS (its sa_progress). infinity turns it off.
default(ws_progress_ms) -> 60000;
%% Max concurrent WS connections; a further connect is refused and closed.
default(max_ws_connections) -> 10000;
%% Allowed browser Origins for the WS upgrade (CSRF protection). Empty allows
%% any origin (and native clients that send none); a non-empty list of binary
%% origins rejects everything else with 403.
default(ws_allowed_origins) -> [];
%% Backpressure: drop inbound WS frames while the transport mailbox is this
%% deep (a slow/flooded transport sheds load instead of growing unbounded).
default(ws_transport_max_mailbox) -> 10000;
%% Option tags a request may list in Require without a 420 (RFC 3261
%% 8.2.2.3). A route adds its own with chappe_sip:handle/3 `option_tags'
%% (siprec for a recording server, RFC 7866 6.1.1).
default(supported_option_tags) -> ?SUPPORTED_TAGS;
%% Registrar location store.
default(registrar_default_expires) -> 3600;
default(registrar_max_expires) -> 86400;
%% Lower bound on a REGISTER expiry (RFC 3261 10.3 step 7). A shorter non-zero
%% expiry under an hour is refused with 423 Interval Too Brief + Min-Expires.
%% 0 disables it.
default(registrar_min_expires) -> 60;
%% The domains the registrar keeps bindings for (RFC 3261 10.3 steps 1 and
%% 5): a REGISTER whose Request-URI or To names another gets 404. `any'
%% accepts every domain.
default(registrar_domains) -> any;
%% Flow-Timer (s) in the 2xx to a REGISTER that sets up an RFC 5626 outbound
%% flow over a direct connection: how often the UA sends its keep-alive.
default(registrar_flow_timer) -> 120;
%% Bounds on the location store (a flood of REGISTERs is otherwise unbounded
%% memory): distinct AORs, and contacts bound to one AOR.
default(registrar_max_aors) -> 100000;
default(registrar_max_bindings_per_aor) -> 10;
%% How often the location store deletes expired bindings (ms); reads skip
%% them meanwhile.
default(registrar_sweep_ms) -> 30000;
%% Where the location store lives, and who owns what needs one owner:
%% none (this node alone) or chappe_cluster (the region's KV and leases,
%% docs/decisions/0010). chappe_cluster is started at boot, before the
%% supervisor, when this is chappe_cluster.
default(cluster) -> none;
%% On a cluster: how long a REGISTER waits for the region's quorum (ms),
%% and the Retry-After (s) of the 503 it gets without one.
default(registrar_cluster_timeout_ms) -> 1000;
default(registrar_retry_after) -> 5;
%% The node's hybrid logical clock (chappe_sip_hlc), when chappe_cluster
%% does not run one: its wall clock ({M, F, A} returning ms), and how far
%% (ms) a stamp from another node may move it past that wall clock.
default(wall_clock) -> {hlc, physical_clock, []};
default(hlc_max_offset_ms) -> 10000;
default(Key) -> default_ext(Key).

%% Bounds on the event state compositor (chappe_sip_esc): live publications
%% in all, and for one resource across its packages (a new one past either
%% gets 503 with Retry-After); the bytes of one PUBLISH body (413 above).
default_ext(esc_max_publications) -> 100000;
default_ext(esc_max_publications_per_resource) -> 16;
default_ext(esc_max_body_size) -> 65536;
%% Bounds on an event publication agent (chappe_sip_publisher): pending
%% updates buffered while one PUBLISH is in flight (RFC 3903 4), and max
%% body size in bytes.
default_ext(publisher_max_queue) -> 16;
default_ext(publisher_max_body_size) -> 65536;
%% Bounds on per-watcher NOTIFY senders (chappe_sip_notify_sender): max
%% queued NOTIFY requests in ordered mode and runner deadline (ms).
default_ext(notify_sender_max_queue) -> 16;
default_ext(notify_sender_timeout_ms) -> t64() + 5000;
%% Record-Route / flow-token authentication secret. When unset a per-node
%% random secret is generated at boot; set a stable shared value only if
%% record-routed dialogs must survive a restart or span a cluster.
default_ext(flow_token_secret) -> undefined;
%% How long a Record-Route marker stays valid (seconds). The expiry is
%% signed into the marker, so a dialog record-routed through us must end
%% within it.
default_ext(record_route_ttl_s) -> 86400;
%% Timer C (RFC 3261 16.6 step 11): how long a proxy or b2bua INVITE branch
%% may ring, reset by every provisional. On expiry the branch is cancelled
%% and counts as a 408. The RFC wants more than 3 minutes; 185 s is nta's.
default_ext(timer_c_ms) -> 185000;
%% B2BUA reliable provisional relay queue (RFC 3262 3): maximum number of
%% B-side reliable 1xx responses buffered while an A-side PRACK is pending,
%% and maximum wait for A's PRACK before rejecting the INVITE with 504
%% (64*T1 per RFC 3262 3).
default_ext(b2b_max_reliable_provisionals) -> 16;
default_ext(b2b_prack_timeout_ms) -> t64();
%% RFC 6026 7.2: after the first 2xx a proxy keeps forwarding new 2xx
%% (other forks) for Timer M, 64*T1 of the stack's T1 unless set.
default_ext(proxy_accepted_ms) -> t64();
%% RFC 5393 5.3.3: default and maximum allowable Incoming Max-Breadth on
%% proxied requests (RECOMMENDED 60).
default_ext(proxy_max_breadth) -> 60;
%% Media control-plane backends (chappe_sip_media), read when
%% chappe_sip:start/1 gets no `media' option. Empty disables media entirely;
%% nothing in chappe_rtpengine/chappe_mix is started. Shape:
%%   #{rtpengine => #{nodes => [#{name := atom(), host := _, port := _}]},
%%     mix => #{ip => inet:ip_address(), advertise => inet:ip_address(),
%%              rate => 8000 | 16000, law => ulaw | alaw,
%%              depth => pos_integer()}}
default_ext(media) -> #{};
%% OPTIONS-monitored peers (chappe_sip_peers) added at start: a list of
%% {Name, Opts}, or a map Name => Opts.
default_ext(peers) -> [];
%% Session timers (RFC 4028). session_expires: the interval (s) a UAC asks
%% for and a UAS asks for when the caller supports timers; undefined never
%% asks (a peer's request is still honored). session_min_se: the smallest
%% interval accepted, below it a request with Supported: timer gets 422
%% (RFC 4028 5 puts the floor at 90). session_refresher: who refreshes when
%% the UAS picks (uac | uas).
default_ext(session_expires) -> undefined;
default_ext(session_min_se) -> 90;
default_ext(session_refresher) -> uac;
%% SIPREC client (chappe_sip_siprec): the recording server a recording goes
%% to when start/3 names none; how many recordings one call may have at
%% once; how long a recording server may take to answer an INVITE or a
%% re-INVITE before the recording is given up (ms).
default_ext(siprec_srs) -> undefined;
default_ext(siprec_max_per_call) -> 2;
default_ext(siprec_answer_timeout_ms) -> 10000;
%% SIPREC recording server (chappe_sip_siprec_srs): the store module
%% `store => default' writes each stream to (open/2, write/2, close/2).
default_ext(siprec_store) -> chappe_audio_store;
%% The UDP ports its receivers bind, {Min, Max} (a container publishes only
%% those); undefined binds any port. serve/3's rtp_ports overrides it.
default_ext(siprec_rtp_ports) -> undefined;
default_ext(_) -> undefined.
