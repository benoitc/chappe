%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc SDP for a chappe_mix conference leg.
%%
%% The mixer speaks the format of its room's rate over plain RTP/AVP: G.711
%% (PCMU or PCMA, static payload types) in an 8 kHz room, L16 at 16000 (RFC
%% 3551 4.5.11, a dynamic payload type) in a 16 kHz one. It takes packets
%% of any size and sends 20 ms ones. This module reads the remote side of a
%% leg out of an SDP (where to send, which format on which payload type,
%% whether RTCP is muxed, the far end's packet time, its telephone-event at
%% the room's clock) and writes the leg's own SDP, as an offer or as an
%% answer to an offer (RFC 3264). Anything else (SRTP, DTLS, other codecs)
%% belongs to rtpengine in front of the mixer.
-module(chappe_sip_media_mix_sdp).

-export([accept_offer/1, accept_offer/2, read_answer/2, read_answer/3]).
-export([answer/2, offer/1, plan/3, leg_sdp/3, leg_rtcp_mode/1, answer_opts/3]).

-export_type([law/0, rate/0, remote/0, local/0, dtmf/0, direction/0, plan/0]).

-export([combine/2]).

%% A leg's format: G.711 at 8 kHz, L16 at 16 or 48 kHz.
-type law() :: ulaw | alaw | l16.
-type rate() :: 8000 | 16000 | 48000.
%% RFC 4733 telephone-event: the payload type and the event codes listed
%% in its fmtp (the DTMF digits 0 to 15 when it has none).
-type dtmf() :: #{pt := 0..127, events := [0..255]}.
%% A leg's direction seen from the room, as chappe_mix takes it, which is
%% also what the mixer's own SDP says.
-type direction() :: sendrecv | sendonly | recvonly | inactive.
%% What a leg needs from the far end's SDP. index is the m-line answered;
%% pt the payload type of the format; ptime the far end's a=ptime (20
%% when it gives none); dtmf its telephone-event at the room's clock, if
%% it has one; rtcp where its RTCP goes when a media-level a=rtcp names it
%% and RTCP is not muxed (RFC 3605).
-type remote() :: #{
    endpoint := {inet:ip_address(), inet:port_number()},
    rtcp := {inet:ip_address(), inet:port_number()} | undefined,
    addrtype := ip4 | ip6,
    law := law(),
    pt := 0..127,
    mux := boolean(),
    mux_only := boolean(),
    ptime := pos_integer(),
    dtmf := dtmf() | undefined,
    direction := direction(),
    index := non_neg_integer()
}.
%% The leg as advertised: address, RTP port, format (and its payload type
%% for L16, default 96), RTCP mux, optional exclusive RTCP mux (RFC 8858,
%% offers only), and the telephone-event payload type to offer or answer on,
%% if any.
-type local() :: #{
    addr := inet:ip_address(),
    port := inet:port_number(),
    law := law(),
    rate => rate(),
    pt => 0..127,
    mux := boolean(),
    mux_only => boolean(),
    dtmf_pt => 0..127,
    direction => direction()
}.

%% What a leg looks like before it exists (plan/3): its format, RTCP mux
%% and direction, the mute the join asks, and either the offer it answers
%% with what that offer says (answer_to, remote, ptime, dtmf, rtcp_remote)
%% or the telephone-event payload type it offers (dtmf_offer).
-type plan() :: #{
    law := law(),
    rate => rate(),
    pt => 0..127,
    mux := boolean(),
    mux_only => boolean(),
    mute := boolean(),
    dir := direction(),
    answer_to => iodata(),
    remote => {inet:ip_address(), inet:port_number()},
    ptime => pos_integer(),
    dtmf => dtmf() | undefined,
    rtcp_remote => {inet:ip_address(), inet:port_number()} | undefined,
    dtmf_offer => 0..127
}.

