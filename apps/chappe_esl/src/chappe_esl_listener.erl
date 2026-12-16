%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Outbound listener. Owns one listen socket and a supervised acceptor
%% (chappe_esl_acceptor under chappe_esl_acceptor_sup). For each connection
%% FreeSWITCH opens, the acceptor checks the peer against the `allow' list
%% first: a refused peer is closed and counted, before any byte is read or any
%% process started. An allowed peer is admitted here, which starts a
%% chappe_esl_conn (outbound) under chappe_esl_outbound_sup unless
%% `max_pending' connections are still waiting for their channel data (the new
%% one is then closed and counted as busy). The acceptor transfers socket
%% ownership to the connection and activates it; the connection sends
%% "connect", reads the channel data within `first_frame_timeout', tells the
%% listener, and starts the user handler under chappe_esl_handler_sup.
-module(chappe_esl_listener).
-behaviour(gen_server).

-export([start_link/1, stats/1]).
%% the acceptor's handoff, exported for the failed-handoff test only
-ifdef(TEST).
-export([handoff/2]).
-endif.
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-include_lib("kernel/include/logger.hrl").

-define(MAX_PENDING, 64).
-define(FIRST_FRAME_TIMEOUT, 5000).

-record(state, {
    ref :: term(),
    ip :: inet:ip_address(),
    handler :: module(),
    handler_args :: term(),
    conn_opts :: map(),
    max_pending :: pos_integer(),
    allow :: [term()],
    listen :: gen_tcp:socket(),
    acceptor :: pid(),
    acceptor_mon :: reference(),
    %% connections still waiting for their channel data
    pending = #{} :: #{pid() => reference()},
    counters = #{
        accepted => 0, refused => 0, busy => 0, first_frame_timeouts => 0
    } :: #{atom() => non_neg_integer()}
}).

-type state() :: #state{}.

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

%% Counters: accepted (connections started), refused (peers outside
%% `allow'), busy (closed past `max_pending'), first_frame_timeouts, and
%% pending (connections waiting for their channel data now).
-spec stats(pid()) -> #{atom() => term()}.
stats(Listener) ->
    gen_server:call(Listener, stats).

-spec init(map()) -> {ok, state()} | {stop, term()}.
init(Opts) ->
    Port = maps:get(port, Opts),
    Handler = maps:get(handler, Opts),
    Args = maps:get(handler_args, Opts, undefined),
    ConnOpts = (maps:with([linger], Opts))#{
        listener => self(),
        first_frame_timeout =>
            maps:get(first_frame_timeout, Opts, ?FIRST_FRAME_TIMEOUT)
    },
    Ip = maps:get(ip, Opts, {127, 0, 0, 1}),
    %% validated by chappe_esl:start_listener/4
    {ok, Allow} = chappe_esl_cidr:parse_list(maps:get(allow, Opts, [])),
    ListenOpts = [
        binary,
        {packet, raw},
        {active, false},
        {reuseaddr, true},
        {backlog, maps:get(backlog, Opts, 128)}
        | ip_opts(Ip)
    ],
    case gen_tcp:listen(Port, ListenOpts) of
        {ok, Listen} ->
            case start_acceptor(Listen, Allow) of
                {ok, Acceptor, Mon} ->
                    {ok, #state{
                        ref = maps:get(ref, Opts, Port),
                        ip = Ip,
                        handler = Handler,
                        handler_args = Args,
                        conn_opts = ConnOpts,
                        max_pending = maps:get(max_pending, Opts, ?MAX_PENDING),
                        allow = Allow,
                        listen = Listen,
                        acceptor = Acceptor,
                        acceptor_mon = Mon
                    }};
                {error, Reason} ->
                    _ = gen_tcp:close(Listen),
                    {stop, Reason}
            end;
        {error, Reason} ->
            {stop, {listen_failed, Reason}}
    end.

handle_call(admit, _From, State) ->
    admit(State);
handle_call(stats, _From, #state{} = State) ->
    #state{counters = C, pending = P, ip = Ip, ref = Ref} = State,
    {reply, C#{pending => map_size(P), ip => Ip, ref => Ref}, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast({refused, Peer}, State) ->
    ?LOG_INFO("chappe_esl_listener: refused peer ~p (not in allow)", [Peer]),
    {noreply, bump(refused, State)};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(
    {'DOWN', Mon, process, Pid, normal},
    #state{acceptor = Pid, acceptor_mon = Mon} = State
) ->
    {stop, normal, State};
handle_info(
    {'DOWN', Mon, process, Pid, Reason},
    #state{acceptor = Pid, acceptor_mon = Mon, listen = Listen, allow = Allow} =
        State
) ->
    case start_acceptor(Listen, Allow) of
        {ok, NewAcc, NewMon} ->
            {noreply, State#state{acceptor = NewAcc, acceptor_mon = NewMon}};
        {error, _} ->
            {stop, {acceptor_down, Reason}, State}
    end;
handle_info({chappe_esl_listener, Conn, ready}, State) ->
    {noreply, settle(Conn, State)};
handle_info({chappe_esl_listener, Conn, first_frame_timeout}, State) ->
    {noreply, bump(first_frame_timeouts, settle(Conn, State))};
handle_info({'DOWN', _Mon, process, Conn, _Reason}, State) ->
    {noreply, settle(Conn, State)};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(
    _Reason, #state{listen = Listen, acceptor = Acc, acceptor_mon = Mon}
) ->
    _ = demonitor(Mon, [flush]),
    _ = gen_tcp:close(Listen),
    Acc ! stop,
    ok.

%% internal

%% Start a connection for an accepted socket, unless max_pending are still
%% waiting for their channel data.
admit(#state{pending = P, max_pending = Max} = State) when
    map_size(P) >= Max
->
    {reply, busy, bump(busy, State)};
admit(#state{handler = H, handler_args = A, conn_opts = O} = State) ->
    case chappe_esl_outbound_sup:start_conn(H, A, O) of
        {ok, Conn} ->
            P = (State#state.pending)#{Conn => monitor(process, Conn)},
            {reply, {ok, Conn}, bump(accepted, State#state{pending = P})};
        {error, Reason} ->
            ?LOG_WARNING("chappe_esl_listener: start_conn failed ~p", [Reason]),
            {reply, {error, Reason}, State}
    end.

%% The connection has its channel data, or is gone: it no longer counts.
settle(Conn, #state{pending = P} = State) ->
    case maps:take(Conn, P) of
        {Mon, P1} ->
            demonitor(Mon, [flush]),
            State#state{pending = P1};
        error ->
            State
    end.

bump(Key, #state{counters = C} = State) ->
    State#state{counters = maps:update_with(Key, fun(N) -> N + 1 end, C)}.

%% An IPv6 address needs inet6.
ip_opts({_, _, _, _} = Ip) -> [{ip, Ip}];
ip_opts(Ip) -> [inet6, {ip, Ip}].

start_acceptor(Listen, Allow) ->
    case chappe_esl_sup:start_acceptor(self(), Listen, Allow) of
        {ok, Pid} -> {ok, Pid, monitor(process, Pid)};
        {error, _} = Err -> Err
    end.

-ifdef(TEST).
handoff(Owner, Socket) ->
    chappe_esl_acceptor:handoff(Owner, Socket).
-endif.
