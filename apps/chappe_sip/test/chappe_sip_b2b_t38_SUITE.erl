%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% T.38 fax relay and rtpengine T.38 <-> G.711 gateway over real SIP dialogs
%% on loopback with the fake rtpengine (chappe_sip_test_rtpe).
-module(chappe_sip_b2b_t38_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    bad_t38_option_refused/1,
    direct_t38_passthrough/1,
    anchored_t38_passthrough/1,
    t38_policy_reject/1,
    t38_passthrough_488_recovery/1,
    t38_passthrough_port_zero_recovery/1,
    t38_gateway_immediate/1,
    t38_gateway_fallback_on_488_callee_initiated/1,
    t38_gateway_fallback_on_port_zero/1,
    t38_gateway_webrtc_auto_immediate/1
]).

-define(UA, chappe_sip_test_ua).

all() ->
    [
        bad_t38_option_refused,
        direct_t38_passthrough,
        anchored_t38_passthrough,
        t38_policy_reject,
        t38_passthrough_488_recovery,
        t38_passthrough_port_zero_recovery,
        t38_gateway_immediate,
        t38_gateway_fallback_on_488_callee_initiated,
        t38_gateway_fallback_on_port_zero,
        t38_gateway_webrtc_auto_immediate
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_nif, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_sip),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

end_per_testcase(_Case, _Config) ->
    _ =
        case whereis(b2b_t38_rtpe) of
            undefined ->
                ok;
            Rtpe ->
                unregister(b2b_t38_rtpe),
                chappe_sip_test_rtpe:stop(Rtpe)
        end,
    _ = chappe_sip:stop(),
    _ = chappe_sip_engine:reset_routes(),
    ok.

%% ---- test cases ----

bad_t38_option_refused(_Config) ->
    {EP, CP} = start(),
    Test = self(),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Opts = #{media => anchor, t38 => bogus_mode},
        Test ! {created, chappe_sip:create_b2bua(Req, Res, Callee, Opts)}
    end),
    _ = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(), from_tag => ?UA:tag()
        }),
        ?UA:send(Sock, EP, Inv),
        Test ! {a_final, ?UA:status(?UA:recv_any(Sock, 6000))}
    end),
    ?assertEqual(500, got(a_final)),
    ?assertEqual({error, {bad_option, t38}}, got(created)).

direct_t38_passthrough(_Config) ->
    C = call(#{media => direct, t38 => passthrough}),
    next(b, t38),
    R1 = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R1)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R1))),
    ok = event(C, {t38, active, #{initiator => a, gateway => false}}),
    ?assertEqual(
        #{mode => passthrough, active => true, gateway => false},
        maps:get(t38, info(C))
    ),
    %% Return to voice
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(R2))),
    ok = event(C, {t38, ended}),
    ?assertEqual(
        #{mode => passthrough, active => false, gateway => false},
        maps:get(t38, info(C))
    ).

anchored_t38_passthrough(_Config) ->
    C = call(#{media => anchor, t38 => passthrough}),
    next(b, t38),
    R1 = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R1)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R1))),
    ok = event(C, {t38, active, #{initiator => a, gateway => false}}),
    %% Verify rtpengine did NOT receive audio-only transport-protocol / rtcp-mux
    Cmds = drain(),
    [Off] = [X || X <- Cmds, maps:get(<<"command">>, X) =:= <<"offer">>],
    [Ans] = [X || X <- Cmds, maps:get(<<"command">>, X) =:= <<"answer">>],
    ?assertNot(maps:is_key(<<"transport-protocol">>, Off)),
    ?assertNot(maps:is_key(<<"rtcp-mux">>, Off)),
    ?assertNot(maps:is_key(<<"transport-protocol">>, Ans)),
    ?assertNot(maps:is_key(<<"rtcp-mux">>, Ans)),
    %% Returning to voice restores normal RTP/AVP transport-protocol
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)),
    ok = event(C, {t38, ended}),
    Cmds2 = drain(),
    [VOff] = [X || X <- Cmds2, maps:get(<<"command">>, X) =:= <<"offer">>],
    ?assertEqual(<<"RTP/AVP">>, maps:get(<<"transport-protocol">>, VOff)).

