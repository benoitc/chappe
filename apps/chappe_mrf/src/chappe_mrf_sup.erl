%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Root supervisor: the registry of the calls waiting for FreeSWITCH, then
%% dynamic temporary pools for bounded cleanup/helper jobs, V.18 TX pumps,
%% endpoints, and conferences (all temporary: an endpoint or a conference that
%% stops is not restarted, its owner hears of it). The supervisor owns the
%% registry's table, so a registry that restarts keeps every entry. The jobs'
%% pool starts before the others, so it stops after them: the cleanups of an
%% endpoint or a room that stops with the app still find it.
-module(chappe_mrf_sup).
-behaviour(supervisor).

-export([
    start_link/0,
    start_endpoint/1,
    start_conf/1,
    start_job/1,
    start_job/2,
    start_monitored_job/2,
    start_v18_pump/4,
    active_jobs/0
]).
-export([init/1, job/2]).

-define(DEFAULT_MAX_JOBS, 2048).
-define(DEFAULT_JOB_TIMEOUT_MS, 300000).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, top).

-spec start_endpoint(map()) -> {ok, pid()} | {error, term()}.
start_endpoint(Args) ->
    supervisor:start_child(chappe_mrf_ep_sup, [Args]).

-spec start_conf(map()) -> {ok, pid()} | {error, term()}.
start_conf(Args) ->
    supervisor:start_child(chappe_mrf_conf_sup, [Args]).

%% Run Fun once, in a bounded process of the jobs' pool (chappe_mrf_lib:later/1).
-spec start_job(fun(() -> term())) -> {ok, pid()} | {error, term()}.
start_job(Fun) when is_function(Fun, 0) ->
    start_job(Fun, #{}).

%% Run Fun in the jobs' pool. Opts:
%%   owner => pid()         abort the job if Owner exits
%%   timeout_ms => pos_int  maximum lifetime for an owner-bound job
%%   limit => pos_int       override max_jobs cap
-spec start_job(fun(() -> term()), map()) -> {ok, pid()} | {error, term()}.
start_job(Fun, Opts) when is_function(Fun, 0), is_map(Opts) ->
    case whereis(chappe_mrf_job_sup) of
        undefined ->
            {error, not_started};
        _Pid ->
            Default = application:get_env(
                chappe_mrf, max_jobs, ?DEFAULT_MAX_JOBS
            ),
            Limit = maps:get(limit, Opts, Default),
            case active_jobs() >= Limit of
                true -> {error, overloaded};
                false -> supervisor:start_child(chappe_mrf_job_sup, [Fun, Opts])
            end
    end.

-spec start_monitored_job(fun(() -> term()), map()) ->
    {ok, pid(), reference()} | {error, term()}.
start_monitored_job(Fun, Opts) ->
    case start_job(Fun, Opts) of
        {ok, Pid} -> {ok, Pid, monitor(process, Pid)};
        {error, _} = Err -> Err
    end.

-spec active_jobs() -> non_neg_integer().
active_jobs() ->
    case whereis(chappe_mrf_job_sup) of
        undefined ->
            0;
        _Pid ->
            Counts = supervisor:count_children(chappe_mrf_job_sup),
            proplists:get_value(active, Counts, 0)
    end.

-spec start_v18_pump(pid(), pid(), reference(), pid()) ->
    {ok, pid()} | {error, term()}.
start_v18_pump(Owner, Audio, StreamRef, Worker) ->
    supervisor:start_child(
        chappe_mrf_v18_pump_sup, [Owner, Audio, StreamRef, Worker]
    ).

%% A job of the pool: owner-bound jobs monitor their owner and abort if it
%% dies; detached cleanup jobs trap exits briefly to finish within shutdown.
-spec job(fun(() -> term()), map()) -> {ok, pid()}.
job(Fun, #{owner := Owner} = Opts) when is_pid(Owner) ->
    Timeout = maps:get(timeout_ms, Opts, ?DEFAULT_JOB_TIMEOUT_MS),
    {ok, proc_lib:spawn_link(fun() -> run_owned(Owner, Fun, Timeout) end)};
job(Fun, _Opts) ->
    {ok,
        proc_lib:spawn_link(fun() ->
            process_flag(trap_exit, true),
            Fun()
        end)}.

run_owned(Owner, Fun, Timeout) ->
    process_flag(trap_exit, true),
    OMon = monitor(process, Owner),
    {WPid, WMon} = spawn_monitor(Fun),
    receive
        {'DOWN', WMon, process, WPid, normal} ->
            demonitor(OMon, [flush]),
            ok;
        {'DOWN', WMon, process, WPid, Reason} ->
            demonitor(OMon, [flush]),
            exit(Reason);
        {'DOWN', OMon, process, Owner, _Reason} ->
            demonitor(WMon, [flush]),
            exit(WPid, kill),
            ok;
        {'EXIT', _From, Reason} ->
            demonitor(OMon, [flush]),
            demonitor(WMon, [flush]),
            exit(WPid, kill),
            exit(Reason)
    after Timeout ->
        demonitor(OMon, [flush]),
        demonitor(WMon, [flush]),
        exit(WPid, kill),
        ok
    end.

init(top) ->
    %% the registry's table is the supervisor's: it outlives a restart of
    %% the registry (chappe_mrf_registry)
    ok = chappe_mrf_registry:new_table(),
    Flags = #{strategy => one_for_one, intensity => 5, period => 10},
    {ok,
        {Flags, [
            #{
                id => chappe_mrf_registry,
                start => {chappe_mrf_registry, start_link, []},
                shutdown => 5000
            },
            pool(chappe_mrf_job_sup, {?MODULE, job}),
            pool(chappe_mrf_v18_pump_sup, {chappe_mrf_v18_pump, start_link}),
            pool(chappe_mrf_ep_sup, {chappe_mrf_endpoint, start_link}),
            pool(chappe_mrf_conf_sup, {chappe_mrf_conf, start_link})
        ]}};
init({pool, {Mod, Fun}}) ->
    Flags = #{strategy => simple_one_for_one, intensity => 100, period => 10},
    {ok,
        {Flags, [
            #{
                id => Mod,
                start => {Mod, Fun, []},
                restart => temporary,
                shutdown => 5000
            }
        ]}}.

pool(Name, Start) ->
    #{
        id => Name,
        start =>
            {supervisor, start_link, [{local, Name}, ?MODULE, {pool, Start}]},
        type => supervisor,
        shutdown => infinity
    }.
