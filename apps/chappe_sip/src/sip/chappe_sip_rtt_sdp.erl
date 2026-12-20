%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc RFC 4103 Real-Time Text (`m=text', `t140/1000' + `red/1000') SDP
%% inspection, offer generation, and answer negotiation for SIP calls.
-module(chappe_sip_rtt_sdp).

-export([is_rtt/1, parse_offer/1, build_section/1, build_answer/2]).

-export_type([offer/0]).

-type offer() :: #{
    port := 1..65535,
    ip := inet:ip_address(),
    proto := binary(),
    t140_pt := 96..127,
    red_pt := 96..127 | undefined,
    redundancy := 0..5,
    cps := pos_integer(),
    dir := sendrecv | sendonly | recvonly | inactive,
    mux := boolean(),
    mux_only := boolean()
}.

%% Whether Sdp carries a live (`port =/= 0') `m=text' stream offering T.140.
-spec is_rtt(iodata()) -> boolean().
is_rtt(<<>>) ->
    false;
is_rtt(Sdp) ->
    case parse_offer(Sdp) of
        {ok, _} -> true;
        {error, _} -> false
    end.

%% Parse the first live RFC 4103 `m=text' section of Sdp.
-spec parse_offer(iodata()) -> {ok, offer()} | {error, no_rtt | bad_address}.
parse_offer(<<>>) ->
    {error, no_rtt};
parse_offer(Sdp) ->
    {SessAddr, Media} = chappe_sip_sdp:parse(Sdp),
    case find_text(Media) of
        {ok, #{port := Port, proto := Proto, dir := Dir} = M} ->
            case resolve_ip(maps:get(addr, M, SessAddr)) of
                {ok, Ip} ->
                    build_parsed(M, Ip, Port, Proto, Dir);
                error ->
                    {error, bad_address}
            end;
        error ->
            {error, no_rtt}
    end.

%% Build an `m=text' media section (list of SDP lines, no CRLF) from Opts:
%%   port        => 0..65535 (required)
%%   proto       => binary() (default <<"RTP/AVP">>)
%%   t140_pt     => 96..127 (default 98)
%%   red_pt      => 96..127 | undefined (default 100)
%%   redundancy  => 0..5 (default 2)
%%   cps         => pos_integer() (default 30)
%%   dir         => sendrecv | sendonly | recvonly | inactive (default sendrecv)
-spec build_section(map()) -> [binary()].
build_section(#{port := 0} = Opts) ->
    Proto = maps:get(proto, Opts, <<"RTP/AVP">>),
    T140 = integer_to_binary(maps:get(t140_pt, Opts, 98)),
    [<<"m=text 0 ", Proto/binary, " ", T140/binary>>];
build_section(#{port := Port} = Opts) ->
    Proto = maps:get(proto, Opts, <<"RTP/AVP">>),
    T140Pt = maps:get(t140_pt, Opts, 98),
    RedPt = maps:get(red_pt, Opts, 100),
    Red = maps:get(redundancy, Opts, 2),
    Cps = maps:get(cps, Opts, 30),
    Dir = dir_bin(maps:get(dir, Opts, sendrecv)),
    T140 = integer_to_binary(T140Pt),
    PortBin = integer_to_binary(Port),
    CpsLine =
        <<"a=fmtp:", T140/binary, " cps=", (integer_to_binary(Cps))/binary>>,
    T140Map = <<"a=rtpmap:", T140/binary, " t140/1000">>,
    DirLine = <<"a=", Dir/binary>>,
    MuxLines = mux_lines(
        is_true(maps:get(mux, Opts, false)),
        is_true(maps:get(mux_only, Opts, false))
    ),
    case RedPt of
        undefined ->
            [
                <<"m=text ", PortBin/binary, " ", Proto/binary, " ",
                    T140/binary>>,
                T140Map,
                CpsLine,
                DirLine
                | MuxLines
            ];
        _ ->
            RedBin = integer_to_binary(RedPt),
            Fmtp = iolist_to_binary(
                lists:join(<<"/">>, lists:duplicate(Red + 1, T140))
            ),
            [
                <<"m=text ", PortBin/binary, " ", Proto/binary, " ",
                    RedBin/binary, " ", T140/binary>>,
                T140Map,
                <<"a=rtpmap:", RedBin/binary, " red/1000">>,
                <<"a=fmtp:", RedBin/binary, " ", Fmtp/binary>>,
                CpsLine,
                DirLine
                | MuxLines
            ]
    end.

mux_lines(true, true) -> [<<"a=rtcp-mux">>, <<"a=rtcp-mux-only">>];
mux_lines(true, false) -> [<<"a=rtcp-mux">>];
mux_lines(false, _) -> [].

is_true(true) -> true;
is_true(_) -> false.

%% Negotiate an `m=text' SDP answer against an incoming Offer, answering with
%% LocalPort (and optional `cps', `redundancy', `dir', `mux' caps). Preserves
%% the offerer's dynamic payload types for `t140' and `red' per RFC 3264 6.1.
%% Emits a=rtcp-mux only when both offer and local accept it (RFC 8035 3.1),
%% never emits a=rtcp-mux-only in answers, and rejects an a=rtcp-mux-only
%% offer with port 0 when RTCP mux is not accepted (RFC 8858 4.2, 4.3).
-spec build_answer(offer(), map()) -> [binary()].
build_answer(
    #{
        proto := Proto,
        t140_pt := T140Pt,
        red_pt := OfferRedPt,
        redundancy := OfferRed,
        cps := OfferCps,
        dir := OfferDir
    } = Offer,
    #{port := Port} = LocalOpts
) ->
    OfferMux = is_true(maps:get(mux, Offer, false)),
    OfferMuxOnly = is_true(maps:get(mux_only, Offer, false)),
    UseMux = OfferMux andalso is_true(maps:get(mux, LocalOpts, false)),
    case OfferMuxOnly andalso (not OfferMux orelse not UseMux) of
        true ->
            build_section(#{port => 0, proto => Proto, t140_pt => T140Pt});
        false ->
            UseRed =
                case {OfferRedPt, maps:get(red, LocalOpts, true)} of
                    {undefined, _} -> undefined;
                    {_, false} -> undefined;
                    {RPt, true} -> RPt
                end,
            Red = min(OfferRed, maps:get(redundancy, LocalOpts, 2)),
            Cps = min(OfferCps, maps:get(cps, LocalOpts, 30)),
            Dir = maps:get(dir, LocalOpts, answer_dir(OfferDir)),
            build_section(#{
                port => Port,
                proto => Proto,
                t140_pt => T140Pt,
                red_pt => UseRed,
                redundancy => Red,
                cps => Cps,
                dir => Dir,
                mux => UseMux
            })
    end.

%% ---- internal ----

find_text([]) ->
    error;
find_text([#{media := M, port := P} = Section | Rest]) when P > 0 ->
    case chappe_sip_lib:lower(M) of
        <<"text">> -> {ok, Section};
        _ -> find_text(Rest)
    end;
find_text([_ | Rest]) ->
    find_text(Rest).

build_parsed(M, Ip, Port, Proto, Dir) ->
    Rtpmap = maps:get(rtpmap, M, #{}),
    Fmtp = maps:get(fmtp, M, #{}),
    Fmts = maps:get(fmts, M, []),
    case find_codec_pt(<<"t140">>, Fmts, Rtpmap) of
        {ok, T140Pt} ->
            {RedPt, Red} = parse_red(Fmts, Rtpmap, Fmtp, T140Pt),
            Cps = parse_cps(maps:get(integer_to_binary(T140Pt), Fmtp, <<>>)),
            {ok, #{
                port => Port,
                ip => Ip,
                proto => Proto,
                t140_pt => T140Pt,
                red_pt => RedPt,
                redundancy => Red,
                cps => Cps,
                dir => Dir,
                mux => maps:get(mux, M, false),
                mux_only => maps:get(mux_only, M, false)
            }};
        error ->
            {error, no_rtt}
    end.

find_codec_pt(_Name, [], _Rtpmap) ->
    error;
find_codec_pt(Name, [Fmt | Rest], Rtpmap) ->
    case maps:find(Fmt, Rtpmap) of
        {ok, Enc} ->
            case chappe_sip_sdp:split_codec(Enc) of
                {Name, 1000, _} ->
                    Pt = chappe_sip_lib:to_int(Fmt, -1),
                    case Pt >= 96 andalso Pt =< 127 of
                        true -> {ok, Pt};
                        false -> find_codec_pt(Name, Rest, Rtpmap)
                    end;
                _ ->
                    find_codec_pt(Name, Rest, Rtpmap)
            end;
        error ->
            find_codec_pt(Name, Rest, Rtpmap)
    end.

parse_red(Fmts, Rtpmap, Fmtp, T140Pt) ->
    case find_codec_pt(<<"red">>, Fmts, Rtpmap) of
        {ok, RedPt} ->
            T140Bin = integer_to_binary(T140Pt),
            RedFmtp = maps:get(integer_to_binary(RedPt), Fmtp, <<>>),
            Gens = count_red_gens(RedFmtp, T140Bin),
            {RedPt, min(5, max(0, Gens - 1))};
        error ->
            {undefined, 0}
    end.

count_red_gens(<<>>, _T140Bin) ->
    %% Default RFC 4103 redundancy = 2 (3 generations) if fmtp omitted
    3;
count_red_gens(Val, T140Bin) ->
    Parts = binary:split(string:trim(Val), <<"/">>, [global]),
    case [P || P <- Parts, string:trim(P) =:= T140Bin] of
        [] -> 1;
        Matched -> length(Matched)
    end.

parse_cps(<<>>) ->
    30;
parse_cps(Val) ->
    Parts = binary:split(Val, <<";">>, [global]),
    case
        [
            chappe_sip_lib:to_int(string:trim(V), 30)
         || P <- Parts,
            [K, V] <- [binary:split(string:trim(P), <<"=">>)],
            chappe_sip_lib:lower(string:trim(K)) =:= <<"cps">>
        ]
    of
        [N | _] when N > 0 -> N;
        _ -> 30
    end.

resolve_ip(undefined) -> error;
resolve_ip(Addr) -> chappe_sip_sdp:address(Addr).

answer_dir(sendonly) -> recvonly;
answer_dir(recvonly) -> sendonly;
answer_dir(inactive) -> inactive;
answer_dir(sendrecv) -> sendrecv.

dir_bin(sendrecv) -> <<"sendrecv">>;
dir_bin(sendonly) -> <<"sendonly">>;
dir_bin(recvonly) -> <<"recvonly">>;
dir_bin(inactive) -> <<"inactive">>.