t38_policy_reject(_Config) ->
    C = call(#{media => anchor, t38 => reject}),
    R = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(488, ?UA:status(R)),
    ok = event(C, {t38, rejected, #{initiator => a, reason => policy}}),
    %% Neither rtpengine nor leg B should have been touched
    ?assertEqual([], drain()),
    %% Audio re-INVITE still works cleanly
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)).

t38_passthrough_488_recovery(_Config) ->
    C = call(#{media => anchor, t38 => passthrough}),
    next(b, 488),
    R = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(488, ?UA:status(R)),
    ok = event(C, {t38, rejected, #{initiator => a, reason => 488}}),
    ?assertEqual(
        #{mode => passthrough, active => false, gateway => false},
        maps:get(t38, info(C))
    ),
    %% rtpengine half-open offer was closed via rollback answer
    Cmds = drain(),
    ?assertEqual(
        [<<"offer">>, <<"answer">>],
        [maps:get(<<"command">>, X) || X <- Cmds]
    ),
    %% Call continues cleanly on audio
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)).

t38_passthrough_port_zero_recovery(_Config) ->
    C = call(#{media => anchor, t38 => passthrough}),
    next(b, t38_zero),
    R = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R)),
    ?assert(chappe_sip_sdp:t38_rejected(?UA:body(R))),
    ok = event(C, {t38, rejected, #{initiator => a, reason => port_zero}}),
    ?assertEqual(false, maps:get(active, maps:get(t38, info(C)))),
    %% Subsequent voice re-INVITE works cleanly
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(R2))).

t38_gateway_immediate(_Config) ->
    C = call(#{
        media => anchor,
        t38 => #{mode => gateway, immediate => true, flags => [fec, no_ecm]}
    }),
    %% Leg B is audio-only and answers normal audio
    R1 = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R1)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R1))),
    ok = event(C, {t38, active, #{initiator => a, gateway => true}}),
    ?assertEqual(
        #{mode => gateway, active => true, gateway => true},
        maps:get(t38, info(C))
    ),
    %% B received a G.711 audio offer, NOT T.38
    BInv = got_invite(b),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(BInv))),
    ?assert(has(?UA:body(BInv), <<"a=rtpe-t38:decode">>)),
    %% rtpengine received T.38 => [decode, FEC, no-ECM] on offer
    Cmds = drain(),
    [Off] = [X || X <- Cmds, maps:get(<<"command">>, X) =:= <<"offer">>],
    ?assertEqual(
        [<<"decode">>, <<"FEC">>, <<"no-ECM">>], maps:get(<<"T.38">>, Off)
    ),
    ?assertEqual(<<"RTP/AVP">>, maps:get(<<"transport-protocol">>, Off)),
    %% Voice re-INVITE stops T.38 gateway with T.38 => [stop]
    R2 = reinvite(a, audio_sdp(<<"caller">>, 3)),
    ?assertEqual(200, ?UA:status(R2)),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(R2))),
    ok = event(C, {t38, ended}),
    Cmds2 = drain(),
    [VOff] = [X || X <- Cmds2, maps:get(<<"command">>, X) =:= <<"offer">>],
    ?assertEqual([<<"stop">>], maps:get(<<"T.38">>, VOff)).

