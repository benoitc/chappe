%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Bidirectional RFC 4103 Real-Time Text (T.140 + RFC 2198 RED) UDP RTP
%% worker process.
%%
%% Owned by a caller process (monitored; exits when the owner exits). Incoming
%% RTP text packets are decoded and loss-recovered via
%% `chappe_audio_rtt_codec' and delivered to the owner as:
%%   {chappe_audio_rtt, Pid, {text, Utf8Bin}}
%%   {chappe_audio_rtt, Pid, {loss, LostPackets}}
%%
%% Outgoing text enqueued via `send/2', `send_backspace/1', `send_newline/1',
%% or `send_bell/1' is paced at `tx_interval_ms' (default 300 ms, RFC 4103
%% 5.1) and capped at `cps' characters/second (default 30, RFC 4103 6),
%% carrying `redundancy' prior generations (default 2, RFC 4103 5.2) plus
%% trailing empty-primary redundancy flushes after typing stops.
-module(chappe_audio_rtt).
-behaviour(gen_server).

-export([
    start/1,
    start_link/1,
    stop/1,
    port/1,
    info/1,
    set_remote/2,
    send/2,
    send_backspace/1,
    send_newline/1,
    send_bell/1,
    flush/1
]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2
]).

-export_type([opts/0]).

-type opts() :: #{
    owner := pid(),
    ip => inet:ip_address(),
    ports => {inet:port_number(), inet:port_number()} | undefined,
    remote => {inet:ip_address(), inet:port_number()} | undefined,
    t140_pt => 96..127,
    red_pt => 96..127 | undefined,
    redundancy => 0..5,
    cps => pos_integer(),
    tx_interval_ms => pos_integer(),
    raw => boolean()
}.

-record(state, {
    owner :: pid(),
    owner_mon :: reference(),
    sock :: gen_udp:socket(),
    port :: inet:port_number(),
    remote :: {inet:ip_address(), inet:port_number()} | undefined,
    t140_pt = 98 :: 96..127,
    red_pt = 100 :: 96..127 | undefined,
    redundancy = 2 :: 0..5,
    cps = 30 :: pos_integer(),
    tx_interval_ms = 300 :: pos_integer(),
    ssrc :: non_neg_integer(),
    seq = 0 :: 0..65535,
    ts0 :: integer(),
    started = false :: boolean(),
    idle = true :: boolean(),
    tx_buf = <<>> :: binary(),
    history = [] :: [chappe_audio_rtt_codec:red_entry()],
    flush_left = 0 :: non_neg_integer(),
    timer :: reference() | undefined,
    rx :: chappe_audio_rtt_codec:rx_state(),
    tx_packets = 0 :: non_neg_integer(),
    rx_packets = 0 :: non_neg_integer()
}).
-type state() :: #state{}.

%% ---- public API ----

%% Start an RFC 4103 Real-Time Text worker under chappe_audio_rtt_sup.
-spec start(opts()) -> {ok, pid()} | {error, term()}.
start(Opts) when is_map(Opts) ->
    try
        supervisor:start_child(chappe_audio_rtt_sup, [Opts])
    catch
        exit:{noproc, _} -> {error, not_started}
    end;
start(_) ->
    {error, badarg}.

-spec start_link(opts()) -> gen_server:start_ret().
start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

-spec stop(pid()) -> ok.
stop(Pid) ->
    try
        gen_server:stop(Pid, normal, 5000)
    catch
        exit:_ -> ok
    end.

-spec port(pid()) -> inet:port_number().
port(Pid) ->
    gen_server:call(Pid, port).

-spec info(pid()) -> map().
info(Pid) ->
    gen_server:call(Pid, info).

-spec set_remote(pid(), map()) -> ok | {error, term()}.
set_remote(Pid, Upd) ->
    gen_server:call(Pid, {set_remote, Upd}).

%% Enqueue UTF-8 text to be transmitted over RFC 4103 RTP.
-spec send(pid(), iodata()) -> ok | {error, term()}.
send(Pid, Text) ->
    gen_server:call(Pid, {send, iolist_to_binary(Text)}).

-spec send_backspace(pid()) -> ok | {error, term()}.
send_backspace(Pid) ->
    send(Pid, chappe_audio_rtt_codec:backspace()).

-spec send_newline(pid()) -> ok | {error, term()}.
send_newline(Pid) ->
    send(Pid, chappe_audio_rtt_codec:newline()).

-spec send_bell(pid()) -> ok | {error, term()}.
send_bell(Pid) ->
    send(Pid, chappe_audio_rtt_codec:bell()).

