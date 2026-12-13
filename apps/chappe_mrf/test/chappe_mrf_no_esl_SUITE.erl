%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% Verifies that chappe_mrf boots and runs native IVR endpoints, native
%% conference PIN gates, and native chappe_mix rooms with chappe_esl
%% completely absent from the code path.
-module(chappe_mrf_no_esl_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(F, chappe_mrf_fake).

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    boots_without_esl/1,
    native_ivr_without_esl/1,
    native_pin_gate_accept_and_reject/1,
    fs_requests_refused_cleanly/1
]).

all() ->
    [
        boots_without_esl,
        native_ivr_without_esl,
        native_pin_gate_accept_and_reject,
        fs_requests_refused_cleanly
    ].

init_per_suite(Config) ->
    _ = application:stop(chappe_mrf),
    _ = application:stop(chappe_esl),
    _ = application:unload(chappe_esl),
    EslDirs = [
        D
     || D <- code:get_path(),
        string:find(D, "chappe_esl") =/= nomatch
    ],
    _ = [code:del_path(D) || D <- EslDirs],
    application:set_env(chappe_sip, engine_mod, chappe_sip_nif, [
        {persistent, true}
    ]),
    {ok, Started} = application:ensure_all_started(chappe_mrf),
    ?assertNot(lists:member(chappe_esl, Started)),
    [{esl_dirs, EslDirs} | Config].

end_per_suite(Config) ->
    _ = application:stop(chappe_mrf),
    _ = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    _ = [code:add_pathz(D) || D <- ?config(esl_dirs, Config)],
    ok.

init_per_testcase(_Case, Config) ->
    EP = ?F:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    ok = chappe_mrf:start(#{}),
    Rtpe = ?F:rtpe_start(self()),
    [{ep, EP}, {rtpe, Rtpe} | Config].

end_per_testcase(_Case, Config) ->
    _ = [chappe_mrf_conf:stop(C) || {_, C} <- chappe_mrf:conferences()],
    ?F:rtpe_stop(?config(rtpe, Config)),
    _ = chappe_sip:stop(),
    _ = chappe_sip_engine:reset_routes(),
    ok.

boots_without_esl(_Config) ->
    ?assertNot(
        lists:keymember(chappe_esl, 1, application:which_applications())
    ),
    ?assertMatch({error, _}, application:load(chappe_esl)),
    ?assert(lists:keymember(chappe_mrf, 1, application:which_applications())).

native_ivr_without_esl(Config) ->
    Test = self(),
    ok = chappe_sip:invite(fun(Req, Res) ->
        {ok, Ep, _B2b} = chappe_mrf:connect_caller(Req, Res, #{notify => Test}),
        Test ! {ep, Ep, self()},
        receive
            stop -> ok
        after 10000 -> ok
        end
    end),
    Ua = ?F:ua_call(?config(ep, Config), #{}),
    {Ep, Owner} =
        receive
            {ep, E, O} -> {E, O}
        after 5000 -> ct:fail(no_ep)
        end,
    receive
        {ua, Ua, {final, 200, _}} -> ok
    after 5000 -> ct:fail(no_200)
    end,
    ?assertEqual(native, maps:get(backend, chappe_mrf:info(Ep))),
    ok = chappe_mrf:play(Ep, {tone, #{freqs => [440], on_ms => 60}}),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

%% Native conference PIN gate using chappe_audio_ep (zero FreeSWITCH / ESL):
%% right PIN moves the caller into chappe_mix with no re-INVITE; wrong PIN
%% plays pin_fail_prompt and ends the call.
native_pin_gate_accept_and_reject(Config) ->
    Test = self(),
    {ok, Conf} = chappe_mrf:conference(<<"pin-no-esl">>, #{backend => native}),
    PinOpts = #{
        pin => <<"1234">>,
        pin_prompt => {tone, #{freqs => [440], on_ms => 2000}},
        pin_fail_prompt => {tone, #{freqs => [440], on_ms => 60}},
        pin_tries => 1,
        pin_timeout => 2000
    },
    ok = chappe_sip:invite(fun(Req, Res) ->
        Test ! {join_res, chappe_mrf_conf:join(Conf, {call, Req, Res}, PinOpts)}
    end),
    %% Correct PIN
    Ua1 = ?F:ua_call(?config(ep, Config), #{}),
    receive
        {ua, Ua1, {final, 200, _}} -> ok
    after 5000 -> ct:fail(no_200_ok_pin)
    end,
    timer:sleep(80),
    [
        begin
            ?F:ua_dtmf(Ua1, D),
            timer:sleep(30)
        end
     || D <- [<<"1">>, <<"2">>, <<"3">>, <<"4">>]
    ],
    {ok, Mid} =
        receive
            {join_res, R1} -> R1
        after 5000 -> ct:fail(no_join_ok)
        end,
    ?assertMatch([#{id := Mid}], chappe_mrf_conf:members(Conf)),
    receive
        {ua, Ua1, {reinvite, _}} -> ct:fail(unexpected_reinvite)
    after 100 -> ok
    end,
    ?F:ua_bye(Ua1),
    %% Wrong PIN
    Ua2 = ?F:ua_call(?config(ep, Config), #{}),
    receive
        {ua, Ua2, {final, 200, _}} -> ok
    after 5000 -> ct:fail(no_200_bad_pin)
    end,
    timer:sleep(80),
    [
        begin
            ?F:ua_dtmf(Ua2, D),
            timer:sleep(30)
        end
     || D <- [<<"9">>, <<"9">>, <<"9">>, <<"9">>]
    ],
    receive
        {join_res, {error, bad_pin}} -> ok
    after 5000 -> ct:fail(no_bad_pin)
    end,
    receive
        {ua, Ua2, {bye, _}} -> ok
    after 5000 -> ct:fail(no_bye_after_bad_pin)
    end.

fs_requests_refused_cleanly(_Config) ->
    ?assertEqual(
        {error, no_node}, chappe_mrf:create_endpoint(#{backend => fs})
    ),
    ?assertEqual({error, esl_not_started}, chappe_mrf:listen(?F:pick())).