-define(PROTO, <<"RTP/AVP">>).
%% the telephone-event payload type the mixer offers
-define(DTMF_PT, 101).
%% what the mixer puts in a packet, ms
-define(PTIME, 20).
%% the events the mixer takes (the DTMF digits and flash)
-define(DTMF_EVENTS, <<"0-16">>).
%% the payload type of an L16 leg unless the leg says otherwise
-define(L16_PT, 96).

%% accept_offer/2 for an 8 kHz room.
-spec accept_offer(iodata()) -> {ok, remote()} | {error, term()}.
accept_offer(Sdp) ->
    accept_offer(Sdp, 8000).

%% Pick the leg's format and far end out of an offer, for a room of Rate:
%% the first audio m-line on RTP/AVP with a live port, then at 8000 the
%% first G.711 payload type in the offer's order of preference, at 16000
%% the first whose rtpmap is L16/16000 (mono), and the telephone-event at
%% that clock. A PCMU-only offer to a 16 kHz room is no_common_codec: put
%% rtpengine in front (chappe_sip_media:mixer_params/2). An a=maxptime
%% under 20 ms is refused: the mixer only sends 20 ms packets (RFC 8866 6.5).
-spec accept_offer(iodata(), rate()) -> {ok, remote()} | {error, term()}.
accept_offer(Sdp, Rate) ->
    {SessAddr, Media} = chappe_sip_sdp:parse(Sdp),
    pick(SessAddr, Media, Rate).

%% Read the far end out of the answer to an offer made with Law (l16: in
%% a 16 kHz room): where to send, the payload type it took, whether RTCP
%% mux was accepted (RFC 8035 3.1), and the telephone-event it took, if any.
-spec read_answer(iodata(), law()) ->
    {ok, #{
        endpoint := {inet:ip_address(), inet:port_number()},
        rtcp := {inet:ip_address(), inet:port_number()} | undefined,
        pt := 0..127,
        mux := boolean(),
        dtmf := dtmf() | undefined,
        direction := direction()
    }}
    | {error, term()}.
read_answer(Sdp, Law) ->
    read_answer(Sdp, Law, rate(Law)).

%% read_answer/2 at an explicit room rate (16000 or 48000 for l16).
-spec read_answer(iodata(), law(), rate()) ->
    {ok, #{
        endpoint := {inet:ip_address(), inet:port_number()},
        rtcp := {inet:ip_address(), inet:port_number()} | undefined,
        pt := 0..127,
        mux := boolean(),
        dtmf := dtmf() | undefined,
        direction := direction()
    }}
    | {error, term()}.
