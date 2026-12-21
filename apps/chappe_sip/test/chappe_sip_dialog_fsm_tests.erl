%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% The dialog fsm against a stand-in engine: orderings a live peer cannot
%% produce on demand.
-module(chappe_sip_dialog_fsm_tests).
-include_lib("eunit/include/eunit.hrl").
-include("../src/uac/chappe_sip_uac_fsm.hrl").

%% A BYE that reaches the dialog while it is still in setup (before the
%% leg is confirmed) is kept, then answered 200 once the dialog is up, and
%% the owner is told the dialog is gone (RFC 3261 12.2.2: it belongs to
%% the dialog).
bye_in_setup_test() ->
    Engine = mock_engine(self()),
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        call_id => <<"setup-bye">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        owner => self(),
        role => uas,
        opts => #{}
    }),
    Bye = <<
        "BYE sip:a@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsetup\r\n"
        "From: <sip:b@example.com>;tag=b\r\n"
        "To: <sip:a@example.com>;tag=a\r\n"
        "Call-ID: setup-bye\r\nCSeq: 2 BYE\r\nContent-Length: 0\r\n\r\n"
    >>,
    Fsm ! {chappe_sip_indialog, 1, 77, #{}, Bye},
    %% still in setup: nothing answered yet
    receive
        {engine_call, {txn, {dialog_respond, 77, _, _, _, _, _}}} ->
            ?assert(false)
    after 200 -> ok
    end,
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    receive
        {engine_call, {txn, {dialog_respond, 77, Status, _, _, _, _}}} ->
            ?assertEqual(200, Status)
    after 2000 -> ?assert(false)
    end,
    receive
        {chappe_sip_dialog, _, destroy, _} -> ok
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Engine, kill),
    flush().

%% The ACK of our 2xx, named by the INVITE's server transaction, can reach
%% the dialog before it leaves setup (the peer answers fast, the owner has
%% not yet waited for the leg). It is kept and handed to the owner once the
%% dialog is up, not dropped: a dropped ACK leaves the dialog waiting for
%% it, so a destroy hangs until Timer H.
ack_on_txn_in_setup_test() ->
    Engine = mock_engine(self()),
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        txn => 5,
        ack_wait => true,
        call_id => <<"setup-ack">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>;tag=b">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        owner => self(),
        role => uas,
        opts => #{}
    }),
    Ack = <<
        "ACK sip:a@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsetupack\r\n"
        "From: <sip:b@example.com>;tag=b\r\n"
        "To: <sip:a@example.com>;tag=a\r\n"
        "Call-ID: setup-ack\r\nCSeq: 1 ACK\r\nContent-Length: 0\r\n\r\n"
    >>,
    Fsm ! {chappe_sip_ack, 5, Ack},
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    receive
        {chappe_sip_dialog, _, ack, _, _} -> ok
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Fsm, kill),
    exit(Engine, kill),
    flush().

