%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Bounded B2BUA reliable provisional (RFC 3262) relay queue tests:
%% ordered multi-1xx relay, overflow rejection with bounded metric and event,
%% 64*T1 PRACK timeout, final-response / CANCEL / owner-death / UAC-crash
%% cleanup, and option validation.
-module(chappe_sip_b2b_prack_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("chappe_sip.hrl").

-define(UA, chappe_sip_test_ua).

-export([all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    ordered_sequential_reliable_relay/1,
    overflow_rejects_and_bounds_queue/1,
    prack_timeout_rejects_with_504/1,
    final_response_discards_queued_provisionals/1,
    cancel_clears_queued_provisionals/1,
    owner_death_cancels_and_clears_queue/1,
    uac_child_crash_cleans_up_and_bad_opts/1
]).

all() ->
    [
        ordered_sequential_reliable_relay,
        overflow_rejects_and_bounds_queue,
        prack_timeout_rejects_with_504,
        final_response_discards_queued_provisionals,
        cancel_clears_queued_provisionals,
        owner_death_cancels_and_clears_queue,
        uac_child_crash_cleans_up_and_bad_opts
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(chappe_sip),
    Config.

end_per_suite(_Config) ->
    _ = chappe_sip:stop(),
    ok.

end_per_testcase(_Case, _Config) ->
    safe_unregister(),
    ok = chappe_sip:stop(),
    ok.

%% Normal accept path: B sends three sequential reliable 1xx responses
%% (RSeq 10, 11, 12) while A PRACKs each in order. A observes strictly
%% monotonic RSeq values matching the FIFO order, then 200 OK and BYE.
%% req: B2B-07 R3262-019 R3262-020 R3262-022
ordered_sequential_reliable_relay(_Config) ->
    {EP, CP} = setup(#{max_reliable_provisionals => 4}),
    Parent = self(),
    BRefPid = spawn_link(fun() ->
        receive
            {b_pid, P} -> Parent ! {b_pid, P}
        end
    end),
    ?UA:peer(CP, fun(Sock) ->
        BRefPid ! {b_pid, self()},
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 183, <<"One">>, 10, <<>>),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"Two">>, 11, <<>>),
        send_rel_and_await_prack(
            Sock, Src, Inv, Tag, 183, <<"Three">>, 12, ?UA:sdp(<<"early">>)
        ),
        receive
            send_200 -> ok
        after 5000 -> ct:fail(no_send_200)
        end,
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                200,
                <<"OK">>,
                Tag,
                [contact(Sock)],
                ?UA:sdp(<<"callee">>)
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        {Bye, BSrc} = ?UA:recv_req(Sock, <<"BYE">>),
        ?UA:send(Sock, BSrc, ?UA:resp(Bye, 200, <<"OK">>, <<>>, [], <<>>))
    end),
    BPid = got(b_pid),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        R1 = recv_next_rel_1xx(Sock, 0),
        Seq1 = rseq_int(R1),
        ?UA:send(Sock, EP, prack(Sock, Inv, R1, 2)),
        R2 = recv_next_rel_1xx(Sock, Seq1),
        Seq2 = rseq_int(R2),
        ?UA:send(Sock, EP, prack(Sock, Inv, R2, 3)),
        R3 = recv_next_rel_1xx(Sock, Seq2),
        Seq3 = rseq_int(R3),
        ?UA:send(Sock, EP, prack(Sock, Inv, R3, 4)),
        BPid ! send_200,
        R200 = recv_invite_2xx(Sock),
        D = ?UA:dialog_from_2xx(Sock, Inv, R200),
        ?UA:ack(D, EP),
        {Bye, _} = ?UA:in_dialog(D#{cseq => 4}, <<"BYE">>, [], <<>>),
        ?UA:send(Sock, EP, Bye),
        tell({ordered, [{R1, Seq1}, {R2, Seq2}, {R3, Seq3}], R200})
    end),
    {[{R1, S1}, {R2, S2}, {R3, S3}], R200} = got2(ordered),
    ?assertEqual(S1 + 1, S2),
    ?assertEqual(S2 + 1, S3),
    ?assertEqual(183, ?UA:status(R1)),
    ?assertEqual(180, ?UA:status(R2)),
    ?assertEqual(183, ?UA:status(R3)),
    ?assertEqual(?UA:sdp(<<"early">>), ?UA:body(R3)),
    ?assertEqual(200, ?UA:status(R200)),
    ?assertEqual({done, a_bye}, got(relay_done)).

%% Overload / reject path: B sends valid sequential reliable 1xx responses
%% while A withholds PRACK. Once the queued count exceeds the per-call limit,
%% the B2BUA rejects A with 500, cancels B (stopping further PRACKs), emits
%% the bounded overflow event and metric, and keeps worker mailbox bounded.
%% req: B2B-07
overflow_rejects_and_bounds_queue(_Config) ->
    Limit = 3,
    Before = overflow_metric(<<"reliable_provisional">>),
    {EP, CP} = setup(#{
        max_reliable_provisionals => Limit,
        notify => self()
    }),
    ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        Sent = flood_rel_until_cancel(Sock, Src, Inv, Tag, 1, 20),
        tell({b_flood, Sent})
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        R1 = ?UA:recv_status(Sock, 183),
        %% Deliberately withhold PRACK; expect deterministic 500 rejection.
        Final = recv_final(Sock),
        tell({a_overflow, R1, Final})
    end),
    {R1, Final} = got2(a_overflow),
    ?assertNotEqual(undefined, ?UA:hdr(R1, <<"rseq">>)),
    ?assertEqual(500, ?UA:status(Final)),
    ?assertEqual({error, reliable_provisional_overflow}, got(b2b_result)),
    ?assertMatch(
        {b_provisional_overflow, #{queued := Limit, limit := Limit}},
        expect_b2b_event(b_provisional_overflow)
    ),
    {GotCancel, PrackCount} = got(b_flood),
    ?assertEqual(true, GotCancel),
    %% Exactly 1 in-flight + Limit queued PRACKed; the overflowing response
    %% is never acknowledged with PRACK.
    ?assertEqual(Limit + 1, PrackCount),
    After = overflow_metric(<<"reliable_provisional">>),
    ?assert(After >= Before + 1),
    Worker = got(worker_pid),
    case is_process_alive(Worker) of
        true ->
            {message_queue_len, QLen} = process_info(Worker, message_queue_len),
            ?assert(QLen < 10);
        false ->
            ok
    end,
    wait_zero_uacs().

%% RFC 3262 3: if A fails to PRACK a reliable 1xx within prack_timeout
%% (default 64*T1), the B2BUA cancels B, rejects A with 504, and cleans up.
%% req: R3262-018 B2B-07
prack_timeout_rejects_with_504(_Config) ->
    Before = overflow_metric(<<"prack_timeout">>),
    {EP, CP} = setup(#{
        max_reliable_provisionals => 4,
        prack_timeout => 400,
        notify => self()
    }),
    ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 183, <<"Prog">>, 1, <<>>),
        {Cancel, CSrc} = ?UA:recv_req(Sock, <<"CANCEL">>),
        ?UA:send(Sock, CSrc, ?UA:resp(Cancel, 200, <<"OK">>, <<>>, [], <<>>)),
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(Inv, 487, <<"Request Terminated">>, Tag, [], <<>>)
        ),
        tell({b_cancelled, true})
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        _R183 = ?UA:recv_status(Sock, 183),
        Final = recv_final(Sock),
        tell({a_timeout, Final})
    end),
    ?assertEqual(504, ?UA:status(got(a_timeout))),
    ?assertEqual(true, got(b_cancelled)),
    ?assertEqual({error, prack_timeout}, got(b2b_result)),
    ?assertMatch({b_prack_timeout, _}, expect_b2b_event(b_prack_timeout)),
    ?assert(overflow_metric(<<"prack_timeout">>) >= Before + 1),
    wait_zero_uacs().

