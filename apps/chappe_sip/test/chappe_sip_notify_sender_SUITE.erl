%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Lifecycle, supervision, cross-node ownership, and queue-bound tests for
%% chappe_sip_notify_sender (used by chappe_sip_notifier and chappe_sip_focus).
-module(chappe_sip_notify_sender_SUITE).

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
    body/1,
    status/1,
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
    owner_death_stops_sender_and_reclaims/1,
    sender_crash_isolated_and_recovered/1,
    remote_node_owner_lifecycle/1,
    flood_and_bound_behavior/1
]).

all() ->
    [
        owner_death_stops_sender_and_reclaims,
        sender_crash_isolated_and_recovered,
        remote_node_owner_lifecycle,
        flood_and_bound_behavior
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_nif, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_sip),
    EP = chappe_sip_test_port:pick(),
    ok = chappe_sip:start(#{contact => <<"sip:127.0.0.1:", (bport(EP))/binary>>}),
    ok = chappe_sip_mwi:serve(#{summary => fun(_) -> #{waiting => false} end}),
    ok = chappe_sip_notifier:set_interval(chappe_sip_mwi_notifier, 0),
    [{ep, EP} | Config].

end_per_suite(_Config) ->
    _ = chappe_sip:stop(),
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

init_per_testcase(_Case, Config) ->
    Sock = open(),
    [{sock, Sock} | Config].

end_per_testcase(_Case, Config) ->
    _ = gen_udp:close(?config(sock, Config)),
    ok.

%% ---- cases ----

%% When the sender's owner dies while a NOTIFY is in flight and others are
%% queued, the supervised sender aborts its runner and terminates normally.
owner_death_stops_sender_and_reclaims(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    Dialog = make_sub_dialog(EP, Sock, <<"owner-death">>),
    Owner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {ok, Sender} = chappe_sip_notify_sender_sup:start_sender(
        Owner, Dialog, #{mode => ordered, max_queue => 4}
    ),
    ?assert(is_supervised(Sender)),
    ok = chappe_sip_notify_sender:send(Sender, spec(<<"msg-1">>)),
    {N1, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    ok = chappe_sip_notify_sender:send(Sender, spec(<<"msg-2">>)),
    ?assertMatch(
        #{in_flight := true, pending := 1},
        chappe_sip_notify_sender:stats(Sender)
    ),
    MRef = monitor(process, Sender),
    exit(Owner, kill),
    receive
        {'DOWN', MRef, process, Sender, normal} -> ok
    after 3000 -> ct:fail(sender_did_not_stop_on_owner_death)
    end,
    ?assertNot(is_supervised(Sender)),
    ?assertEqual(
        {error, gone}, chappe_sip_notify_sender:send(Sender, spec(<<"x">>))
    ),
    send(Sock, EP, response(N1, 200, #{})),
    destroy_quiet(Dialog),
    ok.

%% Killing a supervised sender does not take down chappe_sip_notifier or a
%% chappe_sip_focus owner; the temporary child is not respawned by the
%% supervisor, and the next state update starts a fresh supervised sender.
sender_crash_isolated_and_recovered(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    %% 1. chappe_sip_notifier (MWI)
    NotifPid0 = whereis(chappe_sip_mwi_notifier),
    ?assert(is_pid(NotifPid0)),
    Box = <<"sip:box-crash@127.0.0.1:", (bport(EP))/binary>>,
    send_subscribe(
        EP,
        Sock,
        Box,
        <<"message-summary">>,
        <<"application/simple-message-summary">>
    ),
    {Sub200, _} = recv(Sock, {status, 200}, 3000),
    ?assertEqual(200, status(Sub200)),
    {N1, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    send(Sock, EP, response(N1, 200, #{})),
    #{senders := Senders0} = chappe_sip_notifier:stats(chappe_sip_mwi_notifier),
    ?assertNotEqual([], Senders0),
    [S0 | _] = Senders0,
    ?assert(is_supervised(S0)),
    MRef = monitor(process, S0),
    exit(S0, kill),
    receive
        {'DOWN', MRef, process, S0, killed} -> ok
    after 3000 -> ct:fail(sender_did_not_die)
    end,
    ?assertEqual(NotifPid0, whereis(chappe_sip_mwi_notifier)),
    ?assertNot(is_supervised(S0)),
    ok = chappe_sip_mwi:update(Box, #{
        waiting => true, messages => #{voice => {2, 0}}
    }),
    {N2, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    send(Sock, EP, response(N2, 200, #{})),
    ?assertNotEqual(nomatch, binary:match(body(N2), <<"Voice-Message: 2/0">>)),
    #{senders := Senders1} = chappe_sip_notifier:stats(chappe_sip_mwi_notifier),
    ?assertNot(lists:member(S0, Senders1)),
    ?assert(lists:any(fun is_supervised/1, Senders1)),
    %% 2. chappe_sip_focus
    ok = chappe_sip_test_focus:install(),
    ConfUri = <<"sip:focus-crash@127.0.0.1:", (bport(EP))/binary>>,
    {ok, ConfPid} = chappe_sip_test_focus:start(ConfUri, #{min_interval => 0}),
    BeforeFocus = supervised_senders(),
    send_subscribe(
        EP,
        Sock,
        ConfUri,
        <<"conference">>,
        <<"application/conference-info+xml">>
    ),
    {F200, _} = recv(Sock, {status, 200}, 3000),
    ?assertEqual(200, status(F200)),
    {FN1, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    send(Sock, EP, response(FN1, 200, #{})),
    [FS0] = supervised_senders() -- BeforeFocus,
    FMRef = monitor(process, FS0),
    exit(FS0, kill),
    receive
        {'DOWN', FMRef, process, FS0, killed} -> ok
    after 3000 -> ct:fail(focus_sender_did_not_die)
    end,
    ?assert(is_process_alive(ConfPid)),
    %% Trigger a conference update via a participant INVITE -> focus recovers
    %% with a new supervised sender and sends a full conference-info document.
    PSock = open(),
    try
        Inv = invite(EP, PSock, ConfUri),
        send(PSock, EP, Inv),
        {Inv200, _} = recv(PSock, {status, 200}, 3000),
        ?assertEqual(200, status(Inv200)),
        {FN2, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
        send(Sock, EP, response(FN2, 200, #{})),
        ?assertNotEqual(nomatch, binary:match(body(FN2), <<"state=\"full\"">>)),
        ?assert(is_process_alive(ConfPid))
    after
        _ = gen_udp:close(PSock),
        _ = gen_server:stop(ConfPid)
    end,
    ok.

%% A process on a remote Erlang node can own a supervised sender on the SIP
%% node, call its API, and trigger clean termination when the remote owner
%% exits.
remote_node_owner_lifecycle(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    ok = chappe_sip_test_dist:ensure(),
    Paths = lists:append([["-pa", P] || P <- code:get_path()]),
    {ok, Peer, Node} = peer:start_link(#{
        name => peer:random_name(),
        args => Paths
    }),
    Dialog = make_sub_dialog(EP, Sock, <<"remote-owner">>),
    try
        RemoteOwner = erpc:call(Node, erlang, spawn, [
            fun() ->
                receive
                    stop -> ok
                end
            end
        ]),
        {ok, Sender} = chappe_sip_notify_sender_sup:start_sender(
            RemoteOwner, Dialog, #{mode => ordered, max_queue => 4}
        ),
        ?assertEqual(node(), node(Sender)),
        ?assert(is_supervised(Sender)),
        ok = erpc:call(
            Node, chappe_sip_notify_sender, send, [Sender, spec(<<"remote-1">>)]
        ),
        {N1, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
        ?assertEqual(<<"remote-1">>, body(N1)),
        send(Sock, EP, response(N1, 200, #{})),
        ?assertMatch(
            #{mode := ordered},
            erpc:call(Node, chappe_sip_notify_sender, stats, [Sender])
        ),
        MRef = monitor(process, Sender),
        true = erpc:call(Node, erlang, exit, [RemoteOwner, kill]),
        receive
            {'DOWN', MRef, process, Sender, normal} -> ok
        after 3000 -> ct:fail(sender_did_not_stop_on_remote_owner_death)
        end,
        ?assertNot(is_supervised(Sender))
    after
        destroy_quiet(Dialog),
        peer:stop(Peer)
    end,
    ok.

%% Ordered mode bounds the queue and rejects overflow with {error, overloaded};
%% full mode coalesces bursts to depth 1 while preserving the latest state.
flood_and_bound_behavior(Config) ->
    {EP, Sock} = {?config(ep, Config), ?config(sock, Config)},
    %% 1. ordered mode
    Dialog1 = make_sub_dialog(EP, Sock, <<"flood-ordered">>),
    ?assertMatch(
        {error, {bad_option, max_queue}},
        chappe_sip_notify_sender_sup:start_sender(
            self(), Dialog1, #{mode => ordered, max_queue => 0}
        )
    ),
    {ok, S1} = chappe_sip_notify_sender_sup:start_sender(
        self(), Dialog1, #{mode => ordered, max_queue => 3}
    ),
    ok = chappe_sip_notify_sender:send(S1, spec(<<"ord-0">>)),
    {N0, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    ?assertEqual(<<"ord-0">>, body(N0)),
    Results = [
        chappe_sip_notify_sender:send(
            S1, spec(<<"ord-", (integer_to_binary(I))/binary>>)
        )
     || I <- lists:seq(1, 20)
    ],
    ?assertEqual([ok, ok, ok], lists:sublist(Results, 3)),
    ?assertEqual(
        lists:duplicate(17, {error, overloaded}), lists:nthtail(3, Results)
    ),
    {message_queue_len, MQL1} = process_info(S1, message_queue_len),
    ?assert(MQL1 =< 2),
    ?assertMatch(
        #{pending := 3, overloaded := 17, in_flight := true},
        chappe_sip_notify_sender:stats(S1)
    ),
    send(Sock, EP, response(N0, 200, #{})),
    lists:foreach(
        fun(Expected) ->
            {N, _} = recv(
                Sock,
                fun(B) ->
                    hdr(<<"cseq">>, B) =/= undefined andalso
                        body(B) =:= Expected
                end,
                3000
            ),
            send(Sock, EP, response(N, 200, #{}))
        end,
        [<<"ord-1">>, <<"ord-2">>, <<"ord-3">>]
    ),
    wait_until(fun() ->
        match_idle(chappe_sip_notify_sender:stats(S1))
    end),
    chappe_sip_notify_sender:stop(S1),
    destroy_quiet(Dialog1),
    %% 2. full mode coalescing
    Dialog2 = make_sub_dialog(EP, Sock, <<"flood-full">>),
    {ok, S2} = chappe_sip_notify_sender_sup:start_sender(
        self(), Dialog2, #{mode => full}
    ),
    ok = chappe_sip_notify_sender:send(S2, spec(<<"full-0">>)),
    {F0, _} = recv(Sock, {method, <<"NOTIFY">>}, 3000),
    ?assertEqual(<<"full-0">>, body(F0)),
    FullRes = [
        chappe_sip_notify_sender:send(
            S2, spec(<<"full-", (integer_to_binary(I))/binary>>)
        )
     || I <- lists:seq(1, 25)
    ],
    ?assertEqual(lists:duplicate(25, ok), FullRes),
    ?assertMatch(
        #{pending := 1, coalesced := 24, in_flight := true},
        chappe_sip_notify_sender:stats(S2)
    ),
    send(Sock, EP, response(F0, 200, #{})),
    {FLast, _} = recv(
        Sock, fun(B) -> body(B) =:= <<"full-25">> end, 3000
    ),
    send(Sock, EP, response(FLast, 200, #{})),
    chappe_sip_notify_sender:stop(S2),
    destroy_quiet(Dialog2),
    ok.

%% ---- helpers ----

make_sub_dialog(EP, Sock, User) ->
    TestPid = self(),
    ok = chappe_sip:event_package(<<"test-sender">>, fun(Req, Res) ->
        case
            chappe_sip_dialog:create_uas(Req, Res, #{
                owner => TestPid,
                subscription => #{event => <<"test-sender">>, expires => 300}
            })
        of
            {ok, Dialog} -> TestPid ! {sub_dialog, Dialog};
            Err -> TestPid ! {sub_error, Err}
        end
    end),
    Uri = <<"sip:", User/binary, "@127.0.0.1:", (bport(EP))/binary>>,
    send_subscribe(EP, Sock, Uri, <<"test-sender">>, <<"text/plain">>),
    {R200, _} = recv(Sock, {status, 200}, 3000),
    ?assertEqual(200, status(R200)),
    receive
        {sub_dialog, D} -> D;
        {sub_error, E} -> ct:fail({sub_error, E})
    after 3000 -> ct:fail(no_sub_dialog)
    end.

send_subscribe(EP, Sock, Uri, Event, Accept) ->
    LP = bport(port(Sock)),
    Req = request(<<"SUBSCRIBE">>, Uri, #{
        port => port(Sock),
        from => <<"<sip:w@127.0.0.1:", LP/binary, ">">>,
        to => <<"<", Uri/binary, ">">>,
        call_id => call_id(),
        contact => <<"<sip:w@127.0.0.1:", LP/binary, ">">>,
        headers => [
            {<<"Event">>, Event},
            {<<"Accept">>, Accept},
            {<<"Expires">>, <<"300">>}
        ]
    }),
    send(Sock, EP, Req).

invite(_EP, Sock, Uri) ->
    LP = bport(port(Sock)),
    Sdp =
        <<
            "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
            "t=0 0\r\nm=audio 40000 RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n"
        >>,
    request(<<"INVITE">>, Uri, #{
        port => port(Sock),
        from => <<"<sip:p1@127.0.0.1:", LP/binary, ">">>,
        to => <<"<", Uri/binary, ">">>,
        call_id => call_id(),
        contact => <<"<sip:p1@127.0.0.1:", LP/binary, ">">>,
        content_type => <<"application/sdp">>,
        body => Sdp
    }).

spec(Body) ->
    #{state => active, content_type => <<"text/plain">>, body => Body}.

supervised_senders() ->
    [
        Pid
     || {_, Pid, _, _} <- supervisor:which_children(
            chappe_sip_notify_sender_sup
        ),
        is_pid(Pid)
    ].

is_supervised(Pid) ->
    lists:member(Pid, supervised_senders()).

match_idle(#{pending := 0, in_flight := false}) -> true;
match_idle(_) -> false.

wait_until(Fun) ->
    wait_until(Fun, 50).

wait_until(Fun, N) when N > 0 ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(50),
            wait_until(Fun, N - 1)
    end;
wait_until(_Fun, 0) ->
    ct:fail(wait_until_timeout).

bport(P) ->
    integer_to_binary(P).

destroy_quiet(Dialog) ->
    try chappe_sip_dialog:destroy(Dialog) of
        _ -> ok
    catch
        exit:_ -> ok
    end.