%% RFC 6141 5.4: a UAS that accepted a target refresh in a re-INVITE and
%% never received an ACK SHOULD NOT tear down the dialog when Timer H fires
%% if a new re-INVITE with a higher CSeq arrived; without a target change
%% Timer H still tears down the dialog.
%% req: R6141-04
rfc6141_ack_timeout_superseded_test() ->
    Engine = mock_engine(self()),
    Sdp =
        <<"v=0\r\no=- 1 1 IN IP4 10.0.0.1\r\ns=-\r\nc=IN IP4 10.0.0.1\r\nt=0 0\r\nm=audio 9000 RTP/AVP 0\r\n">>,
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        call_id => <<"r6141-ack">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>;tag=b">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        local_sdp => Sdp,
        owner => self(),
        role => uas,
        opts => #{}
    }),
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    %% 1. Re-INVITE CSeq 2 with a NEW Contact, answered 200, never ACKed
    ReInv2 = reinvite_raw(<<"r6141-ack">>, 2, <<"<sip:b2@10.0.0.2>">>, Sdp),
    Fsm ! {chappe_sip_indialog, 1, 20, #{method => <<"INVITE">>}, ReInv2},
    expect_dialog_respond(20, 200),
    %% 2. Higher-CSeq re-INVITE CSeq 3 arrives (same new contact)
    ReInv3 = reinvite_raw(<<"r6141-ack">>, 3, <<"<sip:b2@10.0.0.2>">>, Sdp),
    Fsm ! {chappe_sip_indialog, 1, 21, #{method => <<"INVITE">>}, ReInv3},
    expect_dialog_respond(21, 200),
    %% 3. Timer H for CSeq 2 fires: MUST NOT send BYE (superseded by CSeq 3)
    Fsm ! {chappe_sip_ack_timeout, 1},
    receive
        {engine_call, {txn, {send_request, _, <<"BYE", _/binary>>, _, _}}} ->
            ?assert(false)
    after 150 -> ok
    end,
    ?assert(is_process_alive(Fsm)),
    %% 4. Timer H for CSeq 3 (which did NOT change target) fires: MUST BYE
    Fsm ! {chappe_sip_ack_timeout, 1},
    receive
        {engine_call, {txn, {send_request, _, <<"BYE", _/binary>>, _, _}}} ->
            ok
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Fsm, kill),
    exit(Engine, kill),
    flush().

%% RFC 6141 3.8: CANCEL of a claimed in-dialog re-INVITE clears srv_invite
%% so a subsequent re-INVITE is not rejected with 500 Retry-After.
%% req: R6141-05
rfc6141_cancel_reinvite_clears_srv_invite_test() ->
    Engine = mock_engine(self()),
    Sdp =
        <<"v=0\r\no=- 1 1 IN IP4 10.0.0.1\r\ns=-\r\nc=IN IP4 10.0.0.1\r\nt=0 0\r\nm=audio 9000 RTP/AVP 0\r\n">>,
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        call_id => <<"r6141-can">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>;tag=b">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        local_sdp => Sdp,
        owner => self(),
        role => uas,
        opts => #{handled_events => [modify]}
    }),
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    ReInv2 = reinvite_raw(<<"r6141-can">>, 2, <<"<sip:b2@10.0.0.2>">>, Sdp),
    Fsm ! {chappe_sip_indialog, 1, 30, #{method => <<"INVITE">>}, ReInv2},
    receive
        {chappe_sip_dialog, _, modify, _, _Res1} -> ok
    after 2000 -> ?assert(false)
    end,
    %% CANCEL arrives for TxnH 30
    Fsm ! {chappe_sip_cancel, 30, undefined},
    %% Subsequent re-INVITE CSeq 3 is delivered (not 500 Retry-After)
    ReInv3 = reinvite_raw(<<"r6141-can">>, 3, <<"<sip:b3@10.0.0.3>">>, Sdp),
    Fsm ! {chappe_sip_indialog, 1, 31, #{method => <<"INVITE">>}, ReInv3},
    receive
        {chappe_sip_dialog, _, modify, _, _Res2} -> ok
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Fsm, kill),
    exit(Engine, kill),
    flush().

%% RFC 6141 4.6: in-dialog SUBSCRIBE refresh updates remote_target on 200 OK
%% and leaves it unchanged on 423 Interval Too Brief.
%% req: R6141-01
rfc6141_sub_refresh_updates_target_test() ->
    Engine = mock_engine(self()),
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        call_id => <<"r6141-sub">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>;tag=b">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        owner => self(),
        role => uas,
        opts => #{
            subscription => #{
                event => <<"presence">>,
                expires => 300,
                max => 600,
                min => 60
            }
        }
    }),
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    %% 1. Rejected refresh (Expires: 10 < 60 -> 423) MUST NOT change target
    SubBad = <<
        "SUBSCRIBE sip:a@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsub1\r\n"
        "From: <sip:b@example.com>;tag=b\r\n"
        "To: <sip:a@example.com>;tag=a\r\n"
        "Call-ID: r6141-sub\r\nCSeq: 2 SUBSCRIBE\r\n"
        "Event: presence\r\nExpires: 10\r\n"
        "Contact: <sip:bad@10.0.0.8>\r\n"
        "Content-Length: 0\r\n\r\n"
    >>,
    Fsm ! {chappe_sip_indialog, 1, 40, #{method => <<"SUBSCRIBE">>}, SubBad},
    expect_dialog_respond(40, 423),
    %% 2. Accepted refresh (Expires: 120 -> 200) MUST update remote_target
    SubOk = <<
        "SUBSCRIBE sip:a@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKsub2\r\n"
        "From: <sip:b@example.com>;tag=b\r\n"
        "To: <sip:a@example.com>;tag=a\r\n"
        "Call-ID: r6141-sub\r\nCSeq: 3 SUBSCRIBE\r\n"
        "Event: presence\r\nExpires: 120\r\n"
        "Contact: <sip:b-new@10.0.0.9>\r\n"
        "Content-Length: 0\r\n\r\n"
    >>,
    Fsm ! {chappe_sip_indialog, 1, 41, #{method => <<"SUBSCRIBE">>}, SubOk},
    expect_dialog_respond(41, 200),
    %% Verify outgoing NOTIFY targets sip:b-new@10.0.0.9
    _ = spawn(fun() ->
        gen_statem:call(Fsm, {notify, #{state => active}})
    end),
    receive
        {engine_call, {txn, {send_request, _, RawNotify, _, _}}} ->
            ?assertMatch(<<"NOTIFY sip:b-new@10.0.0.9 ", _/binary>>, RawNotify)
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Fsm, kill),
    exit(Engine, kill),
    flush().

%% RFC 6141 4.9: on an existing early dialog, an unreliable 1xx MUST NOT
%% refresh remote_target while a reliable 1xx MUST refresh it.
%% req: R6141-03
rfc6141_early_target_refresh_test() ->
    Engine = mock_engine(self()),
    {ok, Fsm} = chappe_sip_dialog_fsm:start_link(#{
        leg => 1,
        call_id => <<"r6141-early">>,
        local_addr => <<"<sip:a@example.com>;tag=a">>,
        remote_addr => <<"<sip:b@example.com>;tag=b">>,
        remote_target => <<"sip:b@example.com">>,
        local_tag => <<"a">>,
        owner => self(),
        role => uac,
        early_uac => self(),
        opts => #{status => 183}
    }),
    Fsm ! {chappe_sip_op, 1, ok},
    ?assertEqual({ok, 1}, gen_statem:call(Fsm, await_ready)),
    %% Unreliable 183 with new Contact MUST NOT change target
    {ok, UnrelMsg} = chappe_sip_msg:parse(<<
        "SIP/2.0 183 Session Progress\r\n"
        "Via: SIP/2.0/UDP 10.0.0.1;branch=z9hG4bKe1\r\n"
        "From: <sip:a@example.com>;tag=a\r\n"
        "To: <sip:b@example.com>;tag=b\r\n"
        "Call-ID: r6141-early\r\nCSeq: 1 INVITE\r\n"
        "Contact: <sip:unrel@10.0.0.8>\r\nContent-Length: 0\r\n\r\n"
    >>),
    %% Reliable 183 with new Contact MUST change target
    {ok, RelMsg} = chappe_sip_msg:parse(<<
        "SIP/2.0 183 Session Progress\r\n"
        "Via: SIP/2.0/UDP 10.0.0.1;branch=z9hG4bKe1\r\n"
        "From: <sip:a@example.com>;tag=a\r\n"
        "To: <sip:b@example.com>;tag=b\r\n"
        "Call-ID: r6141-early\r\nCSeq: 1 INVITE\r\n"
        "Require: 100rel\r\nRSeq: 2\r\n"
        "Contact: <sip:rel@10.0.0.9>\r\nContent-Length: 0\r\n\r\n"
    >>),
    %% Drive chappe_sip_uac_early:early_dialog/3 directly against the live
    %% early dialog fsm: unreliable 183 MUST NOT refresh remote_target, while
    %% reliable 183 MUST refresh it (RFC 6141 4.7 and 4.9).
    Dlg = chappe_sip_dialog:make(Fsm, 1),
    UacD = #data{
        method = <<"INVITE">>,
        early = #{<<"b">> => Dlg}
    },
    _ = chappe_sip_uac_early:early_dialog(183, UnrelMsg, UacD),
    _ = gen_statem:call(Fsm, call_id),
    _ = spawn(fun() ->
        gen_statem:call(Fsm, {request, #{method => <<"INFO">>}})
    end),
    receive
        {engine_call, {txn, {send_request, _, RawUnrelInfo, _, _}}} ->
            ?assertMatch(
                <<"INFO sip:b@example.com ", _/binary>>, RawUnrelInfo
            )
    after 2000 -> ?assert(false)
    end,
    Fsm !
        {chappe_sip_response, 999, #{status => 200}, <<
            "SIP/2.0 200 OK\r\n"
            "Via: SIP/2.0/UDP 10.0.0.1;branch=z9hG4bKi1\r\n"
            "From: <sip:a@example.com>;tag=a\r\n"
            "To: <sip:b@example.com>;tag=b\r\n"
            "Call-ID: r6141-early\r\nCSeq: 2 INFO\r\nContent-Length: 0\r\n\r\n"
        >>},
    _ = chappe_sip_uac_early:early_dialog(183, RelMsg, UacD),
    _ = gen_statem:call(Fsm, call_id),
    _ = spawn(fun() ->
        gen_statem:call(Fsm, {request, #{method => <<"INFO">>}})
    end),
    receive
        {engine_call, {txn, {send_request, _, RawInfo, _, _}}} ->
            ?assertMatch(<<"INFO sip:rel@10.0.0.9 ", _/binary>>, RawInfo)
    after 2000 -> ?assert(false)
    end,
    unlink(Fsm),
    exit(Fsm, kill),
    exit(Engine, kill),
    flush().

reinvite_raw(CallId, CSeq, Contact, Body) ->
    CL = integer_to_binary(byte_size(Body)),
    <<
        "INVITE sip:a@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5070;branch=z9hG4bKre",
        (integer_to_binary(CSeq))/binary,
        "\r\n"
        "From: <sip:b@example.com>;tag=b\r\n"
        "To: <sip:a@example.com>;tag=a\r\n"
        "Call-ID: ",
        CallId/binary,
        "\r\n"
        "CSeq: ",
        (integer_to_binary(CSeq))/binary,
        " INVITE\r\n"
        "Contact: ",
        Contact/binary,
        "\r\n"
        "Content-Type: application/sdp\r\n"
        "Content-Length: ",
        CL/binary,
        "\r\n\r\n",
        Body/binary
    >>.

expect_dialog_respond(TxnH, ExpectedStatus) ->
    receive
        {engine_call, {txn, {dialog_respond, TxnH, Status, _, _, _, _}}} ->
            ?assertEqual(ExpectedStatus, Status)
    after 2000 -> ?assert(false)
    end.

mock_engine(Test) ->
    Pid = spawn(fun() -> engine_loop(Test) end),
    true = register(chappe_sip_engine, Pid),
    Pid.

engine_loop(Test) ->
    receive
        {'$gen_call', From, Req} ->
            Test ! {engine_call, Req},
            gen_server:reply(From, {ok, 999}),
            engine_loop(Test);
        _ ->
            engine_loop(Test)
    end.

flush() ->
    receive
        _ -> flush()
    after 0 -> ok
    end.