%% Immediately trigger one transmission tick (flushes queued text without
%% waiting for tx_interval_ms).
-spec flush(pid()) -> ok.
flush(Pid) ->
    gen_server:call(Pid, flush).

%% ---- gen_server ----

-spec init(opts()) -> {ok, state()} | {stop, term()}.
init(#{owner := Owner} = Opts) ->
    Ip = maps:get(ip, Opts, {127, 0, 0, 1}),
    Ports = maps:get(ports, Opts, undefined),
    case open_udp(Ip, Ports) of
        {ok, Sock, Port} ->
            T140Pt = maps:get(t140_pt, Opts, 98),
            RedPt = maps:get(red_pt, Opts, 100),
            Red = maps:get(redundancy, Opts, 2),
            <<Ssrc:32, Seq:16>> = crypto:strong_rand_bytes(6),
            Rx = chappe_audio_rtt_codec:rx_new(#{
                t140_pt => T140Pt,
                red_pt => RedPt,
                raw => maps:get(raw, Opts, false)
            }),
            {ok, #state{
                owner = Owner,
                owner_mon = monitor(process, Owner),
                sock = Sock,
                port = Port,
                remote = maps:get(remote, Opts, undefined),
                t140_pt = T140Pt,
                red_pt = RedPt,
                redundancy = Red,
                cps = maps:get(cps, Opts, 30),
                tx_interval_ms = maps:get(tx_interval_ms, Opts, 300),
                ssrc = Ssrc,
                seq = Seq,
                ts0 = erlang:monotonic_time(millisecond),
                rx = Rx
            }};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(port, _From, #state{port = Port} = S) ->
    {reply, Port, S};
handle_call(info, _From, S) ->
    Info = #{
        port => S#state.port,
        remote => S#state.remote,
        t140_pt => S#state.t140_pt,
        red_pt => S#state.red_pt,
        redundancy => S#state.redundancy,
        cps => S#state.cps,
        tx_interval_ms => S#state.tx_interval_ms,
        tx_packets => S#state.tx_packets,
        rx_packets => S#state.rx_packets
    },
    {reply, Info, S};
handle_call({set_remote, Upd}, _From, S0) ->
    S1 = apply_remote(Upd, S0),
    {reply, ok, S1};
handle_call({send, <<>>}, _From, S) ->
    {reply, ok, S};