%% When B sends reliable 183 (SDP) + queued reliable 180/183 and then 200 OK
%% before A PRACKs the first 183, A receives 200 OK immediately after PRACKing
%% the first 183 and never receives the stale queued provisionals.
%% req: B2B-07 R3262-026
final_response_discards_queued_provisionals(_Config) ->
    {EP, CP} = setup(#{max_reliable_provisionals => 4}),
    ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(
            Sock, Src, Inv, Tag, 183, <<"Early">>, 1, ?UA:sdp(<<"early">>)
        ),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"Q1">>, 2, <<>>),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"Q2">>, 3, <<>>),
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                200,
                <<"OK">>,
                Tag,
                [contact(Sock)],
                ?UA:sdp(<<"callee">>)
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        {Bye, BSrc} = ?UA:recv_req(Sock, <<"BYE">>),
        ?UA:send(Sock, BSrc, ?UA:resp(Bye, 200, <<"OK">>, <<>>, [], <<>>))
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        R183 = ?UA:recv_status(Sock, 183),
        %% Wait briefly so B's queued 180s and 200 arrive at the B2BUA first.
        timer:sleep(350),
        ?UA:send(Sock, EP, prack(Sock, Inv, R183, 2)),
        {Extra1xx, R200} = recv_until_invite_2xx(Sock, rseq_int(R183), []),
        D = ?UA:dialog_from_2xx(Sock, Inv, R200),
        ?UA:ack(D, EP),
        {Bye, _} = ?UA:in_dialog(D#{cseq => 2}, <<"BYE">>, [], <<>>),
        ?UA:send(Sock, EP, Bye),
        tell({final_clean, Extra1xx, R200})
    end),
    {Extra1xx, R200} = got2(final_clean),
    ?assertEqual([], Extra1xx),
    ?assertEqual(200, ?UA:status(R200)),
    ?assertEqual({done, a_bye}, got(relay_done)).

