%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Supervision, owner-death cleanup, crash isolation, cross-node ownership,
%% and concurrency-bound tests for chappe_mrf_job_sup and chappe_mrf_v18_pump.
-module(chappe_mrf_supervision_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    end_per_testcase/2
]).
-export([
    owner_death_aborts_jobs_and_v18_pump/1,
    crash_isolated_and_temporary/1,
    remote_node_owner_aborts_job_and_pump/1,
    flood_and_bound_job_pool/1
]).

all() ->
    [
        owner_death_aborts_jobs_and_v18_pump,
        crash_isolated_and_temporary,
        remote_node_owner_aborts_job_and_pump,
        flood_and_bound_job_pool
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_engine_fake, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_mrf),
    {ok, _} = application:ensure_all_started(chappe_audio),
    {ok, _} = application:ensure_all_started(chappe_dsp),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(chappe_mrf),
    _ = application:stop(chappe_dsp),
    _ = application:stop(chappe_audio),
    _ = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

end_per_testcase(_Case, _Config) ->
    application:unset_env(chappe_mrf, max_jobs),
    ok.

%% ---- cases ----

%% Owner death immediately aborts an owner-bound job and stops a supervised
%% V.18 TX pump, reclaiming supervisor children cleanly.
owner_death_aborts_jobs_and_v18_pump(_Config) ->
    Owner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Parent = self(),
    {ok, Job} = chappe_mrf_sup:start_job(
        fun() ->
            Parent ! {inner_started, self()},
            receive
                never -> ok
            end
        end,
        #{owner => Owner}
    ),
    Inner =
        receive
            {inner_started, P} -> P
        after 2000 -> ct:fail(inner_not_started)
        end,
    JobMon = monitor(process, Job),
    InnerMon = monitor(process, Inner),
    %% Also start a supervised V.18 TX pump owned by Owner.
    {ok, Audio} = chappe_audio:endpoint(#{rate => 8000, owner => self()}),
    {ok, StreamRef} = chappe_audio_ep:stream_start(Audio, #{rate => 8000}),
    {ok, DspW} = chappe_dsp:start_v18(#{owner => self(), rate => 8000}),
    try
        {ok, Pump} = chappe_mrf_sup:start_v18_pump(
            Owner, Audio, StreamRef, DspW
        ),
        ?assert(lists:member(Pump, active_pids(chappe_mrf_v18_pump_sup))),
        PumpMon = monitor(process, Pump),
        exit(Owner, kill),
        receive
            {'DOWN', JobMon, process, Job, normal} -> ok
        after 2000 -> ct:fail(job_not_aborted)
        end,
        receive
            {'DOWN', InnerMon, process, Inner, killed} -> ok
        after 2000 -> ct:fail(inner_not_killed)
        end,
        receive
            {'DOWN', PumpMon, process, Pump, normal} -> ok
        after 2000 -> ct:fail(pump_not_stopped_on_owner_death)
        end,
        wait_until(fun() -> chappe_mrf_sup:active_jobs() =:= 0 end),
        wait_until(fun() ->
            not lists:member(Pump, active_pids(chappe_mrf_v18_pump_sup))
        end)
    after
        _ = chappe_dsp:stop(DspW),
        _ = chappe_audio_ep:stop(Audio)
    end,
    ok.

%% Killing a job or V.18 pump does not restart the temporary child or affect
%% its supervisor or sibling processes.
crash_isolated_and_temporary(_Config) ->
    JobSup0 = whereis(chappe_mrf_job_sup),
    PumpSup0 = whereis(chappe_mrf_v18_pump_sup),
    {ok, Job} = chappe_mrf_sup:start_job(
        fun() -> exit(boom) end, #{owner => self()}
    ),
    JMon = monitor(process, Job),
    receive
        {'DOWN', JMon, process, Job, boom} -> ok
    after 2000 -> ct:fail(job_crash_not_seen)
    end,
    ?assertEqual(JobSup0, whereis(chappe_mrf_job_sup)),
    wait_until(fun() -> chappe_mrf_sup:active_jobs() =:= 0 end),
    {ok, Audio} = chappe_audio:endpoint(#{rate => 8000, owner => self()}),
    {ok, StreamRef} = chappe_audio_ep:stream_start(Audio, #{rate => 8000}),
    {ok, DspW} = chappe_dsp:start_v18(#{owner => self(), rate => 8000}),
    try
        {ok, Pump} = chappe_mrf_sup:start_v18_pump(
            self(), Audio, StreamRef, DspW
        ),
        PMon = monitor(process, Pump),
        exit(Pump, kill),
        receive
            {'DOWN', PMon, process, Pump, killed} -> ok
        after 2000 -> ct:fail(pump_crash_not_seen)
        end,
        ?assertEqual(PumpSup0, whereis(chappe_mrf_v18_pump_sup)),
        wait_until(fun() -> active_pids(chappe_mrf_v18_pump_sup) =:= [] end),
        ?assert(is_process_alive(Audio)),
        ?assert(is_process_alive(DspW))
    after
        _ = chappe_dsp:stop(DspW),
        _ = chappe_audio_ep:stop(Audio)
    end,
    ok.

%% A remote owner process on another Erlang node triggers clean shutdown of
%% both a supervised job and a V.18 pump when it dies.
remote_node_owner_aborts_job_and_pump(_Config) ->
    ok = ensure_dist(),
    Paths = lists:append([["-pa", P] || P <- code:get_path()]),
    {ok, Peer, Node} = peer:start_link(#{
        name => peer:random_name(),
        args => Paths
    }),
    {ok, Audio} = chappe_audio:endpoint(#{rate => 8000, owner => self()}),
    {ok, StreamRef} = chappe_audio_ep:stream_start(Audio, #{rate => 8000}),
    {ok, DspW} = chappe_dsp:start_v18(#{owner => self(), rate => 8000}),
    try
        RemoteOwner = erpc:call(Node, erlang, spawn, [
            fun() ->
                receive
                    stop -> ok
                end
            end
        ]),
        {ok, Job} = chappe_mrf_sup:start_job(
            fun() ->
                receive
                    never -> ok
                end
            end,
            #{owner => RemoteOwner}
        ),
        {ok, Pump} = chappe_mrf_sup:start_v18_pump(
            RemoteOwner, Audio, StreamRef, DspW
        ),
        JMon = monitor(process, Job),
        PMon = monitor(process, Pump),
        true = erpc:call(Node, erlang, exit, [RemoteOwner, kill]),
        receive
            {'DOWN', JMon, process, Job, normal} -> ok
        after 3000 -> ct:fail(remote_owner_job_not_stopped)
        end,
        receive
            {'DOWN', PMon, process, Pump, normal} -> ok
        after 3000 -> ct:fail(remote_owner_pump_not_stopped)
        end
    after
        _ = chappe_dsp:stop(DspW),
        _ = chappe_audio_ep:stop(Audio),
        peer:stop(Peer)
    end,
    ok.

%% max_jobs bounds concurrent supervised jobs and returns {error, overloaded},
%% reclaiming slots as jobs finish.
flood_and_bound_job_pool(_Config) ->
    application:set_env(chappe_mrf, max_jobs, 3),
    Gate = spawn(fun() -> gate_loop([]) end),
    Results = [
        chappe_mrf_sup:start_job(fun() ->
            Ref = make_ref(),
            Gate ! {wait, self(), Ref},
            receive
                {go, Ref} -> ok
            after 5000 -> ok
            end
        end)
     || _ <- lists:seq(1, 20)
    ],
    OkCount = length([P || {ok, P} <- Results]),
    OverloadedCount = length([x || {error, overloaded} <- Results]),
    ?assertEqual(3, OkCount),
    ?assertEqual(17, OverloadedCount),
    ?assertEqual(3, chappe_mrf_sup:active_jobs()),
    Gate ! release,
    wait_until(fun() -> chappe_mrf_sup:active_jobs() =:= 0 end),
    {ok, _} = chappe_mrf_sup:start_job(fun() -> ok end),
    wait_until(fun() -> chappe_mrf_sup:active_jobs() =:= 0 end),
    ok.

%% ---- helpers ----

gate_loop(Waiters) ->
    receive
        {wait, Pid, Ref} ->
            gate_loop([{Pid, Ref} | Waiters]);
        release ->
            [Pid ! {go, Ref} || {Pid, Ref} <- Waiters],
            ok
    end.

active_pids(Sup) ->
    [P || {_, P, _, _} <- supervisor:which_children(Sup), is_pid(P)].

wait_until(Fun) ->
    wait_until(Fun, 60).

wait_until(Fun, N) when N > 0 ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(25),
            wait_until(Fun, N - 1)
    end;
wait_until(_Fun, 0) ->
    ct:fail(wait_until_timeout).

ensure_dist() ->
    case node() of
        nonode@nohost ->
            Name = list_to_atom(
                "chappe_mrf_sup_" ++
                    integer_to_list(erlang:unique_integer([positive]))
            ),
            case net_kernel:start([Name, shortnames]) of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok
            end;
        _ ->
            ok
    end.