handle_call({send, Bin}, _From, #state{tx_buf = Buf} = S) ->
    S1 = ensure_timer(S#state{tx_buf = <<Buf/binary, Bin/binary>>}),
    {reply, ok, S1};
handle_call(flush, _From, S) ->
    {reply, ok, tx_tick(cancel_timer(S))};
handle_call(_Req, _From, S) ->
    {reply, {error, unsupported}, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(
    {udp, Sock, Ip, Port, Packet},
    #state{sock = Sock, remote = Rem, rx = Rx, rx_packets = N} = S
) ->
    Rem1 =
        case Rem of
            undefined -> {Ip, Port};
            _ -> Rem
        end,
    {Events, Rx1} = chappe_audio_rtt_codec:rx_packet(Packet, Rx),
    lists:foreach(
        fun(Ev) -> S#state.owner ! {?MODULE, self(), Ev} end, Events
    ),
    {noreply, S#state{remote = Rem1, rx = Rx1, rx_packets = N + 1}};
handle_info(tx_tick, S) ->
    {noreply, tx_tick(S#state{timer = undefined})};
handle_info({'DOWN', Mon, process, _Pid, _Why}, #state{owner_mon = Mon} = S) ->
    {stop, normal, S};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, #state{sock = Sock}) ->
    _ = gen_udp:close(Sock),
    ok.

%% ---- internal TX pacing & RED flush ----

tx_tick(#state{remote = undefined} = S) ->
    %% Keep buffer until remote is set; reschedule if text is queued
    case S#state.tx_buf of
        <<>> -> S;
        _ -> ensure_timer(S)
    end;
tx_tick(#state{tx_buf = <<>>, flush_left = 0} = S) ->
    S#state{idle = true, history = []};
tx_tick(#state{tx_buf = <<>>, flush_left = Left} = S) when Left > 0 ->
    %% RFC 4103 5.2: send empty primary carrying prior redundant generations
    S1 = send_packet(<<>>, false, S),
    Left1 = Left - 1,
    S2 = S1#state{flush_left = Left1},
    case Left1 of
        0 -> S2#state{idle = true, history = []};
        _ -> ensure_timer(S2)
    end;
tx_tick(#state{tx_buf = Buf, cps = Cps, tx_interval_ms = Interval} = S) ->
    MaxChars = max(1, (Cps * Interval) div 1000),
    {Chunk0, Rest} = chappe_audio_rtt_codec:take_utf8_chars(Buf, MaxChars),
    {Chunk, Started1} =
        case S#state.started of
            false ->
                {
                    <<(chappe_audio_rtt_codec:bom())/binary, Chunk0/binary>>,
                    true
                };
            true ->
                {Chunk0, true}
        end,
    Marker = S#state.idle,
    S1 = send_packet(Chunk, Marker, S#state{
        started = Started1, idle = false, tx_buf = Rest
    }),
    FlushLeft =
        case {Rest, S1#state.red_pt, S1#state.redundancy} of
            {<<>>, RedPt, R} when RedPt =/= undefined, R > 0 -> R;
            _ -> 0
        end,
    S2 = S1#state{flush_left = FlushLeft},
    case Rest =/= <<>> orelse FlushLeft > 0 of
        true -> ensure_timer(S2);
        false -> S2#state{idle = true}
    end.

send_packet(
    Primary,
    Marker,
    #state{
        sock = Sock,
        remote = {Ip, Port},
        t140_pt = T140Pt,
        red_pt = RedPt,
        redundancy = Red,
        ssrc = Ssrc,
        seq = Seq,
        ts0 = Ts0,
        history = Hist,
        tx_packets = N
    } = S
) ->
    Ts = (erlang:monotonic_time(millisecond) - Ts0) band 16#FFFFFFFF,
    {Pt, Payload} =
        case RedPt of
            undefined ->
                {T140Pt, Primary};
            _ ->
                {RedPt,
                    chappe_audio_rtt_codec:encode_red(
                        T140Pt, Ts, Primary, Hist
                    )}
        end,
    Pkt = chappe_audio_rtt_codec:pack_rtp(Marker, Pt, Seq, Ts, {Ssrc, Payload}),
    _ = gen_udp:send(Sock, Ip, Port, Pkt),
    Hist1 = trim_history(Hist ++ [{Ts, Primary}], Red),
    S#state{
        seq = (Seq + 1) band 16#FFFF,
        history = Hist1,
        tx_packets = N + 1
    }.

trim_history(_List, 0) ->
    [];
trim_history(List, Max) when length(List) > Max ->
    lists:nthtail(length(List) - Max, List);
trim_history(List, _Max) ->
    List.

apply_remote(Upd, #state{rx = Rx0} = S) ->
    T140Pt = maps:get(t140_pt, Upd, S#state.t140_pt),
    RedPt = maps:get(red_pt, Upd, S#state.red_pt),
    Red = maps:get(redundancy, Upd, S#state.redundancy),
    Cps = maps:get(cps, Upd, S#state.cps),
    Remote = maps:get(remote, Upd, S#state.remote),
    Rx1 = Rx0#{t140_pt := T140Pt, red_pt := RedPt},
    S1 = S#state{
        remote = Remote,
        t140_pt = T140Pt,
        red_pt = RedPt,
        redundancy = Red,
        cps = Cps,
        rx = Rx1
    },
    case Remote =/= undefined andalso S1#state.tx_buf =/= <<>> of
        true -> ensure_timer(S1);
        false -> S1
    end.

ensure_timer(#state{timer = undefined, tx_interval_ms = Ms} = S) ->
    S#state{timer = erlang:send_after(Ms, self(), tx_tick)};
ensure_timer(S) ->
    S.

cancel_timer(#state{timer = undefined} = S) ->
    S;
cancel_timer(#state{timer = T} = S) ->
    _ = erlang:cancel_timer(T),
    S#state{timer = undefined}.

open_udp(Ip, undefined) ->
    case udp_open(0, Ip) of
        {ok, Sock} ->
            {ok, Port} = inet:port(Sock),
            {ok, Sock, Port};
        Err ->
            Err
    end;
open_udp(Ip, {Lo, Hi}) when Lo =< Hi ->
    try_ports(Ip, Lo, Hi).

try_ports(_Ip, P, Hi) when P > Hi ->
    {error, eaddrinuse};
try_ports(Ip, P, Hi) ->
    case udp_open(P, Ip) of
        {ok, Sock} -> {ok, Sock, P};
        {error, eaddrinuse} -> try_ports(Ip, P + 1, Hi);
        Err -> Err
    end.

udp_open(Port, Ip) ->
    gen_udp:open(Port, [binary, {active, true}, {ip, Ip}]).