%% CANCEL from A while reliable provisionals are queued cancels B, releases
%% the queue, and answers 487.
%% req: B2B-07
cancel_clears_queued_provisionals(_Config) ->
    {EP, CP} = setup(#{max_reliable_provisionals => 4}),
    ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 183, <<"P1">>, 1, <<>>),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"P2">>, 2, <<>>),
        {Cancel, CSrc} = ?UA:recv_req(Sock, <<"CANCEL">>),
        ?UA:send(Sock, CSrc, ?UA:resp(Cancel, 200, <<"OK">>, <<>>, [], <<>>)),
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(Inv, 487, <<"Request Terminated">>, Tag, [], <<>>)
        ),
        tell({b_cancel_ok, true})
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        _R183 = ?UA:recv_status(Sock, 183),
        timer:sleep(250),
        ?UA:send(Sock, EP, cancel_msg(Inv)),
        Final = recv_final_invite(Sock),
        tell({a_cancel, Final})
    end),
    ?assertEqual(487, ?UA:status(got(a_cancel))),
    ?assertEqual(true, got(b_cancel_ok)),
    ?assertEqual({error, cancelled}, got(b2b_result)),
    wait_zero_uacs().

%% Owner death while reliable provisionals are queued cancels B, answers A
%% with 487, and releases queued state and UAC children.
%% req: B2B-07
owner_death_cancels_and_clears_queue(_Config) ->
    Owner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {EP, CP} = setup(#{max_reliable_provisionals => 4, owner => Owner}),
    ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 183, <<"P1">>, 1, <<>>),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"P2">>, 2, <<>>),
        tell({b_queued, true}),
        {Cancel, CSrc} = ?UA:recv_req(Sock, <<"CANCEL">>),
        ?UA:send(Sock, CSrc, ?UA:resp(Cancel, 200, <<"OK">>, <<>>, [], <<>>)),
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(Inv, 487, <<"Request Terminated">>, Tag, [], <<>>)
        ),
        tell({b_owner_cancel, true})
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP, <<"Supported">>),
        ?UA:send(Sock, EP, Inv),
        _R183 = ?UA:recv_status(Sock, 183),
        Final = recv_final(Sock),
        tell({a_owner_final, Final})
    end),
    ?assertEqual(true, got(b_queued)),
    exit(Owner, kill),
    ?assertEqual(487, ?UA:status(got(a_owner_final))),
    ?assertEqual(true, got(b_owner_cancel)),
    ?assertEqual({error, owner_down}, got(b2b_result)),
    wait_zero_uacs().

