%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Supervised TCP acceptor worker for one chappe_audio_listener.
%%
%% Runs as a temporary child of chappe_audio_acceptor_sup, monitors its owning
%% listener, accepts sockets one at a time, enforces `max_pending' and
%% `max_pending_per_ip' before starting a chappe_audio_conn handshake, and exits
%% normally as soon as the listening socket closes or its owner dies.
-module(chappe_audio_acceptor).

-export([start_link/3]).
-export([init/3]).

-spec start_link(pid(), gen_tcp:socket(), chappe_audio_listener:cfg()) ->
    {ok, pid()}.
start_link(Owner, LSock, Cfg) ->
    proc_lib:start_link(?MODULE, init, [Owner, LSock, Cfg]).

-spec init(pid(), gen_tcp:socket(), chappe_audio_listener:cfg()) -> no_return().
init(Owner, LSock, Cfg) ->
    OwnerMon = monitor(process, Owner),
    proc_lib:init_ack({ok, self()}),
    accept(OwnerMon, LSock, Cfg, #{}).

%% Take a connection, start its handshake, and track the handshakes going
%% (monitor => peer address) so their number stays under max_pending and
%% max_pending_per_ip.
accept(OwnerMon, LSock, Cfg, Pending0) ->
    Pending = reap(OwnerMon, Pending0),
    case gen_tcp:accept(LSock, 1000) of
        {ok, Sock} ->
            case admit(Sock, Pending, Cfg) of
                {ok, Ip} ->
                    accept(
                        OwnerMon, LSock, Cfg, handshake(Sock, Ip, Cfg, Pending)
                    );
                full ->
                    _ = gen_tcp:close(Sock),
                    accept(OwnerMon, LSock, Cfg, Pending)
            end;
        {error, timeout} ->
            accept(OwnerMon, LSock, Cfg, Pending);
        {error, closed} ->
            exit(normal);
        {error, _} ->
            %% emfile and the like: back off a little, then go on
            timer:sleep(100),
            accept(OwnerMon, LSock, Cfg, Pending)
    end.

admit(_Sock, Pending, #{max_pending := Max}) when map_size(Pending) >= Max ->
    full;
admit(Sock, Pending, #{max_pending_per_ip := PerIp}) ->
    case inet:peername(Sock) of
        {ok, {Ip, _}} ->
            case length([x || _ := I <- Pending, I =:= Ip]) >= PerIp of
                true -> full;
                false -> {ok, Ip}
            end;
        {error, _} ->
            full
    end.

handshake(Sock, Ip, Cfg, Pending) ->
    case supervisor:start_child(chappe_audio_conn_sup, [Cfg]) of
        {ok, Pid} ->
            case gen_tcp:controlling_process(Sock, Pid) of
                ok ->
                    chappe_audio_conn:go(Pid, Sock),
                    Pending#{monitor(process, Pid) => Ip};
                {error, _} ->
                    _ = gen_tcp:close(Sock),
                    exit(Pid, kill),
                    Pending
            end;
        {error, _} ->
            _ = gen_tcp:close(Sock),
            Pending
    end.

reap(OwnerMon, Pending) ->
    receive
        {'DOWN', OwnerMon, process, _, _} ->
            exit(normal);
        stop ->
            exit(normal);
        {'DOWN', Mon, process, _, _} ->
            reap(OwnerMon, maps:remove(Mon, Pending))
    after 0 ->
        Pending
    end.
