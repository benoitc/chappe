%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_mrf_refer_uac_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(F, chappe_mrf_fake).

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    refer_add_uac_headers_and_progress/1,
    refer_add_uac_rejected/1,
    refer_add_uac_timeout_cancels/1,
    refer_add_uac_kick_sends_bye/1,
    refer_add_uac_wideband/1
]).

all() ->
    [
        refer_add_uac_headers_and_progress,
        refer_add_uac_rejected,
        refer_add_uac_timeout_cancels,
        refer_add_uac_kick_sends_bye,
        refer_add_uac_wideband
    ].

init_per_suite(Config) ->
    application:set_env(chappe_sip, engine_mod, chappe_sip_nif, [
        {persistent, true}
    ]),
    {ok, _} = application:ensure_all_started(chappe_mrf),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(chappe_mrf),
    _ = application:stop(chappe_esl),
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

init_per_testcase(_Case, Config) ->
    EP = ?F:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    ok = chappe_mrf:start(#{}),
    ok = chappe_sip:refer(fun chappe_mrf:focus_refer/2),
    Rtpe = ?F:rtpe_start(self()),
    [{ep, EP}, {rtpe, Rtpe} | Config].

end_per_testcase(_Case, Config) ->
    _ = [chappe_mrf_conf:stop(C) || {_, C} <- chappe_mrf:conferences()],
    ?F:rtpe_stop(?config(rtpe, Config)),
    _ = chappe_sip:stop(),
    _ = chappe_sip_engine:reset_routes(),
    ok.

%% ---- test SIP callee ----

start_callee(Mode) ->
    Parent = self(),
    Pid = spawn_link(fun() ->
        {ok, Sock} = gen_udp:open(0, [
            binary, {active, true}, {ip, {127, 0, 0, 1}}
        ]),
        {ok, Rtp} = gen_udp:open(0, [
            binary, {active, true}, {ip, {127, 0, 0, 1}}
        ]),
        {ok, Port} = inet:port(Sock),
        {ok, RtpPort} = inet:port(Rtp),
        Parent ! {callee_ready, self(), Port},
        callee_loop(#{
            sock => Sock,
            rtp => Rtp,
            rtp_port => RtpPort,
            port => Port,
            parent => Parent,
            mode => Mode,
            dialog => undefined
        })
    end),
    receive
        {callee_ready, Pid, Port} -> {Pid, Port}
    after 2000 -> ct:fail(callee_start)
    end.