%% Invalid option values are rejected at the edge with badarg; killing the
%% B-side UAC child while reliable provisionals are queued fails promptly
%% without waiting for Timer C.
%% req: B2B-07
uac_child_crash_cleans_up_and_bad_opts(_Config) ->
    %% 1. Bad options fail cleanly at the edge.
    {EP1, _CP1} = setup(#{max_reliable_provisionals => 0}),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP1, <<"Supported">>),
        ?UA:send(Sock, EP1, Inv),
        tell({bad_opt_final, recv_final(Sock)})
    end),
    ?assertEqual(500, ?UA:status(got(bad_opt_final))),
    ?assertEqual({error, badarg}, got(b2b_result)),
    safe_unregister(),
    ok = chappe_sip:stop(),

    %% 2. UAC child crash while queued cleans up immediately.
    {EP2, CP2} = setup(#{
        max_reliable_provisionals => 4,
        timer_c => 60000,
        prack_timeout => 60000
    }),
    ?UA:peer(CP2, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = ?UA:tag(),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 183, <<"P1">>, 1, <<>>),
        send_rel_and_await_prack(Sock, Src, Inv, Tag, 180, <<"P2">>, 2, <<>>),
        tell({b_ready_kill, true}),
        timer:sleep(infinity)
    end),
    ?UA:peer(0, fun(Sock) ->
        Inv = invite_100rel(Sock, EP2, <<"Supported">>),
        ?UA:send(Sock, EP2, Inv),
        _R183 = ?UA:recv_status(Sock, 183),
        Final = recv_final(Sock),
        tell({a_crash_final, Final})
    end),
    ?assertEqual(true, got(b_ready_kill)),
    [{_, UacPid, _, _}] = supervisor:which_children(chappe_sip_uac_sup),
    exit(UacPid, kill),
    ?assertEqual(500, ?UA:status(got(a_crash_final))),
    ?assertMatch({error, {uac_down, killed}}, got(b2b_result)),
    wait_zero_uacs().

%% ---- helpers ----

setup(Opts) ->
    EP = ?UA:pick(),
    CP = ?UA:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    Test = self(),
    register(b2b_prack_test, Test),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Test ! {worker_pid, self()},
        case chappe_sip:create_b2bua(Req, Res, Callee, Opts) of
            {ok, Legs} ->
                Test ! {relay_done, chappe_sip_b2b:relay(Legs)};
            Err ->
                Test ! {b2b_result, Err}
        end
    end),
    {EP, CP}.

tell(Msg) ->
    b2b_prack_test ! Msg.

safe_unregister() ->
    try
        unregister(b2b_prack_test)
    catch
        error:badarg -> ok
    end.

got(Tag) ->
    receive
        {Tag, V} -> V
    after 10000 -> ct:fail({missing, Tag})
    end.

got2(Tag) ->
    receive
        {Tag, V, W} -> {V, W}
    after 10000 -> ct:fail({missing, Tag})
    end.

expect_b2b_event(Tag) ->
    receive
        {chappe_sip_b2b, _Ref, {Tag, _} = Ev} -> Ev;
        {chappe_sip_b2b, _Ref, _Other} -> expect_b2b_event(Tag)
    after 5000 ->
        ct:fail({missing_b2b_event, Tag})
    end.

overflow_metric(Reason) ->
    try
        instrument_metric:get_counter_vec(chappe_sip_b2b_overflow, [Reason])
    catch
        _:_ -> 0
    end.

contact(Sock) ->
    P = integer_to_binary(?UA:lport(Sock)),
    {<<"Contact">>, <<"<sip:b@127.0.0.1:", P/binary, ">">>}.

