%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Lifecycle tests proving zero process-dictionary state and zero surviving
%% hunt/registry entries across chappe_sip_request_worker, chappe_sip_proxy,
%% chappe_sip_b2b_hunt, and chappe_sip_subscriber on normal stop, exception,
%% owner death, and supervisor shutdown.
-module(chappe_sip_no_pdict_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-import(chappe_sip_core_peer, [
    open/0,
    port/1,
    send/3,
    recv/3,
    request/3,
    response/3,
    hdr/2,
    tag/0,
    call_id/0
]).

-export([
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    init_per_testcase/2,
    end_per_testcase/2
]).
-export([
    request_worker_and_proxy_use_no_pdict/1,
    b2b_hunt_reclaimed_on_all_exits/1,
    subscriber_reclaimed_on_all_exits/1
]).

all() ->
    [
        request_worker_and_proxy_use_no_pdict,
        b2b_hunt_reclaimed_on_all_exits,
        subscriber_reclaimed_on_all_exits
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_nif, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_sip),
    EP = chappe_sip_test_port:pick(),
    ok = chappe_sip:start(#{contact => <<"sip:127.0.0.1:", (bport(EP))/binary>>}),
    [{ep, EP} | Config].

end_per_suite(_Config) ->
    _ = chappe_sip:stop(),
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

init_per_testcase(_Case, Config) ->
    [{sock, open()} | Config].

end_per_testcase(_Case, Config) ->
    chappe_sip_core_peer:close(?config(sock, Config)),
    _ = chappe_sip_engine:reset_routes(),
    ok.

%% ---- cases ----

%% Request worker carries Res in chappe_sip_req, never in the process
%% dictionary; proxy marks final through Req even after middleware set_local.
request_worker_and_proxy_use_no_pdict(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    TestPid = self(),
    TargetSock = open(),
    try
        TP = bport(port(TargetSock)),
        ok = chappe_sip:handle(
            <<"OPTIONS">>,
            fun(Req0, Res) ->
                Dict = element(2, process_info(self(), dictionary)),
                TestPid ! {worker_dict, Dict},
                Req1 = chappe_sip_req:set_local(tag, checked, Req0),
                _ = chappe_sip:proxy_request(
                    Req1, [<<"sip:dst@127.0.0.1:", TP/binary>>], #{}
                ),
                TestPid ! {res_finished, chappe_sip_res:finished(Res)},
                ok
            end,
            #{proxy => true}
        ),
        Req = request(
            <<"OPTIONS">>, <<"sip:x@127.0.0.1:", (bport(EP))/binary>>, #{
                port => port(Sock), call_id => call_id()
            }
        ),
        send(Sock, EP, Req),
        {Fwd, FromPort} = recv(TargetSock, {method, <<"OPTIONS">>}, 3000),
        send(TargetSock, FromPort, response(Fwd, 200, #{to_tag => tag()})),
        {R200, _} = recv(Sock, {status, 200}, 3000),
        ?assertEqual(200, chappe_sip_core_peer:status(R200)),
        receive
            {worker_dict, Dict} ->
                ?assertEqual(
                    false, lists:keyfind(chappe_sip_current_res, 1, Dict)
                )
        after 2000 -> ct:fail(no_worker_dict)
        end,
        receive
            {res_finished, true} -> ok
        after 2000 -> ct:fail(res_not_marked_final)
        end
    after
        chappe_sip_core_peer:close(TargetSock)
    end,
    ok.

%% chappe_sip_b2b_hunt holds hunt state outside the process dictionary and
%% reclaims entries on normal erase, request-worker exception, abrupt worker
%% death (kill), and supervisor restart.
b2b_hunt_reclaimed_on_all_exits(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    ?assertEqual(0, chappe_sip_b2b_hunt:count()),
    %% 1. Normal put/get/erase
    ok = chappe_sip_b2b_hunt:put(1001, #{atag => <<"t1">>}),
    ?assertEqual(#{atag => <<"t1">>}, chappe_sip_b2b_hunt:get(1001)),
    ?assertEqual(1, chappe_sip_b2b_hunt:count()),
    ok = chappe_sip_b2b_hunt:erase(1001),
    ?assertEqual(#{}, chappe_sip_b2b_hunt:get(1001)),
    ?assertEqual(0, chappe_sip_b2b_hunt:count()),
    %% 2. Abrupt worker kill (owner death) reclaims via monitor
    Parent = self(),
    Worker = spawn(fun() ->
        ok = chappe_sip_b2b_hunt:put(1002, #{atag => <<"t2">>}),
        Parent ! stored,
        receive
            never -> ok
        end
    end),
    receive
        stored -> ok
    after 2000 -> ct:fail(not_stored)
    end,
    ?assertEqual(#{atag => <<"t2">>}, chappe_sip_b2b_hunt:get(1002)),
    exit(Worker, kill),
    wait_until(fun() -> chappe_sip_b2b_hunt:count() =:= 0 end),
    ?assertEqual(#{}, chappe_sip_b2b_hunt:get(1002)),
    %% 3. Request worker exception clears hunt entry in after block
    ok = chappe_sip:handle(<<"OPTIONS">>, fun(Req, _Res) ->
        TxnH = chappe_sip_req:txn(Req),
        ok = chappe_sip_b2b_hunt:put(TxnH, #{atag => <<"boom">>}),
        error(handler_boom)
    end),
    Req = request(<<"OPTIONS">>, <<"sip:x@127.0.0.1:", (bport(EP))/binary>>, #{
        port => port(Sock), call_id => call_id()
    }),
    send(Sock, EP, Req),
    {R500, _} = recv(Sock, {status, 500}, 3000),
    ?assertEqual(500, chappe_sip_core_peer:status(R500)),
    wait_until(fun() -> chappe_sip_b2b_hunt:count() =:= 0 end),
    %% 4. Supervisor restart clears table cleanly
    ok = chappe_sip_b2b_hunt:put(1003, #{atag => <<"t3">>}),
    ?assertEqual(1, chappe_sip_b2b_hunt:count()),
    ok = supervisor:terminate_child(chappe_sip_b2b_sup, chappe_sip_b2b_hunt),
    {ok, _} = supervisor:restart_child(chappe_sip_b2b_sup, chappe_sip_b2b_hunt),
    ?assertEqual(0, chappe_sip_b2b_hunt:count()),
    ok.

%% chappe_sip_subscriber keeps registry keys in FSM state (zero pdict entries)
%% and removes all rows from chappe_sip_subscribers on normal stop, owner
%% death, exception, and supervisor shutdown.
subscriber_reclaimed_on_all_exits(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    Uri = <<"sip:sub@127.0.0.1:", (bport(port(Sock)))/binary>>,
    %% 1. Normal stop (unsubscribe) + verify zero pdict key
    {ok, Sub1} = chappe_sip_subscriber:start(Uri, <<"presence">>, #{}),
    {S1, _} = recv(Sock, {method, <<"SUBSCRIBE">>}, 3000),
    Dict1 = element(2, process_info(Sub1, dictionary)),
    ?assertEqual(
        false, lists:keyfind({chappe_sip_subscriber, keys}, 1, Dict1)
    ),
    send(Sock, EP, sub_200(S1, <<"rt1">>, 300)),
    send(Sock, EP, sub_notify(Sock, S1, <<"rt1">>, <<"active;expires=300">>)),
    {_, _} = recv(Sock, {status, 200, <<"NOTIFY">>}, 3000),
    ?assert(length(sub_rows(Sub1)) >= 2),
    M1 = monitor(process, Sub1),
    ok = chappe_sip_subscriber:unsubscribe(Sub1),
    {S1Unsub, _} = recv(Sock, {method, <<"SUBSCRIBE">>}, 3000),
    send(Sock, EP, sub_200(S1Unsub, <<"rt1">>, 0)),
    send(
        Sock,
        EP,
        sub_notify(Sock, S1Unsub, <<"rt1">>, <<"terminated;reason=timeout">>)
    ),
    {_, _} = recv(Sock, {status, 200, <<"NOTIFY">>}, 3000),
    receive
        {'DOWN', M1, process, Sub1, normal} -> ok
    after 3000 -> ct:fail(sub1_did_not_stop)
    end,
    ?assertEqual([], sub_rows(Sub1)),
    %% 2. Owner death
    Owner2 = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {ok, Sub2} = chappe_sip_subscriber:start(Uri, <<"presence">>, #{
        owner => Owner2
    }),
    {S2, _} = recv(Sock, {method, <<"SUBSCRIBE">>}, 3000),
    send(Sock, EP, sub_200(S2, <<"rt2">>, 300)),
    ?assertNotEqual([], sub_rows(Sub2)),
    M2 = monitor(process, Sub2),
    exit(Owner2, kill),
    receive
        {'DOWN', M2, process, Sub2, normal} -> ok
    after 3000 -> ct:fail(sub2_did_not_stop_on_owner_death)
    end,
    ?assertEqual([], sub_rows(Sub2)),
    %% 3. Supervisor shutdown (terminate_child) runs terminate/3 cleanly
    {ok, Sub3} = chappe_sip_subscriber:start(Uri, <<"presence">>, #{}),
    {S3, _} = recv(Sock, {method, <<"SUBSCRIBE">>}, 3000),
    send(Sock, EP, sub_200(S3, <<"rt3">>, 300)),
    ?assertNotEqual([], sub_rows(Sub3)),
    M3 = monitor(process, Sub3),
    ok = supervisor:terminate_child(chappe_sip_subscriber_sup, Sub3),
    receive
        {'DOWN', M3, process, Sub3, shutdown} -> ok
    after 3000 -> ct:fail(sub3_did_not_shutdown)
    end,
    ?assertEqual([], sub_rows(Sub3)),
    %% 4. Exception inside subscriber runs terminate/3 cleanly
    {ok, Sub4} = chappe_sip_subscriber:start(Uri, <<"presence">>, #{}),
    {S4, _} = recv(Sock, {method, <<"SUBSCRIBE">>}, 3000),
    send(Sock, EP, sub_200(S4, <<"rt4">>, 300)),
    ?assertNotEqual([], sub_rows(Sub4)),
    M4 = monitor(process, Sub4),
    sys:replace_state(Sub4, fun({St, D}) -> {St, maps:remove(event, D)} end),
    %% Next call needing event crashes in handle_event -> terminate/3 runs
    try
        gen_statem:call(Sub4, {notify, bad_req, bad_res})
    catch
        exit:_ -> ok
    end,
    receive
        {'DOWN', M4, process, Sub4, _} -> ok
    after 3000 -> ct:fail(sub4_did_not_crash)
    end,
    ?assertEqual([], sub_rows(Sub4)),
    ok.

%% ---- helpers ----

sub_rows(Pid) ->
    ets:match_object(chappe_sip_subscribers, {'_', Pid}).

sub_200(Sub, ToTag, Expires) ->
    response(Sub, 200, #{
        to_tag => ToTag,
        headers => [{<<"Expires">>, integer_to_binary(Expires)}]
    }).

sub_notify(Sock, Sub, RemoteTag, SubState) ->
    LP = bport(port(Sock)),
    From = hdr(<<"to">>, Sub),
    To = hdr(<<"from">>, Sub),
    CallId = hdr(<<"call-id">>, Sub),
    Contact = chappe_sip_hdr:name_addr_uri(hdr(<<"contact">>, Sub)),
    FromWithTag =
        case binary:match(From, <<";tag=">>) of
            nomatch -> <<From/binary, ";tag=", RemoteTag/binary>>;
            _ -> From
        end,
    request(<<"NOTIFY">>, Contact, #{
        port => port(Sock),
        call_id => CallId,
        from => FromWithTag,
        from_tag => none,
        to => To,
        contact => <<"<sip:pa@127.0.0.1:", LP/binary, ">">>,
        headers => [
            {<<"Event">>, <<"presence">>},
            {<<"Subscription-State">>, SubState}
        ]
    }).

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

bport(P) ->
    integer_to_binary(P).
