%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Supervised TCP acceptor worker for one chappe_esl_listener.
%%
%% Runs as a temporary child of chappe_esl_acceptor_sup, monitors its owning
%% listener, screens accepted sockets against the CIDR allow list, asks the
%% listener to admit each connection under `max_pending', hands off socket
%% ownership, and exits normally when the listen socket closes or the listener
%% dies.
-module(chappe_esl_acceptor).

-export([start_link/3]).
-export([init/3]).
-ifdef(TEST).
-export([handoff/2]).
-endif.

-include_lib("kernel/include/logger.hrl").

-define(ACCEPT_ERROR_BACKOFF_MS, 100).

-spec start_link(pid(), gen_tcp:socket(), [term()]) -> {ok, pid()}.
start_link(Owner, Listen, Allow) ->
    proc_lib:start_link(?MODULE, init, [Owner, Listen, Allow]).

-spec init(pid(), gen_tcp:socket(), [term()]) -> no_return().
init(Owner, Listen, Allow) ->
    OwnerMon = monitor(process, Owner),
    proc_lib:init_ack({ok, self()}),
    accept_loop(Owner, OwnerMon, Listen, Allow).

accept_loop(Owner, OwnerMon, Listen, Allow) ->
    check_owner(OwnerMon),
    case gen_tcp:accept(Listen, 1000) of
        {ok, Socket} ->
            screen(Owner, Socket, Allow),
            accept_loop(Owner, OwnerMon, Listen, Allow);
        {error, timeout} ->
            accept_loop(Owner, OwnerMon, Listen, Allow);
        {error, closed} ->
            exit(normal);
        {error, Reason} ->
            ?LOG_WARNING("chappe_esl_listener: accept error ~p", [Reason]),
            timer:sleep(?ACCEPT_ERROR_BACKOFF_MS),
            accept_loop(Owner, OwnerMon, Listen, Allow)
    end.

check_owner(OwnerMon) ->
    receive
        {'DOWN', OwnerMon, process, _, _} -> exit(normal);
        stop -> exit(normal)
    after 0 ->
        ok
    end.

%% No allow list takes every peer that reaches the bound address.
screen(Owner, Socket, []) ->
    handoff(Owner, Socket);
screen(Owner, Socket, Allow) ->
    case inet:peername(Socket) of
        {ok, {Ip, _Port} = Peer} ->
            case chappe_esl_cidr:member(Ip, Allow) of
                true -> handoff(Owner, Socket);
                false -> refuse(Owner, Socket, Peer)
            end;
        {error, Reason} ->
            refuse(Owner, Socket, Reason)
    end.

%% counted before the close, so a peer that sees the close also sees the
%% count in listener_stats/1
refuse(Owner, Socket, Peer) ->
    gen_server:cast(Owner, {refused, Peer}),
    _ = gen_tcp:close(Socket),
    ok.

-spec handoff(pid(), gen_tcp:socket()) -> ok | {error, term()}.
handoff(Owner, Socket) ->
    case gen_server:call(Owner, admit, infinity) of
        {ok, Conn} ->
            case gen_tcp:controlling_process(Socket, Conn) of
                ok ->
                    chappe_esl_conn:activate(Conn, Socket);
                {error, _} ->
                    %% the connection would wait for a socket that never
                    %% comes, holding a max_pending slot
                    _ = gen_tcp:close(Socket),
                    chappe_esl_outbound_sup:stop_conn(Conn)
            end;
        busy ->
            gen_tcp:close(Socket);
        {error, _Reason} ->
            gen_tcp:close(Socket)
    end.
