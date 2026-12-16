%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Dynamic supervisor for per-node rtpengine health ping workers.
%%
%% Each child is temporary and monitors its owning pool process: if the pool
%% exits while a ping is blocked on a slow node, the ping aborts immediately.
%% chappe_rtpengine_pool keeps at most one in-flight ping per node.
-module(chappe_rtpengine_health_sup).
-behaviour(supervisor).

-export([start_link/0, start_ping/3, ping/3]).
-export([init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec start_ping(pid(), atom(), pos_integer()) ->
    {ok, pid()} | {error, term()}.
start_ping(Pool, Name, Incarnation) ->
    supervisor:start_child(?MODULE, [Pool, Name, Incarnation]).

-spec ping(pid(), atom(), pos_integer()) -> {ok, pid()}.
ping(Pool, Name, Incarnation) ->
    {ok, proc_lib:spawn_link(fun() -> run_ping(Pool, Name, Incarnation) end)}.

init([]) ->
    Child = #{
        id => chappe_rtpengine_health_ping,
        start => {?MODULE, ping, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [?MODULE]
    },
    {ok,
        {#{strategy => simple_one_for_one, intensity => 100, period => 10}, [
            Child
        ]}}.

%% ---- internal ----

run_ping(Pool, Name, Incarnation) ->
    OMon = monitor(process, Pool),
    Self = self(),
    {WPid, WMon} = spawn_monitor(fun() ->
        Result =
            try chappe_rtpengine_client:cmd(Name, ping) of
                {ok, _} -> ok;
                _ -> failure
            catch
                exit:_ -> failure
            end,
        Self ! {ping_done, Result}
    end),
    receive
        {ping_done, Result} ->
            demonitor(OMon, [flush]),
            demonitor(WMon, [flush]),
            gen_server:cast(Pool, {ping_result, Name, Incarnation, Result}),
            ok;
        {'DOWN', WMon, process, WPid, _Reason} ->
            demonitor(OMon, [flush]),
            gen_server:cast(Pool, {ping_result, Name, Incarnation, failure}),
            ok;
        {'DOWN', OMon, process, Pool, _Reason} ->
            demonitor(WMon, [flush]),
            exit(WPid, kill),
            ok
    after 60000 ->
        demonitor(OMon, [flush]),
        demonitor(WMon, [flush]),
        exit(WPid, kill),
        gen_server:cast(Pool, {ping_result, Name, Incarnation, failure}),
        ok
    end.
