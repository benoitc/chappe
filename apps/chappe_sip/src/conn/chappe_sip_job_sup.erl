%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Dynamic supervisor for bounded short-lived stack jobs: proxy 2xx ACK
%% forwarding, B2BUA INFO/early-UPDATE/manual-ACK helpers, and asynchronous
%% dialog cleanup (BYE).
%%
%% Children are temporary and bounded by `max_ack_workers' (for proxy 2xx ACK
%% forwarders) and `max_sip_jobs' (for all stack jobs). Jobs that belong to a
%% live caller pass `#{owner => Pid}' so they abort immediately if their owner
%% exits; detached cleanup jobs trap exits briefly so they finish within the
%% supervisor's shutdown window.
-module(chappe_sip_job_sup).
-behaviour(supervisor).

-export([
    start_link/0,
    start_job/1,
    start_job/2,
    start_ack/1,
    destroy_dialog/2,
    active/0
]).
-export([init/1, job/2]).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% Run a detached cleanup or helper job under supervision.
-spec start_job(fun(() -> term())) -> {ok, pid()} | {error, term()}.
start_job(Fun) when is_function(Fun, 0) ->
    start_job(Fun, #{}).

%% Run a supervised job. Opts:
%%   owner => pid()   abort the job immediately if Owner exits
%%   limit => pos_integer()  override the active-job cap
-spec start_job(fun(() -> term()), map()) -> {ok, pid()} | {error, term()}.
start_job(Fun, Opts) when is_function(Fun, 0), is_map(Opts) ->
    Limit = maps:get(limit, Opts, chappe_sip_config:get(max_sip_jobs)),
    admit(Fun, Opts, Limit).

%% Run a proxy 2xx-ACK forwarding job bounded by max_ack_workers.
-spec start_ack(fun(() -> term())) -> {ok, pid()} | {error, term()}.
start_ack(Fun) when is_function(Fun, 0) ->
    Limit = chappe_sip_config:get(max_ack_workers),
    admit(Fun, #{}, Limit).

%% End a dialog asynchronously under supervision, swallowing exit errors if
%% the dialog is already gone.
-spec destroy_dialog(chappe_sip_dialog:dialog(), map()) ->
    {ok, pid()} | {error, term()}.
destroy_dialog(Dialog, Opts) when is_map(Opts) ->
    start_job(fun() ->
        try chappe_sip_dialog:destroy(Dialog, Opts) of
            _ -> ok
        catch
            exit:_ -> ok
        end
    end).

%% Number of currently active supervised jobs.
-spec active() -> non_neg_integer().
active() ->
    case whereis(?MODULE) of
        undefined ->
            0;
        _Pid ->
            Counts = supervisor:count_children(?MODULE),
            proplists:get_value(active, Counts, 0)
    end.

%% Supervisor child entrypoint.
-spec job(fun(() -> term()), map()) -> {ok, pid()}.
job(Fun, #{owner := Owner} = Opts) when is_pid(Owner) ->
    Timeout = maps:get(timeout_ms, Opts, chappe_sip_config:t64() + 5000),
    {ok, proc_lib:spawn_link(fun() -> run_owned(Owner, Fun, Timeout) end)};
job(Fun, _Opts) ->
    {ok,
        proc_lib:spawn_link(fun() ->
            process_flag(trap_exit, true),
            try
                Fun()
            catch
                _:_ -> ok
            end
        end)}.

init([]) ->
    Child = #{
        id => chappe_sip_job,
        start => {?MODULE, job, []},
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

admit(Fun, Opts, Limit) ->
    case whereis(?MODULE) of
        undefined ->
            {error, not_started};
        _Pid ->
            case active() >= Limit of
                true -> {error, overloaded};
                false -> supervisor:start_child(?MODULE, [Fun, Opts])
            end
    end.

run_owned(Owner, Fun, Timeout) ->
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
            ok
    after Timeout ->
        demonitor(OMon, [flush]),
        demonitor(WMon, [flush]),
        exit(WPid, kill),
        ok
    end.