%% Callee (leg B) initiates T.38 re-INVITE; caller (leg A) refuses with 488;
%% B2BUA falls back to rtpengine T.38 <-> G.711 gateway and answers B with T.38.
t38_gateway_fallback_on_488_callee_initiated(_Config) ->
    C = call(#{media => anchor, t38 => gateway}),
    %% First re-INVITE (T.38 passthrough) to A fails with 488; second (G.711
    %% audio from gateway) succeeds
    next(a, 488),
    next(a, ok),
    R = reinvite(b, t38_sdp(<<"callee">>, 2)),
    ?assertEqual(200, ?UA:status(R)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R))),
    ?assert(has(?UA:body(R), <<"a=rtpe-t38:decode">>)),
    ok = event(C, {t38, active, #{initiator => b, gateway => true}}),
    %% A saw T.38 first, then decoded G.711 audio second
    AInv1 = got_invite(a),
    AInv2 = got_invite(a),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(AInv1))),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(AInv2))),
    %% rtpengine saw passthrough offer -> rollback answer -> decode offer -> answer
    Cmds = drain(),
    ?assertEqual(
        [<<"offer">>, <<"answer">>, <<"offer">>, <<"answer">>],
        [maps:get(<<"command">>, X) || X <- Cmds]
    ),
    [_, _, GwOff, _] = Cmds,
    ?assertEqual([<<"decode">>], maps:get(<<"T.38">>, GwOff)).

%% Caller initiates T.38; callee answers 200 OK with m=image 0 (port-0
%% rejection); B2BUA falls back to rtpengine T.38 <-> G.711 gateway with a
%% bumped o= version so callee accepts G.711 audio and caller gets live T.38.
t38_gateway_fallback_on_port_zero(_Config) ->
    C = call(#{media => anchor, t38 => gateway}),
    next(b, t38_zero),
    next(b, ok),
    R = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R))),
    ?assert(has(?UA:body(R), <<"a=rtpe-t38:decode">>)),
    ok = event(C, {t38, active, #{initiator => a, gateway => true}}),
    BInv1 = got_invite(b),
    BInv2 = got_invite(b),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(BInv1))),
    ?assertNot(chappe_sip_sdp:is_t38(?UA:body(BInv2))),
    %% B's second INVITE must have a higher o= version than B's first INVITE
    ?assertNotEqual(
        chappe_sip_sdp:origin(?UA:body(BInv1)),
        chappe_sip_sdp:origin(?UA:body(BInv2))
    ).

