%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Top-level supervisor for chappe_dsp.
-module(chappe_dsp_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    _ = ensure_limits_table(),
    Flags = #{strategy => one_for_one, intensity => 5, period => 10},
    Children = [
        #{
            id => chappe_dsp_worker_sup,
            start => {chappe_dsp_worker_sup, start_link, []},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [chappe_dsp_worker_sup]
        }
    ],
    {ok, {Flags, Children}}.

ensure_limits_table() ->
    case ets:whereis(chappe_dsp_limits) of
        undefined ->
            ets:new(chappe_dsp_limits, [
                named_table, public, set, {read_concurrency, true}
            ]);
        Tid ->
            Tid
    end.
