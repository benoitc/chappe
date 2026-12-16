%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Supervision, owner-death abort, crash isolation, cross-node ownership, and
%% concurrency-bound tests for chappe_sip_job_sup (ACK forwarders, B2BUA
%% helpers, and dialog cleanup jobs).
-module(chappe_sip_job_sup_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    end_per_testcase/2
]).
-export([
    owner_death_aborts_owner_bound_job/1,
    job_crash_isolated_and_early_update_recovers/1,
    remote_node_owner_aborts_job/1,
    flood_and_bound_ack_and_jobs/1
]).
%% fake forwarder callback for forward_ack/3 flood test
-export([forward_indialog_ack/2]).

all() ->
    [
        owner_death_aborts_owner_bound_job,
        job_crash_isolated_and_early_update_recovers,
        remote_node_owner_aborts_job,
        flood_and_bound_ack_and_jobs
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_engine_fake, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_sip),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

end_per_testcase(_Case, _Config) ->
    application:unset_env(chappe_sip, max_ack_workers),
    application:unset_env(chappe_sip, max_sip_jobs),
    persistent_term:erase({?MODULE, ack_gate}),
    ok.

%% ---- cases ----

%% An owner-bound job aborts immediately when its owner dies and reclaims its
%% supervisor slot.
owner_death_aborts_owner_bound_job(_Config) ->
    Owner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Parent = self(),
    {ok, Job} = chappe_sip_job_sup:start_job(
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
        after 2000 -> ct:fail(inner_did_not_start)
        end,
    JobMon = monitor(process, Job),
    InnerMon = monitor(process, Inner),
    ?assert(chappe_sip_job_sup:active() >= 1),
    exit(Owner, kill),
    receive
        {'DOWN', JobMon, process, Job, normal} -> ok
    after 2000 -> ct:fail(job_did_not_stop_on_owner_death)
    end,
    receive
        {'DOWN', InnerMon, process, Inner, killed} -> ok
    after 2000 -> ct:fail(inner_worker_not_killed)
    end,
    wait_active(0),
    ok.

%% A crashing temporary job is not restarted, does not affect the supervisor,
%% and chappe_sip_b2b_early:down/3 clears early_up on helper death.
job_crash_isolated_and_early_update_recovers(_Config) ->
    SupPid0 = whereis(chappe_sip_job_sup),
    {ok, Job} = chappe_sip_job_sup:start_job(
        fun() -> exit(boom) end, #{owner => self()}
    ),
    Mon = monitor(process, Job),
    receive
        {'DOWN', Mon, process, Job, boom} -> ok
    after 2000 -> ct:fail(crash_not_observed)
    end,
    ?assertEqual(SupPid0, whereis(chappe_sip_job_sup)),
    wait_active(0),
    %% Verify chappe_sip_b2b_early:down/3 handles a crashed early-UPDATE worker
    %% without leaving early_up stuck.
    Ref = make_ref(),
    EMon = make_ref(),
    W0 = #{
        early_up => #{ref => Ref, a_txn => 999999, mon => EMon},
        media => chappe_sip_b2b_media:new(
            #{
                mode => passthrough,
                call_id => <<"c1">>,
                a_tag => <<"a1">>,
                ref => Ref
            },
            #{}
        ),
        b_sdp => <<>>
    },
    {matched, W1} = chappe_sip_b2b_early:down(EMon, boom, W0),
    ?assertEqual(undefined, maps:get(early_up, W1)),
    ?assertEqual({ignore, W1}, chappe_sip_b2b_early:down(make_ref(), boom, W1)),
    ok.

%% A remote owner on another Erlang node triggers clean abort of a supervised
%% job when the remote owner exits.
remote_node_owner_aborts_job(_Config) ->
    ok = chappe_sip_test_dist:ensure(),
    Paths = lists:append([["-pa", P] || P <- code:get_path()]),
    {ok, Peer, Node} = peer:start_link(#{
        name => peer:random_name(),
        args => Paths
    }),
    try
        RemoteOwner = erpc:call(Node, erlang, spawn, [
            fun() ->
                receive
                    stop -> ok
                end
            end
        ]),
        {ok, Job} = chappe_sip_job_sup:start_job(
            fun() ->
                receive
                    never -> ok
                end
            end,
            #{owner => RemoteOwner}
        ),
        Mon = monitor(process, Job),
        true = erpc:call(Node, erlang, exit, [RemoteOwner, kill]),
        receive
            {'DOWN', Mon, process, Job, normal} -> ok
        after 3000 -> ct:fail(job_did_not_stop_on_remote_owner_death)
        end,
        wait_active(0)
    after
        peer:stop(Peer)
    end,
    ok.

%% Concurrency caps reject excess ACK forwarders and jobs with
%% {error, overloaded} and reclaim slots once running jobs finish.
flood_and_bound_ack_and_jobs(_Config) ->
    application:set_env(chappe_sip, max_ack_workers, 3),
    application:set_env(chappe_sip, max_sip_jobs, 3),
    Gate = spawn(fun() -> gate_loop([]) end),
    persistent_term:put({?MODULE, ack_gate}, {Gate, self()}),
    %% Flood 20 proxy 2xx-ACK forwards via engine_backend:forward_ack/3
    [
        ok = chappe_sip_engine_backend:forward_ack(?MODULE, 0, <<"ACK">>)
     || _ <- lists:seq(1, 20)
    ],
    wait_count(ack_entered, 3),
    ?assertEqual(3, chappe_sip_job_sup:active()),
    ?assertEqual(
        {error, overloaded},
        chappe_sip_job_sup:start_ack(fun() -> ok end)
    ),
    ?assertEqual(
        {error, overloaded},
        chappe_sip_job_sup:start_job(fun() -> ok end)
    ),
    Gate ! release,
    wait_active(0),
    %% Reclaimed: new jobs succeed immediately.
    Parent = self(),
    {ok, _} = chappe_sip_job_sup:start_job(fun() -> Parent ! ran end),
    receive
        ran -> ok
    after 2000 -> ct:fail(job_did_not_run_after_reclaim)
    end,
    wait_active(0),
    ok.

forward_indialog_ack(_Raw, _Arrived) ->
    {Gate, TestPid} = persistent_term:get({?MODULE, ack_gate}),
    TestPid ! ack_entered,
    Ref = make_ref(),
    Gate ! {wait, self(), Ref},
    receive
        {go, Ref} -> ok
    after 5000 -> ok
    end.

%% ---- helpers ----

gate_loop(Waiters) ->
    receive
        {wait, Pid, Ref} ->
            gate_loop([{Pid, Ref} | Waiters]);
        release ->
            [Pid ! {go, Ref} || {Pid, Ref} <- Waiters],
            ok
    end.

wait_count(_Tag, 0) ->
    ok;
wait_count(Tag, N) ->
    receive
        Tag -> wait_count(Tag, N - 1)
    after 2000 -> ct:fail({missing_count, Tag, N})
    end.

wait_active(Expected) ->
    wait_active(Expected, 60).

wait_active(Expected, N) when N > 0 ->
    case chappe_sip_job_sup:active() of
        Expected ->
            ok;
        _ ->
            timer:sleep(25),
            wait_active(Expected, N - 1)
    end;
wait_active(Expected, 0) ->
    ct:fail({active_mismatch, Expected, chappe_sip_job_sup:active()}).
