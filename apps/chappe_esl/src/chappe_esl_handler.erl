%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Behaviour for outbound (dialplan socket) connections.
%%
%% The outbound listener starts one handler process per accepted channel and
%% calls handle_channel/3 in it with the connection and the initial channel
%% data event. The callback drives the channel with the chappe_esl API (execute,
%% api, subscribe, and so on) and returns when it is done. It runs in its own
%% process, so it may block on chappe_esl:execute/4 and receive {chappe_esl_event, ...}
%% messages. When it returns or exits, the connection closes, unless it gave
%% the connection to another process with chappe_esl:set_controlling_process/2
%% (chappe_esl_call does): the connection then ends with that process.
-module(chappe_esl_handler).

-export([start_link/4]).

-callback handle_channel(
    Conn :: pid(),
    Channel :: chappe_esl_event:event(),
    Args :: term()
) -> term().

%% Supervisor child entrypoint for one outbound channel handler.
-spec start_link(pid(), module(), chappe_esl_event:event(), term()) ->
    {ok, pid()}.
start_link(Conn, Mod, Channel, Args) ->
    {ok,
        proc_lib:spawn_link(fun() -> Mod:handle_channel(Conn, Channel, Args) end)}.
