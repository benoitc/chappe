%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc One WebSocket listener: the process that owns the listening socket,
%% and the streams opened on it.
%%
%% A supervised acceptor (chappe_audio_acceptor under chappe_audio_acceptor_sup)
%% takes connections one at a time and hands each to a handshake process
%% (chappe_audio_conn) under chappe_audio_conn_sup. It keeps at most
%% max_pending handshakes going, and at most max_pending_per_ip from one
%% address: past either, a new connection is closed at once, before a byte is
%% read, so a flood of idle connections costs one socket each for no longer
%% than the accept, and one address cannot take the listener's handshakes from
%% the others. Connected streams do not count: a FreeSWITCH node is one address
%% with a fork per call, and each fork passed the token check.
-module(chappe_audio_listener).
-behaviour(gen_server).

-export([start_link/1, info/1, open/2, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {
    lsock :: gen_tcp:socket(),
    acceptor :: pid(),
    acceptor_mon :: reference(),
    cfg :: cfg()
}).

-type state() :: #state{}.

%% What a handshake and a stream need from their listener.
-type cfg() :: #{
    port := inet:port_number(),
    ip := inet:ip_address(),
    prefix := binary(),
    url := binary(),
    max_pending := pos_integer(),
    max_pending_per_ip := pos_integer(),
    handshake_timeout := pos_integer(),
    max_handshake := pos_integer(),
    max_frame := pos_integer(),
    idle_timeout := timeout(),
    subprotocols := [binary()],
    tls := [ssl:tls_server_option()] | undefined
}.

-export_type([cfg/0]).

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(#{register := Name} = Opts) ->
    gen_server:start_link({local, Name}, ?MODULE, Opts, []);
start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

-spec info(chappe_audio:listener()) -> map().
info(L) ->
    gen_server:call(L, info).

%% Start a stream on the listener's node, waiting for its connection.
-spec open(chappe_audio:listener(), map()) ->
    {ok, pid(), binary()} | {error, term()}.
open(L, Opts) ->
    gen_server:call(L, {open, Opts}).

-spec stop(chappe_audio:listener()) -> ok.
stop(L) ->
    gen_server:stop(L).

%% ---- gen_server ----

-spec init(map()) -> {ok, state()} | {stop, term()}.
init(Opts) ->
    Ip = maps:get(ip, Opts, {127, 0, 0, 1}),
    Listen = [
        binary,
        {active, false},
        {packet, raw},
        {reuseaddr, true},
        {nodelay, true},
        {backlog, 128},
        {ip, Ip}
    ],
    case gen_tcp:listen(maps:get(port, Opts, 0), Listen) of
        {ok, LSock} ->
            {ok, Port} = inet:port(LSock),
            Cfg = cfg(Opts, Ip, Port),
            case start_acceptor(LSock, Cfg) of
                {ok, Acceptor, Mon} ->
                    {ok, #state{
                        lsock = LSock,
                        acceptor = Acceptor,
                        acceptor_mon = Mon,
                        cfg = Cfg
                    }};
                {error, Reason} ->
                    _ = gen_tcp:close(LSock),
                    {stop, Reason}
            end;
        {error, Reason} ->
            {stop, Reason}
    end.

cfg(Opts, Ip, Port) ->
    Tls = maps:get(tls, Opts, undefined),
    Scheme =
        case Tls of
            undefined -> <<"ws">>;
            _ -> <<"wss">>
        end,
    Url = iolist_to_binary([
        Scheme, <<"://">>, host(Ip), <<":">>, integer_to_binary(Port)
    ]),
    #{
        port => Port,
        ip => Ip,
        prefix => maps:get(prefix, Opts, <<"/audio">>),
        url => maps:get(url, Opts, Url),
        max_pending => maps:get(max_pending, Opts, 64),
        max_pending_per_ip => maps:get(max_pending_per_ip, Opts, 8),
        handshake_timeout => maps:get(handshake_timeout, Opts, 5000),
        max_handshake => maps:get(max_handshake, Opts, 8192),
        max_frame => maps:get(max_frame, Opts, 262144),
        idle_timeout => maps:get(idle_timeout, Opts, infinity),
        subprotocols => maps:get(subprotocols, Opts, [<<"audio.drachtio.org">>]),
        tls => Tls
    }.

host({0, 0, 0, 0}) -> <<"127.0.0.1">>;
host({_, _, _, _} = Ip) -> list_to_binary(inet:ntoa(Ip));
host(Ip) -> iolist_to_binary([<<"[">>, inet:ntoa(Ip), <<"]">>]).

handle_call(info, _From, #state{cfg = Cfg} = S) ->
    {reply, maps:without([tls], Cfg), S};
handle_call({open, Opts}, _From, #state{cfg = Cfg} = S) ->
    {reply, chappe_audio_stream:start(Opts, Cfg), S};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(
    {'DOWN', Mon, process, Pid, normal},
    #state{acceptor = Pid, acceptor_mon = Mon} = S
) ->
    {stop, normal, S};
handle_info(
    {'DOWN', Mon, process, Pid, Reason},
    #state{acceptor = Pid, acceptor_mon = Mon, lsock = LSock, cfg = Cfg} = S
) ->
    case start_acceptor(LSock, Cfg) of
        {ok, NewAcc, NewMon} ->
            {noreply, S#state{acceptor = NewAcc, acceptor_mon = NewMon}};
        {error, _} ->
            {stop, {acceptor, Reason}, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #state{lsock = LSock, acceptor = Acc, acceptor_mon = Mon}) ->
    _ = demonitor(Mon, [flush]),
    _ = gen_tcp:close(LSock),
    Acc ! stop,
    ok.

start_acceptor(LSock, Cfg) ->
    case
        supervisor:start_child(chappe_audio_acceptor_sup, [self(), LSock, Cfg])
    of
        {ok, Pid} -> {ok, Pid, monitor(process, Pid)};
        {error, _} = Err -> Err
    end.
