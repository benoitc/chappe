%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc T.38 fax relay and rtpengine T.38/G.711 gateway policy for B2BUA
%% calls (chappe_sip_b2b_media / chappe_sip_b2b_relay), plus T.38 SDP
%% detection and attribute parsing.
%%
%% A B2BUA call takes a `t38' option:
%%   passthrough (default)  relay m=image udptl t38 cleanly end-to-end; in
%%                          anchor mode omit audio-only transport_protocol,
%%                          rtcp_mux, codec and prefer_wideband overrides
%%                          on T.38 offers and answers so rtpengine relays
%%                          UDPTL untouched.
%%   reject                 refuse live T.38 offers with 488 Not Acceptable
%%                          Here so peers stay on G.711 audio pass-through.
%%   gateway                try passthrough first; if the far leg rejects
%%                          with 488/606 or answers m=image 0 (or if the
%%                          far leg is WebRTC), engage rtpengine's T.38
%%                          gateway (`T.38 => [decode | Flags]') to bridge
%%                          T.38 UDPTL against G.711 audio.
%%   force                  ask rtpengine (`T.38 => [force | Flags]') to
%%                          convert audio offers to T.38 toward the peer.
%%   #{mode => ..., immediate => boolean(), fallback => boolean(),
%%     flags => [t38_flag()]}
%%                          fine-grained configuration (immediate => true
%%                          skips passthrough and decodes immediately).
%%
%% Events emitted to the call's notify pid:
%%   {t38, active, #{initiator := a | b, gateway := boolean()}}
%%   {t38, rejected, #{initiator := a | b, reason := term()}}
%%   {t38, ended}
-module(chappe_sip_b2b_t38).

-include("chappe_sip.hrl").

-export([
    is_t38/1,
    t38_rejected/1,
    t38_params/1,
    valid/1,
    new/1,
    set_opt/2,
    info/1,
    check_offer/3,
    start_gateway/3,
    offer_params/2,
    answer_params/3,
    restore_params/4,
    answered/4,
    rejected/3,
    undo/1,
    fallback_decision/2,
    fallback_offer/2,
    error_status/1,
    keep_proto/1,
    seen/3,
    relay_step/4,
    send_failure/2
]).

-export_type([mode/0, flag/0, opt/0, state/0]).

-type mode() :: passthrough | reject | gateway | force.
-type flag() ::
    fec | no_ecm | no_v17 | no_v27ter | no_v29 | no_v34 | no_iaf.
-type opt() ::
    mode()
    | #{
        mode => mode(),
        immediate => boolean(),
        fallback => boolean(),
        flags => [flag()]
    }.
-type pending() :: #{
    initiator := chappe_sip_b2b_media:leg(),
    kind := passthrough | decode | force | stop,
    offer := binary()
}.
-type state() :: #{
    mode := mode(),
    immediate := boolean(),
    fallback := boolean(),
    flags := [flag()],
    active := boolean(),
    gateway := boolean(),
    pending := pending() | undefined
}.

-define(VALID_MODES, [passthrough, reject, gateway, force]).
-define(VALID_FLAGS, [fec, no_ecm, no_v17, no_v27ter, no_v29, no_v34, no_iaf]).
-define(VALID_KEYS, [mode, immediate, fallback, flags]).
%% RTP/audio-only rtpengine keys that must not be forced onto UDPTL T.38 SDPs
-define(AUDIO_KEYS, [transport_protocol, rtcp_mux, codec, prefer_wideband]).

%% ---- T.38 SDP inspection ----

-spec is_t38(iodata()) -> boolean().
is_t38(<<>>) ->
    false;
is_t38(Sdp) ->
    {_, Media} = chappe_sip_sdp:parse(Sdp),
    lists:any(fun live_t38/1, Media).

-spec t38_rejected(iodata()) -> boolean().
t38_rejected(<<>>) ->
    false;
t38_rejected(Sdp) ->
    {_, Media} = chappe_sip_sdp:parse(Sdp),
    (not lists:any(fun live_t38/1, Media)) andalso
        lists:any(fun zero_t38/1, Media).

-spec t38_params(iodata()) -> map() | undefined.
t38_params(<<>>) ->
    undefined;
t38_params(Sdp) ->
    {_, Sections} = chappe_sip_sdp:sections(Sdp),
    case [Lines || [M | Lines] <- Sections, live_t38_mline(M)] of
        [Lines | _] -> parse_t38_attrs(Lines, #{});
        [] -> undefined
    end.

live_t38(#{port := Port} = M) -> Port =/= 0 andalso is_t38_media(M).
zero_t38(#{port := 0} = M) -> is_t38_media(M);
zero_t38(_) -> false.

is_t38_media(#{media := Media, proto := Proto, fmts := Fmts}) ->
    chappe_sip_lib:lower(Media) =:= <<"image">> andalso
        chappe_sip_lib:lower(Proto) =:= <<"udptl">> andalso
        lists:any(fun(F) -> chappe_sip_lib:lower(F) =:= <<"t38">> end, Fmts).

live_t38_mline(<<"m=", Rest/binary>>) ->
    case chappe_sip_sdp:words(Rest) of
        [Kind, Port, Proto | Fmts] ->
            chappe_sip_lib:to_int(Port, 0) > 0 andalso
                is_t38_media(#{media => Kind, proto => Proto, fmts => Fmts});
        _ ->
            false
    end;
live_t38_mline(_) ->
    false.

parse_t38_attrs([], Acc) ->
    Acc;
parse_t38_attrs([<<"a=", Attr/binary>> | Rest], Acc) ->
    Acc1 =
        case binary:split(Attr, <<":">>) of
            [K, V] -> put_attr(chappe_sip_lib:lower(K), string:trim(V), Acc);
            [K] -> put_flag(chappe_sip_lib:lower(K), Acc)
        end,
    parse_t38_attrs(Rest, Acc1);
parse_t38_attrs([_ | Rest], Acc) ->
    parse_t38_attrs(Rest, Acc).

put_attr(<<"t38faxversion">>, V, A) ->
    A#{version => chappe_sip_lib:to_int(V, 0)};
put_attr(<<"t38maxbitrate">>, V, A) ->
    A#{max_bit_rate => chappe_sip_lib:to_int(V, 14400)};
put_attr(<<"t38faxratemanagement">>, V, A) ->
    A#{rate_management => chappe_sip_lib:lower(V)};
put_attr(<<"t38faxmaxbuffer">>, V, A) ->
    A#{max_buffer => chappe_sip_lib:to_int(V, 0)};
put_attr(<<"t38faxmaxdatagram">>, V, A) ->
    A#{max_datagram => chappe_sip_lib:to_int(V, 0)};
put_attr(<<"t38faxudpec">>, V, A) ->
    A#{udp_ec => chappe_sip_lib:lower(V)};
put_attr(_, _V, A) ->
    A.

put_flag(<<"t38faxfillbitremoval">>, A) -> A#{fill_bit_removal => true};
put_flag(<<"t38faxtranscodingmmr">>, A) -> A#{transcoding_mmr => true};
put_flag(<<"t38faxtranscodingjbig">>, A) -> A#{transcoding_jbig => true};
put_flag(_, A) -> A.

%% ---- option validation & state ----

-spec valid(map()) -> boolean().
valid(#{t38 := Opt}) -> valid_opt(Opt);
valid(_) -> true.

valid_opt(Mode) when is_atom(Mode) ->
    lists:member(Mode, ?VALID_MODES);
valid_opt(Map) when is_map(Map) ->
    lists:all(fun(K) -> lists:member(K, ?VALID_KEYS) end, maps:keys(Map)) andalso
        lists:member(maps:get(mode, Map, passthrough), ?VALID_MODES) andalso
        is_boolean(maps:get(immediate, Map, false)) andalso
        is_boolean(maps:get(fallback, Map, true)) andalso
        valid_flags(maps:get(flags, Map, []));
valid_opt(_) ->
    false.

valid_flags(Flags) when is_list(Flags) ->
    lists:all(fun(F) -> lists:member(F, ?VALID_FLAGS) end, Flags);
valid_flags(_) ->
    false.

-spec new(map()) -> state().
new(Opts) ->
    (normalize(maps:get(t38, Opts, passthrough)))#{
        active => false, gateway => false, pending => undefined
    }.

-spec set_opt(opt(), state()) -> state().
set_opt(Opt, State) ->
    maps:merge(State, normalize(Opt)).

normalize(Mode) when is_atom(Mode) ->
    #{
        mode => Mode,
        immediate => false,
        fallback => Mode =:= gateway,
        flags => []
    };
normalize(Map) when is_map(Map) ->
    Mode = maps:get(mode, Map, passthrough),
    #{
        mode => Mode,
        immediate => maps:get(immediate, Map, false),
        fallback => maps:get(fallback, Map, Mode =:= gateway),
        flags => maps:get(flags, Map, [])
    }.

-spec info(map()) ->
    #{mode := mode(), active := boolean(), gateway := boolean()}.
info(#{t38 := #{mode := Mode, active := Active, gateway := Gw}}) ->
    #{mode => Mode, active => Active, gateway => Gw}.

%% ---- offer / answer / fallback transitions ----

-spec check_offer(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> {ok, chappe_sip_b2b_media:state()} | {reject, 488}.
check_offer(_X, <<>>, #{t38 := T} = M) ->
    {ok, M#{t38 := T#{pending := undefined}}};
check_offer(X, Sdp, #{mode := MediaMode, t38 := T, webrtc := Webrtc} = M) ->
    #{mode := Policy, immediate := Imm, active := Active} = T,
    PeerWebrtc = maps:get(other(X), Webrtc, false),
    case {is_t38(Sdp), Policy} of
        {true, reject} ->
            chappe_sip_b2b_media:event(
                {t38, rejected, #{initiator => X, reason => policy}}, M
            ),
            {reject, 488};
        {true, gateway} when
            MediaMode =:= anchor andalso (Imm orelse PeerWebrtc)
        ->
            set_pending(X, decode, Sdp, T, M);
        {true, _} ->
            set_pending(X, passthrough, Sdp, T, M);
        {false, force} when MediaMode =:= anchor ->
            set_pending(X, force, Sdp, T, M);
        {false, _} when Active ->
            set_pending(X, stop, Sdp, T, M);
        {false, _} ->
            {ok, M#{t38 := T#{pending := undefined}}}
    end.

set_pending(X, Kind, Sdp, T, M) ->
    {ok, M#{
        t38 := T#{pending := #{initiator => X, kind => Kind, offer => Sdp}}
    }}.

-spec start_gateway(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> chappe_sip_b2b_media:state().
start_gateway(X, Offer, #{t38 := T} = M) ->
    M#{t38 := T#{pending := #{initiator => X, kind => decode, offer => Offer}}}.

-spec offer_params(map(), chappe_sip_b2b_media:state()) -> map().
offer_params(Params, #{t38 := #{pending := #{kind := passthrough}}}) ->
    maps:without(?AUDIO_KEYS, Params);
offer_params(Params, #{t38 := #{pending := #{kind := decode}, flags := Flags}}) ->
    (maps:remove(prefer_wideband, Params))#{t38 => [decode | Flags]};
offer_params(Params, #{t38 := #{pending := #{kind := force}, flags := Flags}}) ->
    (maps:without(?AUDIO_KEYS, Params))#{t38 => [force | Flags]};
offer_params(Params, #{t38 := #{pending := #{kind := stop}, gateway := true}}) ->
    Params#{t38 => [stop]};
offer_params(Params, _M) ->
    Params.

-spec answer_params(
    chappe_sip_b2b_media:leg(), map(), chappe_sip_b2b_media:state()
) -> map().
answer_params(_Y, Params, #{t38 := #{pending := #{kind := Kind}}}) when
    Kind =:= passthrough; Kind =:= decode
->
    maps:without(?AUDIO_KEYS, Params);
answer_params(_Y, Params, _M) ->
    Params.

%% Params for the rollback answer sent to rtpengine on rejected/4.
-spec restore_params(
    chappe_sip_b2b_media:leg(), binary(), map(), chappe_sip_b2b_media:state()
) -> map().
restore_params(Y, LastSdp, Base, M) ->
    P =
        case t38_rejected(LastSdp) of
            true -> answer_params(Y, Base, M);
            false -> Base
        end,
    case M of
        #{t38 := #{pending := #{kind := Kind}}} when
            Kind =:= decode; Kind =:= force
        ->
            P#{t38 => [stop]};
        _ ->
            P
    end.

-spec answered(
    chappe_sip_b2b_media:leg(),
    binary(),
    binary(),
    chappe_sip_b2b_media:state()
) -> chappe_sip_b2b_media:state().
answered(_Y, AnswerSdp, OutSdp, #{t38 := #{pending := P} = T} = M) when
    P =/= undefined
->
    #{initiator := X, kind := Kind} = P,
    case Kind of
        passthrough -> settle(is_t38(OutSdp), X, false, T, M);
        decode -> settle(is_t38(OutSdp), X, true, T, M);
        force -> settle(is_t38(AnswerSdp), X, true, T, M);
        stop -> end_t38(T, M)
    end;
answered(_Y, _AnswerSdp, _OutSdp, M) ->
    M.

settle(true, X, Gw, T, M) ->
    M1 = M#{t38 := T#{active := true, gateway := Gw, pending := undefined}},
    chappe_sip_b2b_media:event(
        {t38, active, #{initiator => X, gateway => Gw}}, M1
    ),
    M1;
settle(false, X, _Gw, T, M) ->
    M1 = M#{t38 := T#{pending := undefined}},
    chappe_sip_b2b_media:event(
        {t38, rejected, #{initiator => X, reason => port_zero}}, M1
    ),
    M1.

end_t38(T, M) ->
    M1 = M#{t38 := T#{active := false, gateway := false, pending := undefined}},
    chappe_sip_b2b_media:event({t38, ended}, M1),
    M1.

-spec rejected(
    chappe_sip_b2b_media:leg(), term(), chappe_sip_b2b_media:state()
) -> chappe_sip_b2b_media:state().
rejected(_Y, silent, M) ->
    undo(M);
rejected(
    _Y, Reason, #{t38 := #{pending := #{initiator := X, kind := Kind}} = T} = M
) when Kind =:= passthrough; Kind =:= decode; Kind =:= force ->
    M1 = M#{t38 := T#{pending := undefined}},
    chappe_sip_b2b_media:event(
        {t38, rejected, #{initiator => X, reason => Reason}}, M1
    ),
    M1;
rejected(_Y, _Reason, M) ->
    undo(M).

-spec undo(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
undo(#{t38 := T} = M) ->
    M#{t38 := T#{pending := undefined}}.

%% Decide whether a relay answer/error triggers automatic gateway fallback.
-spec fallback_decision(term(), chappe_sip_b2b_media:state()) ->
    {fallback, boolean(), term()} | normal.
fallback_decision({ok, Answer}, M) ->
    case t38_rejected(Answer) andalso can_fallback(M) of
        true -> {fallback, true, {port_zero, Answer}};
        false -> normal
    end;
fallback_decision({error, #chappe_sip_error{status = St}} = Err, M) when
    St =:= 488; St =:= 606
->
    case can_fallback(M) of
        true -> {fallback, false, Err};
        false -> normal
    end;
fallback_decision(_Result, _M) ->
    normal.

can_fallback(#{
    mode := anchor,
    session := S,
    t38 := #{
        mode := gateway, fallback := true, pending := #{kind := passthrough}
    }
}) when S =/= undefined ->
    true;
can_fallback(_) ->
    false.

%% Prepare the gateway-decode audio offer from M0's pending passthrough offer
%% (bumping o= version when BumpVer is true after a port-0 200 OK).
-spec fallback_offer(boolean(), chappe_sip_b2b_media:state()) ->
    {ok, chappe_sip_b2b_media:leg(), binary()} | error.
fallback_offer(_BumpVer, #{t38 := #{pending := #{initiator := X, offer := O}}}) ->
    {ok, X, O};
fallback_offer(_BumpVer, _M) ->
    error.

-spec error_status(term()) -> term().
error_status({error, #chappe_sip_error{status = St}}) -> St;
error_status(_Other) -> 500.

%% Whether an SDP carries a live RTP audio/video stream whose transport
%% profile and WebRTC flag should update the leg's remembered RTP profile.
-spec keep_proto(binary()) -> boolean().
keep_proto(<<>>) ->
    false;
keep_proto(Sdp) ->
    {_, Media} = chappe_sip_sdp:parse(Sdp),
    lists:any(
        fun(#{port := Port, proto := Proto}) ->
            Port =/= 0 andalso binary:match(Proto, <<"RTP">>) =/= nomatch
        end,
        Media
    ).

%% Update leg's remembered WebRTC flag and RTP transport profile only when
%% Sdp carries a live RTP stream (pure UDPTL T.38 or port-0 rejected image
%% SDPs must not overwrite an audio/SRTP/WebRTC leg's profile).
-spec seen(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> chappe_sip_b2b_media:state().
seen(_Leg, <<>>, M) ->
    M;
seen(Leg, Sdp, #{webrtc := W, proto := Protos} = M) ->
    case keep_proto(Sdp) of
        true ->
            M#{
                webrtc := W#{Leg => chappe_sip_sdp:webrtc(Sdp)},
                proto := Protos#{Leg => live_proto(Sdp)}
            };
        false ->
            M
    end.

live_proto(Sdp) ->
    case
        [
            P
         || #{port := Port, proto := P} <- element(
                2, chappe_sip_sdp:parse(Sdp)
            ),
            Port =/= 0
        ]
    of
        [P | _] -> P;
        [] -> undefined
    end.

%% Relay {answer, X, Res} or {t38_gateway, X, Res, Orig} step.
-spec relay_step(
    {answer, chappe_sip_b2b_media:leg(), chappe_sip_res:res()}
    | {t38_gateway, chappe_sip_b2b_media:leg(), chappe_sip_res:res(), term()},
    term(),
    binary(),
    chappe_sip_b2b_media:state()
) ->
    {done, chappe_sip_b2b_media:state()}
    | {spawn, term(), binary(), chappe_sip_b2b_media:state()}.
relay_step({answer, X, Res}, Result, PeerLast, M) ->
    case fallback_decision(Result, M) of
        {fallback, Bump, Orig} ->
            try_gateway(X, Res, Bump, Orig, PeerLast, M);
        normal ->
            finish_relay(X, Res, Result, PeerLast, M)
    end;
relay_step({t38_gateway, X, Res, Orig}, Result, PeerLast, M) ->
    relay_gateway(X, Res, Orig, Result, {PeerLast, M}).

relay_gateway(X, Res, _Orig, {ok, Answer}, {_PeerLast, M}) ->
    {done, finish_answer(other(X), Answer, Res, M)};
relay_gateway(X, Res, {port_zero, OrigAns}, _Err, {PeerLast, M}) ->
    M1 = chappe_sip_b2b_media:rejected(other(X), PeerLast, port_zero, M),
    _ = chappe_sip_res:send(Res, 200, chappe_sip_b2b_hdr:sdp_reply(OrigAns)),
    {done, M1};
relay_gateway(X, Res, OrigErr, _Err, {PeerLast, M}) ->
    send_failure(Res, OrigErr),
    {done,
        chappe_sip_b2b_media:rejected(
            other(X), PeerLast, error_status(OrigErr), M
        )}.

finish_relay(X, Res, {ok, Answer}, _PeerLast, M) ->
    {done, finish_answer(other(X), Answer, Res, M)};
finish_relay(X, Res, Error, PeerLast, M) ->
    send_failure(Res, Error),
    {done,
        chappe_sip_b2b_media:rejected(
            other(X), PeerLast, error_status(Error), M
        )}.

finish_answer(Y, Answer, Res, M) ->
    case chappe_sip_b2b_media:answer(Y, Answer, M) of
        {ok, Out, M1} ->
            _ = chappe_sip_res:send(
                Res, 200, chappe_sip_b2b_hdr:sdp_reply(Out)
            ),
            M1;
        {reject, Code} ->
            _ = chappe_sip_res:send(Res, Code, #{}),
            chappe_sip_b2b_media:unanswered(M)
    end.

try_gateway(X, Res, Bump, Orig, PeerLast, M0) ->
    Y = other(X),
    {ok, X, Offer} = fallback_offer(Bump, M0),
    M1 = chappe_sip_b2b_media:rejected(Y, PeerLast, silent, M0),
    case chappe_sip_b2b_media:t38_gateway_offer(X, Offer, M1) of
        {ok, Audio0, M2} ->
            Audio =
                case Bump of
                    true -> chappe_sip_sdp:next_version(Audio0);
                    false -> Audio0
                end,
            {spawn, {t38_gateway, X, Res, Orig}, Audio, M2};
        {reject, _} ->
            relay_gateway(X, Res, Orig, {error, gateway_failed}, {PeerLast, M1})
    end.

-spec send_failure(chappe_sip_res:res(), term()) -> ok.
send_failure(Res, {error, #chappe_sip_error{status = St, reason = Reason}}) when
    St >= 300
->
    _ = chappe_sip_res:send(Res, St, #{reason => Reason}),
    ok;
send_failure(Res, _Other) ->
    _ = chappe_sip_res:send(Res, 500, #{reason => <<"Server Internal Error">>}),
    ok.

other(a) -> b;
other(b) -> a.