invite_100rel(Sock, EP, Hdr) ->
    ?UA:invite(Sock, EP, #{
        call_id => ?UA:callid(),
        from_tag => ?UA:tag(),
        headers => [{Hdr, <<"100rel">>}]
    }).

send_rel_and_await_prack(Sock, Src, Inv, Tag, Status, Reason, RSeq, Body) ->
    ?UA:send(
        Sock,
        Src,
        ?UA:resp(
            Inv,
            Status,
            Reason,
            Tag,
            [
                contact(Sock),
                {<<"Require">>, <<"100rel">>},
                {<<"RSeq">>, integer_to_binary(RSeq)}
            ],
            Body
        )
    ),
    {Pr, PSrc} = ?UA:recv_req(Sock, <<"PRACK">>),
    ?UA:send(Sock, PSrc, ?UA:resp(Pr, 200, <<"OK">>, <<>>, [], <<>>)).

flood_rel_until_cancel(_Sock, _Src, _Inv, _Tag, RSeq, Max) when RSeq > Max ->
    {false, RSeq - 1};
flood_rel_until_cancel(Sock, Src, Inv, Tag, RSeq, Max) ->
    ?UA:send(
        Sock,
        Src,
        ?UA:resp(
            Inv,
            183,
            <<"Prog">>,
            Tag,
            [
                contact(Sock),
                {<<"Require">>, <<"100rel">>},
                {<<"RSeq">>, integer_to_binary(RSeq)}
            ],
            <<>>
        )
    ),
    case recv_prack_or_cancel(Sock, Inv, Src, Tag, 2000) of
        prack ->
            flood_rel_until_cancel(Sock, Src, Inv, Tag, RSeq + 1, Max);
        cancel ->
            {true, RSeq - 1};
        timeout ->
            {false, RSeq - 1}
    end.

recv_prack_or_cancel(Sock, Inv, InvSrc, Tag, Timeout) ->
    receive
        {udp, Sock, _Ip, Port, Bin} ->
            case Bin of
                <<"PRACK ", _/binary>> ->
                    ?UA:send(
                        Sock,
                        Port,
                        ?UA:resp(Bin, 200, <<"OK">>, <<>>, [], <<>>)
                    ),
                    prack;
                <<"CANCEL ", _/binary>> ->
                    ?UA:send(
                        Sock,
                        Port,
                        ?UA:resp(Bin, 200, <<"OK">>, <<>>, [], <<>>)
                    ),
                    ?UA:send(
                        Sock,
                        InvSrc,
                        ?UA:resp(
                            Inv, 487, <<"Request Terminated">>, Tag, [], <<>>
                        )
                    ),
                    cancel;
                _ ->
                    recv_prack_or_cancel(Sock, Inv, InvSrc, Tag, Timeout)
            end
    after Timeout ->
        timeout
    end.

prack(Sock, InvBin, R1xx, CSeqNum) ->
    P = integer_to_binary(?UA:lport(Sock)),
    {ok, I} = chappe_sip_msg:parse(InvBin),
    {ok, R} = chappe_sip_msg:parse(R1xx),
    RSeq = chappe_sip_msg:get(<<"rseq">>, R),
    iolist_to_binary([
        <<"PRACK sip:app@127.0.0.1 SIP/2.0\r\n">>,
        <<"Via: SIP/2.0/UDP 127.0.0.1:">>,
        P,
        <<";rport;branch=">>,
        ?UA:branch(),
        <<"\r\n">>,
        <<"Max-Forwards: 70\r\n">>,
        <<"From: ">>,
        chappe_sip_msg:get(<<"from">>, I),
        <<"\r\n">>,
        <<"To: ">>,
        chappe_sip_msg:get(<<"to">>, R),
        <<"\r\n">>,
        <<"Call-ID: ">>,
        chappe_sip_msg:call_id(I),
        <<"\r\n">>,
        <<"CSeq: ">>,
        integer_to_binary(CSeqNum),
        <<" PRACK\r\n">>,
        <<"RAck: ">>,
        RSeq,
        <<" 1 INVITE\r\n">>,
        <<"Content-Length: 0\r\n\r\n">>
    ]).

