%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Simple-one-for-one supervisor for isolated chappe_dsp_worker processes.
-module(chappe_dsp_worker_sup).
-behaviour(supervisor).

-export([start_link/0, start_worker/1, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec start_worker(map()) -> supervisor:startchild_ret().
start_worker(Opts) ->
    try
        supervisor:start_child(?MODULE, [Opts])
    catch
        exit:{noproc, _} -> {error, not_started}
    end.

-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    Flags = #{strategy => simple_one_for_one, intensity => 0, period => 1},
    Child = #{
        id => chappe_dsp_worker,
        start => {chappe_dsp_worker, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [chappe_dsp_worker]
    },
    {ok, {Flags, [Child]}}.