callee_loop(#{sock := Sock, parent := Parent, mode := Mode} = S) ->
    receive
        {udp, Sock, Ip, Src, <<"INVITE ", _/binary>> = Inv} ->
            Parent ! {callee_invite, self(), Inv},
            S1 = handle_invite(Mode, Inv, Ip, Src, S),
            callee_loop(S1);
        {udp, Sock, Ip, Src, <<"CANCEL ", _/binary>> = Cancel} ->
            Parent ! {callee_cancel, self(), Cancel},
            _ = gen_udp:send(
                Sock, Ip, Src, sip_resp(Cancel, 200, <<"OK">>, <<>>, [], <<>>)
            ),
            case maps:get(pending_inv, S, undefined) of
                {OrigInv, OrigIp, OrigSrc, Tag} ->
                    _ = gen_udp:send(
                        Sock,
                        OrigIp,
                        OrigSrc,
                        sip_resp(
                            OrigInv,
                            487,
                            <<"Request Terminated">>,
                            Tag,
                            [],
                            <<>>
                        )
                    );
                undefined ->
                    ok
            end,
            callee_loop(S);
        {udp, Sock, Ip, Src, <<"BYE ", _/binary>> = Bye} ->
            Parent ! {callee_bye, self(), Bye},
            _ = gen_udp:send(
                Sock, Ip, Src, sip_resp(Bye, 200, <<"OK">>, <<>>, [], <<>>)
            ),
            callee_loop(S);
        {udp, Sock, _, _, _} ->
            callee_loop(S);
        answer_now ->
            S1 = send_200(S),
            callee_loop(S1);
        send_bye ->
            send_callee_bye(S),
            callee_loop(S);
        stop ->
            ok
    end.

handle_invite(answer, Inv, Ip, Src, #{sock := Sock} = S) ->
    Tag = <<"ctag1">>,
    _ = gen_udp:send(
        Sock, Ip, Src, sip_resp(Inv, 180, <<"Ringing">>, Tag, [], <<>>)
    ),
    send_200(S#{pending_inv => {Inv, Ip, Src, Tag}});
handle_invite(answer_manual, Inv, Ip, Src, #{sock := Sock} = S) ->
    Tag = <<"ctag1">>,
    _ = gen_udp:send(
        Sock, Ip, Src, sip_resp(Inv, 180, <<"Ringing">>, Tag, [], <<>>)
    ),
    S#{pending_inv => {Inv, Ip, Src, Tag}};
handle_invite({reject, Code, Reason}, Inv, Ip, Src, #{sock := Sock} = S) ->
    _ = gen_udp:send(
        Sock, Ip, Src, sip_resp(Inv, Code, Reason, <<"rtag1">>, [], <<>>)
    ),
    S;
handle_invite(ring_only, Inv, Ip, Src, #{sock := Sock} = S) ->
    Tag = <<"ring1">>,
    _ = gen_udp:send(
        Sock, Ip, Src, sip_resp(Inv, 180, <<"Ringing">>, Tag, [], <<>>)
    ),
    S#{pending_inv => {Inv, Ip, Src, Tag}}.

send_200(
    #{
        sock := Sock,
        port := Port,
        rtp_port := RtpPort,
        pending_inv := {Inv, Ip, Src, Tag}
    } = S
) ->
    Contact =
        <<"<sip:callee@127.0.0.1:", (integer_to_binary(Port))/binary, ">">>,
    Sdp = ?F:sdp(<<"callee">>, RtpPort),
    _ = gen_udp:send(
        Sock,
        Ip,
        Src,
        sip_resp(
            Inv,
            200,
            <<"OK">>,
            Tag,
            [
                {<<"Contact">>, Contact},
                {<<"Content-Type">>, <<"application/sdp">>}
            ],
            Sdp
        )
    ),
    S#{
        dialog => #{
            ip => Ip,
            src => Src,
            call_id => ?F:hdr(Inv, <<"call-id">>),
            from => ?F:hdr(Inv, <<"from">>),
            to => <<(?F:hdr(Inv, <<"to">>))/binary, ";tag=", Tag/binary>>,
            target => contact_uri(Inv)
        }
    }.

send_callee_bye(#{
    sock := Sock,
    port := Port,
    dialog := #{
        ip := Ip,
        src := Src,
        call_id := Cid,
        from := RemoteFrom,
        to := LocalTo,
        target := Target
    }
}) ->
    P = integer_to_binary(Port),
    Bye = iolist_to_binary([
        <<"BYE ">>,
        Target,
        <<" SIP/2.0\r\n">>,
        <<"Via: SIP/2.0/UDP 127.0.0.1:">>,
        P,
        <<";rport;branch=z9hG4bKbye1\r\n">>,
        <<"Max-Forwards: 70\r\n">>,
        <<"From: ">>,
        LocalTo,
        <<"\r\n">>,
        <<"To: ">>,
        RemoteFrom,
        <<"\r\n">>,
        <<"Call-ID: ">>,
        Cid,
        <<"\r\n">>,
        <<"CSeq: 1 BYE\r\n">>,
        <<"Content-Length: 0\r\n\r\n">>
    ]),
    _ = gen_udp:send(Sock, Ip, Src, Bye),
    ok.

%% ---- REFER sender ----

send_refer(Config, Entity, ReferTo, ExtraHdrs) ->
    {ok, Sock} = gen_udp:open(0, [binary, {active, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Sock),
    P = integer_to_binary(Port),
    Cid =
        <<"ref-",
            (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    Msg = iolist_to_binary([
        <<"REFER ">>,
        Entity,
        <<" SIP/2.0\r\n">>,
        <<"Via: SIP/2.0/UDP 127.0.0.1:">>,
        P,
        <<";rport;branch=z9hG4bKref1\r\n">>,
        <<"Max-Forwards: 70\r\n">>,
        <<"From: <sip:boss@127.0.0.1:">>,
        P,
        <<">;tag=rfrom1\r\n">>,
        <<"To: <">>,
        Entity,
        <<">\r\n">>,
        <<"Contact: <sip:boss@127.0.0.1:">>,
        P,
        <<">\r\n">>,
        <<"Call-ID: ">>,
        Cid,
        <<"\r\n">>,
        <<"CSeq: 1 REFER\r\n">>,
        <<"Refer-To: ">>,
        ReferTo,
        <<"\r\n">>,
        [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- ExtraHdrs],
        <<"Content-Length: 0\r\n\r\n">>
    ]),
    ok = gen_udp:send(Sock, {127, 0, 0, 1}, ?config(ep, Config), Msg),
    Sock.

recv_sip(Sock) ->
    receive
        {udp, Sock, Ip, Src, Bin} ->
            case Bin of
                <<"NOTIFY ", _/binary>> ->
                    _ = gen_udp:send(
                        Sock,
                        Ip,
                        Src,
                        sip_resp(Bin, 200, <<"OK">>, <<>>, [], <<>>)
                    );
                _ ->
                    ok
            end,
            Bin
    after 5000 -> ct:fail(no_sip_msg)
    end.

wait_notify_status(Sock, Want) ->
    Msg = recv_sip(Sock),
    Body = ?F:body(Msg),
    case binary:match(Body, Want) of
        nomatch -> wait_notify_status(Sock, Want);
        _ -> Body
    end.

sip_resp(Req, Code, Reason, Tag, Extra, Body) ->
    To0 = ?F:hdr(Req, <<"to">>),
    To =
        case Tag of
            <<>> -> To0;
            _ -> <<To0/binary, ";tag=", Tag/binary>>
        end,
    iolist_to_binary([
        <<"SIP/2.0 ">>,
        integer_to_binary(Code),
        <<" ">>,
        Reason,
        <<"\r\n">>,
        <<"Via: ">>,
        ?F:hdr(Req, <<"via">>),
        <<"\r\n">>,
        <<"From: ">>,
        ?F:hdr(Req, <<"from">>),
        <<"\r\n">>,
        <<"To: ">>,
        To,
        <<"\r\n">>,
        <<"Call-ID: ">>,
        ?F:hdr(Req, <<"call-id">>),
        <<"\r\n">>,
        <<"CSeq: ">>,
        ?F:hdr(Req, <<"cseq">>),
        <<"\r\n">>,
        [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Extra],
        <<"Content-Length: ">>,
        integer_to_binary(byte_size(Body)),
        <<"\r\n\r\n">>,
        Body
    ]).

contact_uri(Msg) ->
    C = ?F:hdr(Msg, <<"contact">>),
    {ok, #{uri := U}} = chappe_sip_hdr:name_addr(C),
    U.

%% ---- test cases ----

%% Native SIP UAC REFER dial-out preserves the full Referred-By verbatim
%% (RFC 3892 2.2), carries Replaces (RFC 4579 5.10) and isfocus (5.5),
%% reports 180 progress and 200 final NOTIFYs, and cleans up on BYE.
%% req: MRF-23
refer_add_uac_headers_and_progress(Config) ->
    {Callee, CPort} = start_callee(answer_manual),
    {ok, Conf} = chappe_mrf:conference(<<"uac-ref-1">>, #{
        backend => native,
        focus => true,
        refer_policy => fun(_) -> true end
    }),
    ok = chappe_mrf_conf:events(Conf, self()),
    #{entity := Entity} = chappe_mrf_conf:info(Conf),
    RawRB = <<"\"Boss\" <sip:boss@example.com>;cid=\"ref-id@example.com\"">>,
    ReferTo =
        <<"<sip:callee@127.0.0.1:", (integer_to_binary(CPort))/binary,
            "?Replaces=orig-cid%3Bto-tag%3Dtt1%3Bfrom-tag%3Dft1>">>,
    Sock = send_refer(Config, Entity, ReferTo, [{<<"Referred-By">>, RawRB}]),
    ?assertMatch(<<"SIP/2.0 200", _/binary>>, recv_sip(Sock)),
    Inv =
        receive
            {callee_invite, Callee, I} -> I
        after 5000 -> ct:fail(no_uac_invite)
        end,
    ?assertEqual(RawRB, ?F:hdr(Inv, <<"referred-by">>)),
    ?assertEqual(
        <<"orig-cid;to-tag=tt1;from-tag=ft1">>, ?F:hdr(Inv, <<"replaces">>)
    ),
    ?assertNotEqual(
        nomatch, binary:match(?F:hdr(Inv, <<"contact">>), <<"isfocus">>)
    ),
    _ = wait_notify_status(Sock, <<"SIP/2.0 180">>),
    ?assertEqual([], chappe_mrf_conf:members(Conf)),
    Callee ! answer_now,
    _ = wait_notify_status(Sock, <<"SIP/2.0 200">>),
    MemberId =
        receive
            {chappe_mrf_conf, Conf,
                {joined, Id, #{uri := <<"sip:callee@", _/binary>>}}} ->
                Id
        after 5000 -> ct:fail(no_joined_event)
        end,
    Callee ! send_bye,
    receive
        {chappe_mrf_conf, Conf, {left, MemberId, _}} -> ok
    after 5000 -> ct:fail(no_left_event)
    end,
    ok = gen_udp:close(Sock),
    Callee ! stop.

refer_add_uac_rejected(Config) ->
    {Callee, CPort} = start_callee({reject, 486, <<"Busy Here">>}),
    {ok, Conf} = chappe_mrf:conference(<<"uac-ref-busy">>, #{
        backend => native,
        focus => true,
        refer_policy => fun(_) -> true end
    }),
    #{entity := Entity} = chappe_mrf_conf:info(Conf),
    Target = <<"<sip:busy@127.0.0.1:", (integer_to_binary(CPort))/binary, ">">>,
    Sock = send_refer(Config, Entity, Target, []),
    ?assertMatch(<<"SIP/2.0 200", _/binary>>, recv_sip(Sock)),
    _ = wait_notify_status(Sock, <<"SIP/2.0 486">>),
    ?assertEqual([], chappe_mrf_conf:members(Conf)),
    ok = gen_udp:close(Sock),
    Callee ! stop.

refer_add_uac_timeout_cancels(Config) ->
    {Callee, CPort} = start_callee(ring_only),
    {ok, Conf} = chappe_mrf:conference(<<"uac-ref-to">>, #{
        backend => native,
        focus => true,
        dial_timeout => 1200,
        refer_policy => fun(_) -> true end
    }),
    #{entity := Entity} = chappe_mrf_conf:info(Conf),
    Target = <<"<sip:slow@127.0.0.1:", (integer_to_binary(CPort))/binary, ">">>,
    Sock = send_refer(Config, Entity, Target, []),
    ?assertMatch(<<"SIP/2.0 200", _/binary>>, recv_sip(Sock)),
    _ = wait_notify_status(Sock, <<"SIP/2.0 180">>),
    receive
        {callee_cancel, Callee, _} -> ok
    after 3000 -> ct:fail(no_cancel)
    end,
    _ = wait_notify_status(Sock, <<"SIP/2.0 408">>),
    ?assertEqual([], chappe_mrf_conf:members(Conf)),
    ok = gen_udp:close(Sock),
    Callee ! stop.

refer_add_uac_kick_sends_bye(Config) ->
    {Callee, CPort} = start_callee(answer),
    {ok, Conf} = chappe_mrf:conference(<<"uac-ref-kick">>, #{
        backend => native,
        focus => true,
        refer_policy => fun(_) -> true end
    }),
    ok = chappe_mrf_conf:events(Conf, self()),
    #{entity := Entity} = chappe_mrf_conf:info(Conf),
    Target = <<"<sip:kick@127.0.0.1:", (integer_to_binary(CPort))/binary, ">">>,
    Sock = send_refer(Config, Entity, Target, []),
    ?assertMatch(<<"SIP/2.0 200", _/binary>>, recv_sip(Sock)),
    _ = wait_notify_status(Sock, <<"SIP/2.0 200">>),
    MemberId =
        receive
            {chappe_mrf_conf, Conf, {joined, Id, _}} -> Id
        after 5000 -> ct:fail(no_joined)
        end,
    ok = chappe_mrf_conf:kick(Conf, MemberId),
    receive
        {callee_bye, Callee, _} -> ok
    after 5000 -> ct:fail(no_bye_on_kick)
    end,
    ok = gen_udp:close(Sock),
    Callee ! stop.

refer_add_uac_wideband(Config) ->
    {Callee, CPort} = start_callee(answer),
    {ok, Conf} = chappe_mrf:conference(<<"uac-ref-hd">>, #{
        backend => native,
        rate => 16000,
        focus => true,
        refer_policy => fun(_) -> true end
    }),
    #{entity := Entity} = chappe_mrf_conf:info(Conf),
    Target = <<"<sip:hd@127.0.0.1:", (integer_to_binary(CPort))/binary, ">">>,
    Sock = send_refer(Config, Entity, Target, []),
    ?assertMatch(<<"SIP/2.0 200", _/binary>>, recv_sip(Sock)),
    _ = wait_notify_status(Sock, <<"SIP/2.0 200">>),
    ?assertMatch(
        [#{uri := <<"sip:hd@", _/binary>>}], chappe_mrf_conf:members(Conf)
    ),
    ok = gen_udp:close(Sock),
    Callee ! stop.