cancel_msg(InvBin) ->
    {ok, I} = chappe_sip_msg:parse(InvBin),
    iolist_to_binary([
        <<"CANCEL ">>,
        chappe_sip_msg:uri(I),
        <<" SIP/2.0\r\n">>,
        <<"Via: ">>,
        chappe_sip_msg:get(<<"via">>, I),
        <<"\r\n">>,
        <<"Max-Forwards: 70\r\n">>,
        <<"From: ">>,
        chappe_sip_msg:get(<<"from">>, I),
        <<"\r\n">>,
        <<"To: ">>,
        chappe_sip_msg:get(<<"to">>, I),
        <<"\r\n">>,
        <<"Call-ID: ">>,
        chappe_sip_msg:call_id(I),
        <<"\r\n">>,
        <<"CSeq: 1 CANCEL\r\n">>,
        <<"Content-Length: 0\r\n\r\n">>
    ]).

rseq_int(Bin) ->
    binary_to_integer(?UA:hdr(Bin, <<"rseq">>)).

recv_next_rel_1xx(Sock, PrevSeq) ->
    Bin = ?UA:recv_any(Sock, 5000),
    St = ?UA:status(Bin),
    case St > 100 andalso St < 200 of
        true ->
            case ?UA:hdr(Bin, <<"rseq">>) of
                undefined ->
                    recv_next_rel_1xx(Sock, PrevSeq);
                Raw ->
                    Seq = binary_to_integer(Raw),
                    case Seq > PrevSeq of
                        true -> Bin;
                        false -> recv_next_rel_1xx(Sock, PrevSeq)
                    end
            end;
        false ->
            recv_next_rel_1xx(Sock, PrevSeq)
    end.

recv_invite_2xx(Sock) ->
    Bin = ?UA:recv_status(Sock, 200),
    case maps:get(method, ?UA:cseq(Bin)) of
        <<"INVITE">> -> Bin;
        _ -> recv_invite_2xx(Sock)
    end.

recv_until_invite_2xx(Sock, FirstRSeq, Acc) ->
    Bin = ?UA:recv_any(Sock, 5000),
    St = ?UA:status(Bin),
    case {St, maps:get(method, ?UA:cseq(Bin))} of
        {200, <<"INVITE">>} ->
            {lists:reverse(Acc), Bin};
        {S, <<"INVITE">>} when S > 100, S < 200 ->
            case ?UA:hdr(Bin, <<"rseq">>) of
                undefined ->
                    recv_until_invite_2xx(Sock, FirstRSeq, [S | Acc]);
                Raw ->
                    case binary_to_integer(Raw) > FirstRSeq of
                        true ->
                            recv_until_invite_2xx(Sock, FirstRSeq, [S | Acc]);
                        false ->
                            recv_until_invite_2xx(Sock, FirstRSeq, Acc)
                    end
            end;
        _ ->
            recv_until_invite_2xx(Sock, FirstRSeq, Acc)
    end.

recv_final(Sock) ->
    Bin = ?UA:recv_any(Sock, 5000),
    case ?UA:status(Bin) >= 200 of
        true -> Bin;
        false -> recv_final(Sock)
    end.

recv_final_invite(Sock) ->
    Bin = ?UA:recv_any(Sock, 5000),
    case
        ?UA:status(Bin) >= 200 andalso
            maps:get(method, ?UA:cseq(Bin)) =:= <<"INVITE">>
    of
        true -> Bin;
        false -> recv_final_invite(Sock)
    end.

wait_zero_uacs() ->
    wait_zero_uacs(40).

wait_zero_uacs(0) ->
    ?assertEqual([], supervisor:which_children(chappe_sip_uac_sup));
wait_zero_uacs(N) ->
    case supervisor:which_children(chappe_sip_uac_sup) of
        [] ->
            ok;
        _ ->
            timer:sleep(50),
            wait_zero_uacs(N - 1)
    end.