read_answer(Sdp, Law, Rate) ->
    {SessAddr, Media} = chappe_sip_sdp:parse(Sdp),
    case pick(SessAddr, Media, Rate) of
        {ok, #{law := Law} = R} ->
            {ok, maps:with([endpoint, rtcp, pt, mux, dtmf, direction], R)};
        {ok, #{law := Other}} ->
            {error, {law_mismatch, Other}};
        {error, _} = Err ->
            Err
    end.

%% Answer Offer for Local: the chosen m-line carries the leg, every other
%% m-line is rejected with port 0, as RFC 3264 6 asks. If Local's IP family
%% differs from the offer's c= network type (RFC 6157 4.1), or if the offer
%% requires exclusive RTCP mux (RFC 8858 4.3) and Local does not enable mux,
%% the chosen m-line is rejected with port 0. Answers never emit
%% a=rtcp-mux-only (RFC 8858 4.3) or unsolicited a=rtcp-mux (RFC 8035 3.1).
-spec answer(iodata(), local()) -> binary().
answer(Offer, #{addr := Addr, mux := LocalMux} = Local) ->
    {_, Media} = chappe_sip_sdp:parse(Offer),
    {ok, #{
        index := Chosen,
        addrtype := OfferFam,
        mux := OfferMux,
        mux_only := OfferMuxOnly
    }} = accept_offer(Offer, local_rate(Local)),
    SameFam = OfferFam =:= chappe_sip_sdp:ip_family(Addr),
    UseMux = OfferMux andalso LocalMux,
    MuxOk = (not OfferMuxOnly) orelse UseMux,
    LocalAns = Local#{mux => UseMux, mux_only => false},
    Lines = lists:map(
        fun
            ({I, _M}) when I =:= Chosen, SameFam, MuxOk ->
                audio(LocalAns, answer);
            ({_I, #{media := Kind, proto := Proto, fmts := Fmts}}) ->
                [<<"m=">>, Kind, <<" 0 ">>, Proto, <<" ">>, first(Fmts), crlf()]
        end,
        lists:enumerate(0, Media)
    ),
    iolist_to_binary([session(Addr), Lines]).

%% The plan of a join's leg in a room of Rate (Opts: the join's sdp, law,
%% mute, direction, local_addr): answering an offer fixes the format and
%% its payload type, RTCP mux, far end and direction (what the offer allows
%% and the join asks, both); offering uses L16 at 16 kHz, else the join's
%% law or Law, and muxes.
-spec plan(map(), rate(), ulaw | alaw) -> {ok, plan()} | {error, term()}.
plan(#{sdp := Offer} = Opts, Rate, _Law) ->
    case accept_offer(Offer, Rate) of
        {ok, #{direction := Dir, addrtype := OfferFam} = R} ->
            case
                check_offer_family(
                    OfferFam, maps:get(local_addr, Opts, undefined)
                )
            of
                ok ->
                    {ok, (maps:with([law, pt, mux, ptime, dtmf], R))#{
                        rate => Rate,
                        rtcp_remote => maps:get(rtcp, R),
                        remote => maps:get(endpoint, R),
                        answer_to => Offer,
                        mute => maps:get(mute, Opts, false),
                        dir => combine(maps:get(direction, Opts, sendrecv), Dir)
                    }};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end;
plan(Opts, Rate, Law) ->
    MuxOnly = is_true(maps:get(mux_only, Opts, false)),
    Mux = MuxOnly orelse is_true(maps:get(mux, Opts, true)),
    {ok,
        maps:merge(offer_codec(Rate, maps:get(law, Opts, Law)), #{
            rate => Rate,
            mux => Mux,
            mux_only => MuxOnly,
            %% offered; the leg takes it when the answer does
            dtmf_offer => ?DTMF_PT,
            mute => maps:get(mute, Opts, false),
            dir => maps:get(direction, Opts, sendrecv)
        })}.

%% Answering a remote offer fixes RTCP mode from the offer; originating an
%% exclusive mux offer (RFC 8858 4.2) opens one mux socket; a fallback-capable
%% or non-mux offer opens an RTP/RTCP pair so a non-mux answer never
%% multiplexes on one port (RFC 8035 3.1).
-spec leg_rtcp_mode(plan()) -> {mux | pair, true | false | only | answer}.
leg_rtcp_mode(#{answer_to := _, mux := true}) -> {mux, answer};
leg_rtcp_mode(#{answer_to := _}) -> {pair, answer};
leg_rtcp_mode(#{mux_only := true}) -> {mux, only};
leg_rtcp_mode(#{mux := true}) -> {pair, true};
leg_rtcp_mode(_) -> {pair, false}.

is_true(true) -> true;
is_true(_) -> false.

%% Convert a parsed answer (read_answer/3) into chappe_mix:set_remote/2
%% options, enforcing RFC 6157 4.1 family matching, RFC 8035 3.1 unsolicited
%% a=rtcp-mux rejection, and RFC 8858 4.4 exclusive mux requirement.
-spec answer_opts(map(), inet:ip_address(), true | false | only | answer) ->
    {ok, map(), direction()} | {error, term()}.
answer_opts(#{mux := false}, _LocalIp, only) ->
    {error, rtcp_mux_required};
answer_opts(#{mux := true}, _LocalIp, false) ->
    {error, unsolicited_rtcp_mux};
answer_opts(
    #{
        endpoint := {EpIp, _} = Ep,
        rtcp := Rtcp,
        mux := AnsMux,
        dtmf := Dtmf,
        direction := Dir
    },
    LocalIp,
    OfferedMux
) ->
    case {chappe_sip_sdp:ip_family(EpIp), chappe_sip_sdp:ip_family(LocalIp)} of
        {Fam, Fam} ->
            Base0 =
                case Rtcp of
                    undefined -> #{remote => Ep};
                    _ -> #{remote => Ep, rtcp_remote => Rtcp}
                end,
            Base =
                case Dtmf of
                    undefined ->
                        Base0;
                    #{pt := Pt, events := Evs} ->
                        Base0#{dtmf_pt => Pt, dtmf_events => Evs}
                end,
            Opts =
                case {OfferedMux, AnsMux} of
                    {true, true} -> Base#{rtcp => mux};
                    _ -> Base
                end,
            {ok, Opts, Dir};
        {RFam, LFam} ->
            {error, {address_family_mismatch, RFam, LFam}}
    end.

%% what the mixer offers: L16 at 16 or 48 kHz, on its payload type, a law at
%% 8 kHz
offer_codec(8000, Law) -> #{law => Law};
offer_codec(_Rate, _Law) -> #{law => l16, pt => ?L16_PT}.

check_offer_family(_OfferFam, undefined) ->
    ok;
check_offer_family(OfferFam, LocalAddr) ->
    case chappe_sip_sdp:ip_family(LocalAddr) of
        OfferFam -> ok;
        LocalFam -> {error, {address_family_mismatch, OfferFam, LocalFam}}
    end.

%% The SDP of a planned leg advertised at Addr and Port: the answer to
%% the offer it answers, or its offer.
-spec leg_sdp(plan(), inet:ip_address(), inet:port_number()) -> binary().
leg_sdp(Plan, Addr, Port) ->
    Local0 = maps:merge(maps:with([pt, rate, mux_only], Plan), #{
        addr => Addr,
        port => Port,
        law => maps:get(law, Plan),
        mux => maps:get(mux, Plan),
        direction => maps:get(dir, Plan)
    }),
    Local =
        case Plan of
            #{dtmf := #{pt := Pt}} -> Local0#{dtmf_pt => Pt};
            #{dtmf_offer := Pt} -> Local0#{dtmf_pt => Pt};
            _ -> Local0
        end,
    case maps:find(answer_to, Plan) of
        {ok, Offer} -> answer(Offer, Local);
        error -> offer(Local)
    end.

%% A one-codec offer for Local: the mixer cannot change a leg's format
%% once it is open, so it offers the one it opened the leg with, and
%% telephone-event at its clock when Local has a dtmf_pt.
-spec offer(local()) -> binary().
offer(#{addr := Addr} = Local) ->
    iolist_to_binary([session(Addr), audio(Local, offer)]).

%% internal: writing

session(Addr) ->
    Id = integer_to_binary(erlang:unique_integer([positive])),
    [
        <<"v=0\r\n">>,
        [<<"o=chappe ">>, Id, <<" 1 ">>, addr_line(Addr), crlf()],
        <<"s=chappe\r\n">>,
        [<<"c=">>, addr_line(Addr), crlf()],
        <<"t=0 0\r\n">>
    ].

audio(#{port := Port, law := Law, mux := Mux} = Local, Role) ->
    Pt = integer_to_binary(maps:get(pt, Local, pt(Law))),
    Rate = local_rate(Local),
    Clock = integer_to_binary(Rate),
    {Fmts, Dtmf} =
        case maps:find(dtmf_pt, Local) of
            {ok, D} ->
                Te = integer_to_binary(D),
                {[Pt, <<" ">>, Te], [
                    [
                        <<"a=rtpmap:">>,
                        Te,
                        <<" telephone-event/">>,
                        Clock,
                        crlf()
                    ],
                    [<<"a=fmtp:">>, Te, <<" ">>, ?DTMF_EVENTS, crlf()]
                ]};
            error ->
                {Pt, []}
        end,
    MuxOnly = Role =:= offer andalso is_true(maps:get(mux_only, Local, false)),
    [
        [<<"m=audio ">>, integer_to_binary(Port), <<" ">>, ?PROTO, <<" ">>],
        [Fmts, crlf()],
        [<<"a=rtpmap:">>, Pt, <<" ">>, encoding(Law), <<"/">>, Clock, crlf()],
        Dtmf,
        [<<"a=ptime:">>, integer_to_binary(ptime(Rate)), crlf()],
        [
            <<"a=">>,
            atom_to_binary(maps:get(direction, Local, sendrecv)),
            crlf()
        ],
        case {Mux, MuxOnly} of
            {true, true} -> <<"a=rtcp-mux\r\na=rtcp-mux-only\r\n">>;
            {true, false} -> <<"a=rtcp-mux\r\n">>;
            {false, _} -> <<>>
        end
    ].

addr_line(Addr) when tuple_size(Addr) =:= 8 ->
    [<<"IN IP6 ">>, inet:ntoa(Addr)];
addr_line(Addr) ->
    [<<"IN IP4 ">>, inet:ntoa(Addr)].

crlf() -> <<"\r\n">>.

first([F | _]) -> F;
first([]) -> <<"0">>.

pt(ulaw) -> 0;
pt(alaw) -> 8;
pt(l16) -> ?L16_PT.

encoding(ulaw) -> <<"PCMU">>;
encoding(alaw) -> <<"PCMA">>;
encoding(l16) -> <<"L16">>.

rate(l16) -> 16000;
rate(_Law) -> 8000.

local_rate(#{rate := Rate}) -> Rate;
local_rate(#{law := Law}) -> rate(Law).

ptime(48000) -> 10;
ptime(_) -> ?PTIME.

%% internal: reading

pick(SessAddr, Media, Rate) ->
    Audio = [
        {I, M}
     || {I, #{media := <<"audio">>, port := P} = M} <- lists:enumerate(
            0, Media
        ),
        P > 0
    ],
    case Audio of
        [] -> {error, no_audio};
        [{I, M} | _] -> pick_stream(I, M, SessAddr, Rate)
    end.

pick_stream(_I, #{proto := Proto}, _SessAddr, _Rate) when Proto =/= ?PROTO ->
    {error, {unsupported_proto, Proto}};
pick_stream(I, #{port := Port} = M, SessAddr, Rate) ->
    Ptime = ptime(Rate),
    case maps:get(maxptime, M, Ptime) < Ptime of
        true ->
            {error, {maxptime, maps:get(maxptime, M)}};
        false ->
            pick_stream_ok(I, Port, M, SessAddr, Rate)
    end.

pick_stream_ok(I, Port, M, SessAddr, Rate) ->
    Mux = maps:get(mux, M, false),
    MuxOnly = maps:get(mux_only, M, false),
    case MuxOnly andalso not Mux of
        true ->
            %% RFC 8858 4.2: a=rtcp-mux-only MUST be accompanied by a=rtcp-mux
            {error, bad_rtcp_mux_only};
        false ->
            pick_stream_codec(I, Port, M, SessAddr, Rate, Mux, MuxOnly)
    end.

pick_stream_codec(I, Port, M, SessAddr, Rate, Mux, MuxOnly) ->
    case codecs(M, Rate) of
        [] ->
            {error, no_common_codec};
        [{Law, Pt} | _] ->
            case chappe_sip_sdp:address(maps:get(addr, M, SessAddr)) of
                {ok, Ip} ->
                    {ok, #{
                        endpoint => {Ip, Port},
                        rtcp => chappe_sip_sdp:rtcp_address(M, Ip),
                        addrtype => chappe_sip_sdp:ip_family(Ip),
                        law => Law,
                        pt => Pt,
                        mux => Mux,
                        mux_only => MuxOnly,
                        ptime => maps:get(ptime, M, ?PTIME),
                        dtmf => dtmf(M, Rate),
                        direction => room_side(maps:get(dir, M, sendrecv)),
                        index => I
                    }};
                error ->
                    {error, no_connection_address}
            end
    end.

%% The formats of the m-line the room's rate can take, in the offer's
%% order: G.711 by its static payload type at 8000, L16 at 16000/48000
%% (mono) by its rtpmap. Under a=rtcp-mux, payload types 64..95 are
%% excluded (RFC 5761 4).
codecs(#{fmts := Fmts}, 8000) ->
    [{L, Pt} || F <- Fmts, {L, Pt} <- [law(F)], L =/= undefined];
codecs(#{fmts := Fmts} = M, Rate) when Rate =:= 16000; Rate =:= 48000 ->
    Maps = maps:get(rtpmap, M, #{}),
    Mux = maps:get(mux, M, false),
    [
        {l16, Pt}
     || F <- Fmts,
        chappe_sip_sdp:split_codec(maps:get(F, Maps, <<>>)) =:=
            {<<"l16">>, Rate, 1},
        Pt <- [payload_type(F)],
        Pt =/= undefined,
        not (Mux andalso chappe_sip_sdp:rtcp_mux_conflict(Pt))
    ].

%% The far end's direction seen from the room: what it only sends, the
%% room only takes.
room_side(sendonly) -> recvonly;
room_side(recvonly) -> sendonly;
room_side(Dir) -> Dir.

%% What both sides allow: the room sends only when both say it may, and
%% takes only when both say it may.
-spec combine(direction(), direction()) -> direction().
combine(A, B) ->
    direction(sends(A) andalso sends(B), takes(A) andalso takes(B)).

sends(D) -> D =:= sendrecv orelse D =:= sendonly.
takes(D) -> D =:= sendrecv orelse D =:= recvonly.

direction(true, true) -> sendrecv;
direction(true, false) -> sendonly;
direction(false, true) -> recvonly;
direction(false, false) -> inactive.

%% The first telephone-event at the room's clock among the m-line's
%% formats (RFC 4733 2.4: its rate is the unit of its timestamps and
%% durations, so it must be the audio's).
dtmf(#{fmts := Fmts} = M, Rate) ->
    Maps = maps:get(rtpmap, M, #{}),
    Mux = maps:get(mux, M, false),
    Want = <<"telephone-event/", (integer_to_binary(Rate))/binary>>,
    Candidates = [
        Pt
     || F <- Fmts,
        string:lowercase(maps:get(F, Maps, <<>>)) =:= Want,
        Pt <- [payload_type(F)],
        Pt =/= undefined,
        not (Mux andalso chappe_sip_sdp:rtcp_mux_conflict(Pt))
    ],
    case Candidates of
        [Pt | _] ->
            #{
                pt => Pt,
                events => events(
                    maps:find(integer_to_binary(Pt), maps:get(fmtp, M, #{}))
                )
            };
        [] ->
            undefined
    end.

payload_type(F) ->
    case string:to_integer(F) of
        {Pt, <<>>} when is_integer(Pt), Pt >= 0, Pt =< 127 -> Pt;
        _ -> undefined
    end.

%% An events list, e.g. "0-15,32,36-37" (RFC 4733 7.1.1); no fmtp means
%% the DTMF digits 0 to 15 (2.5.1.1). Codes outside 0..255 and anything
%% that does not parse are left out.
events(error) ->
    lists:seq(0, 15);
events({ok, V}) ->
    lists:usort(
        lists:append([
            range(binary:split(string:trim(Item), <<"-">>))
         || Item <- binary:split(V, <<",">>, [global, trim_all])
        ])
    ).

range([A, B]) ->
    case {code(A), code(B)} of
        {X, Y} when is_integer(X), is_integer(Y), X =< Y -> lists:seq(X, Y);
        _ -> []
    end;
range([A]) ->
    case code(A) of
        X when is_integer(X) -> [X];
        _ -> []
    end;
range(_) ->
    [].

code(Bin) ->
    case string:to_integer(string:trim(Bin)) of
        {N, <<>>} when is_integer(N), N >= 0, N =< 255 -> N;
        _ -> undefined
    end.

law(<<"0">>) -> {ulaw, 0};
law(<<"8">>) -> {alaw, 8};
law(_) -> {undefined, undefined}.