%% When leg B is WebRTC (UDP/TLS/RTP/SAVPF), `t38 => gateway' skips UDPTL
%% passthrough and immediately decodes T.38 <-> WebRTC audio in rtpengine.
t38_gateway_webrtc_auto_immediate(_Config) ->
    C = call(#{media => anchor, t38 => gateway}, #{
        callee_sdp => webrtc_sdp(<<"callee">>, 1)
    }),
    R = reinvite(a, t38_sdp(<<"caller">>, 2)),
    ?assertEqual(200, ?UA:status(R)),
    ?assert(chappe_sip_sdp:is_t38(?UA:body(R))),
    ok = event(C, {t38, active, #{initiator => a, gateway => true}}),
    %% Only ONE offer/answer exchange to rtpengine (no passthrough attempt!)
    Cmds = drain(),
    ?assertEqual(
        [<<"offer">>, <<"answer">>],
        [maps:get(<<"command">>, X) || X <- Cmds]
    ),
    [Off, _Ans] = Cmds,
    ?assertEqual([<<"decode">>], maps:get(<<"T.38">>, Off)),
    ?assertEqual(
        <<"UDP/TLS/RTP/SAVPF">>, maps:get(<<"transport-protocol">>, Off)
    ).

%% ---- harness ----

call(Opts) ->
    call(Opts, #{}).

call(Opts, T) ->
    {EP, CP} = start(),
    Test = self(),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Full = maps:merge(#{notify => Test}, Opts),
        {ok, Legs} = chappe_sip:create_b2bua(Req, Res, Callee, Full),
        Test ! {legs, Legs},
        _ = chappe_sip_b2b:relay(Legs, #{}),
        timer:sleep(infinity)
    end),
    BPid = ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                200,
                <<"OK">>,
                <<"btag">>,
                [contact(Sock)],
                maps:get(callee_sdp, T, audio_sdp(<<"callee">>, 1))
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        D = ?UA:dialog_from_invite(Sock, Inv, <<"btag">>, Src),
        party(Sock, #{who => b, marker => <<"callee">>, dialog => D, ep => Src})
    end),
    APid = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(),
            from_tag => <<"atag">>,
            body => maps:get(caller_sdp, T, audio_sdp(<<"caller">>, 1))
        }),
        ?UA:send(Sock, EP, Inv),
        R = final_2xx(Sock),
        D = ?UA:dialog_from_2xx(Sock, Inv, R),
        ?UA:ack(D, EP),
        Test ! {up, a},
        party(Sock, #{who => a, marker => <<"caller">>, dialog => D, ep => EP})
    end),
    #{b2b := B2b} = got(legs),
    up = got_up(),
    put(parties, #{a => APid, b => BPid}),
    _ = drain(),
    _ = flush_events(B2b),
    #{b2b => B2b}.

start() ->
    _ = chappe_sip:stop(),
    _ = [unregister(b2b_t38_test) || whereis(b2b_t38_test) =/= undefined],
    _ =
        case whereis(b2b_t38_rtpe) of
            undefined ->
                ok;
            Rtpe ->
                unregister(b2b_t38_rtpe),
                chappe_sip_test_rtpe:stop(Rtpe)
        end,
    register(b2b_t38_test, self()),
    register(b2b_t38_rtpe, chappe_sip_test_rtpe:start(self())),
    EP = ?UA:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    {EP, ?UA:pick()}.

party(Sock, P) ->
    party(Sock, P#{next => []}, 2).

party(Sock, #{who := Who, marker := Marker, next := Next} = P, V) ->
    receive
        {next, Spec} ->
            party(Sock, P#{next := Next ++ [Spec]}, V);
        {reinvite, Sdp} ->
            #{dialog := D, ep := EP} = P,
            {Re, D1} = ?UA:in_dialog(D, <<"INVITE">>, [], Sdp),
            ?UA:send(Sock, EP, Re),
            R = ?UA:recv_any(Sock, 10000),
            case ?UA:status(R) of
                S when S < 300 -> ?UA:ack(D1, EP);
                _ -> ?UA:send(Sock, EP, ack_failure(Re, R))
            end,
            test() ! {reinvited, Who, R},
            party(Sock, P#{dialog := D1}, V);
        {udp, Sock, _, Src, <<"INVITE ", _/binary>> = Re} ->
            test() ! {invite, Who, Re},
            {Spec, Rest} =
                case Next of
                    [] -> {ok, []};
                    [N | T] -> {N, T}
                end,
            ?UA:send(Sock, Src, response(Re, Spec, Marker, V, Sock)),
            party(Sock, P#{next := Rest}, V + 1);
        {udp, Sock, _, Src, <<"BYE ", _/binary>> = B} ->
            ?UA:send(Sock, Src, ?UA:resp(B, 200, <<"OK">>, <<>>, [], <<>>)),
            party(Sock, P, V);
        {udp, Sock, _, _, _} ->
            party(Sock, P, V)
    end.

response(Re, Status, _Marker, _V, _Sock) when is_integer(Status) ->
    ?UA:resp(Re, Status, <<"Not Acceptable Here">>, <<>>, [], <<>>);
response(Re, t38, Marker, V, Sock) ->
    ?UA:resp(Re, 200, <<"OK">>, <<>>, [contact(Sock)], t38_sdp(Marker, V));
response(Re, t38_zero, Marker, V, Sock) ->
    ?UA:resp(Re, 200, <<"OK">>, <<>>, [contact(Sock)], t38_zero_sdp(Marker, V));
response(Re, ok, Marker, V, Sock) ->
    ?UA:resp(Re, 200, <<"OK">>, <<>>, [contact(Sock)], audio_sdp(Marker, V)).

reinvite(Who, Sdp) ->
    maps:get(Who, get(parties)) ! {reinvite, Sdp},
    receive
        {reinvited, Who, R} -> R
    after 10000 -> ct:fail({no_final, Who})
    end.

next(Who, Spec) ->
    maps:get(Who, get(parties)) ! {next, Spec},
    ok.

got_invite(Who) ->
    receive
        {invite, Who, Req} -> Req
    after 10000 -> ct:fail({no_invite, Who})
    end.

info(#{b2b := B2b}) -> chappe_sip_b2b:info(B2b).

event(#{b2b := {_, Ref}}, Ev) ->
    receive
        {chappe_sip_b2b, Ref, Ev} -> ok
    after 6000 -> ct:fail({no_event, Ev})
    end.

flush_events({_, Ref}) ->
    receive
        {chappe_sip_b2b, Ref, _} -> flush_events({x, Ref})
    after 200 -> ok
    end.

drain() ->
    receive
        {rtpe_cmd, C} -> [C | drain()]
    after 200 -> []
    end.

final_2xx(Sock) ->
    R = ?UA:recv_any(Sock, 10000),
    case ?UA:status(R) of
        S when S >= 200 -> R;
        _ -> final_2xx(Sock)
    end.

got_up() ->
    receive
        {up, a} -> up
    after 10000 -> ct:fail(no_call)
    end.

got(Tag) ->
    receive
        {Tag, V} -> V
    after 10000 -> ct:fail({missing, Tag})
    end.

contact(Sock) ->
    {<<"Contact">>,
        <<"<sip:peer@127.0.0.1:", (integer_to_binary(?UA:lport(Sock)))/binary,
            ">">>}.

ack_failure(InvBin, RespBin) ->
    {ok, I} = chappe_sip_msg:parse(InvBin),
    {ok, R} = chappe_sip_msg:parse(RespBin),
    #{seq := N} = ?UA:cseq(InvBin),
    iolist_to_binary([
        <<"ACK ">>,
        chappe_sip_msg:uri(I),
        <<" SIP/2.0\r\nVia: ">>,
        chappe_sip_msg:get(<<"via">>, I),
        <<"\r\nMax-Forwards: 70\r\nFrom: ">>,
        chappe_sip_msg:get(<<"from">>, I),
        <<"\r\nTo: ">>,
        chappe_sip_msg:get(<<"to">>, R),
        <<"\r\nCall-ID: ">>,
        chappe_sip_msg:call_id(I),
        <<"\r\nCSeq: ">>,
        integer_to_binary(N),
        <<" ACK\r\nContent-Length: 0\r\n\r\n">>
    ]).

audio_sdp(Marker, Ver) ->
    <<(?UA:sdp(Marker, integer_to_binary(Ver)))/binary, "a=sendrecv\r\n">>.

webrtc_sdp(Marker, Ver) ->
    V = integer_to_binary(Ver),
    iolist_to_binary([
        <<"v=0\r\no=">>,
        Marker,
        <<" 1 ">>,
        V,
        <<" IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\n">>,
        <<"m=audio 40002 UDP/TLS/RTP/SAVPF 0\r\n">>,
        <<"a=rtpmap:0 PCMU/8000\r\n">>,
        <<"a=ice-ufrag:test\r\na=ice-pwd:testpassword1234567890\r\n">>,
        <<"a=rtcp-mux\r\na=sendrecv\r\n">>
    ]).

t38_sdp(Marker, Ver) ->
    V = integer_to_binary(Ver),
    iolist_to_binary([
        <<"v=0\r\no=">>,
        Marker,
        <<" 1 ">>,
        V,
        <<" IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\n">>,
        <<"m=image 49170 udptl t38\r\n">>,
        <<"a=T38FaxVersion:0\r\n">>,
        <<"a=T38MaxBitRate:14400\r\n">>,
        <<"a=T38FaxRateManagement:transferredTCF\r\n">>,
        <<"a=T38FaxUdpEC:t38UDPRedundancy\r\n">>
    ]).

t38_zero_sdp(Marker, Ver) ->
    V = integer_to_binary(Ver),
    iolist_to_binary([
        <<"v=0\r\no=">>,
        Marker,
        <<" 1 ">>,
        V,
        <<" IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\nt=0 0\r\n">>,
        <<"m=image 0 udptl t38\r\n">>
    ]).

test() -> whereis(b2b_t38_test).

has(Bin, Part) -> binary:match(Bin, Part) =/= nomatch.
