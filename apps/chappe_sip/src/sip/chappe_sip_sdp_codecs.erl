%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc SDP codec inspection and rewriting helpers (RFC 3264 6.1, RFC 3551 6),
%% split out of chappe_sip_sdp.
-module(chappe_sip_sdp_codecs).

-export([answered/2, codecs/2, formats/1, split_codec/1, prefer_wideband/1]).

-spec answered(binary(), binary()) -> binary().
answered(Offer, Answer) ->
    {_, Answered} = chappe_sip_sdp:sections(Answer),
    with_media(fun(Offered) -> cut_media(Offered, Answered) end, Offer).

-spec codecs(iodata(), binary()) -> [binary()].
codecs(Sdp, Kind) ->
    {_, Sections} = chappe_sip_sdp:sections(Sdp),
    MLine = <<"m=", Kind/binary>>,
    Named = lists:append([
        section_codecs(Fmts, Lines)
     || [M | Lines] <- Sections,
        [K, Port, Proto | Fmts] <- [chappe_sip_sdp:words(M)],
        K =:= MLine,
        Port =/= <<"0">>,
        rtp(Proto)
    ]),
    [Name || {_Codec, Name} <- lists:uniq(fun({C, _}) -> C end, Named)].

-spec formats([binary()]) ->
    [{binary(), {binary(), non_neg_integer(), pos_integer()}}].
formats([M | Lines]) ->
    case chappe_sip_sdp:words(M) of
        [_Kind, _Port, _Proto | Fmts] ->
            Written = written(Lines),
            [
                {F, split_codec(Name)}
             || F <- Fmts,
                Name <- [maps:get(F, Written, static(F))],
                Name =/= undefined
            ];
        _ ->
            []
    end;
formats([]) ->
    [].

-spec split_codec(binary()) -> {binary(), non_neg_integer(), pos_integer()}.
split_codec(Codec) ->
    Parts = binary:split(
        chappe_sip_lib:lower(chappe_sip_lib:trim(Codec)), <<"/">>, [global]
    ),
    case Parts of
        [Name] ->
            {Name, 8000, 1};
        [Name, Rate] ->
            {Name, chappe_sip_lib:to_int(Rate, 0), 1};
        [Name, Rate, Channels | _] ->
            {Name, chappe_sip_lib:to_int(Rate, 0),
                max(1, chappe_sip_lib:to_int(Channels, 1))}
    end.

-spec prefer_wideband(binary()) -> binary().
prefer_wideband(Sdp) ->
    with_media(fun(Media) -> [wideband_first(S) || S <- Media] end, Sdp).

%% ---- internal ----

with_media(F, Sdp) ->
    {Session, Media} = chappe_sip_sdp:sections(Sdp),
    case F(Media) of
        Media ->
            Sdp;
        New ->
            Eol = eol(Sdp),
            iolist_to_binary([[L, Eol] || L <- Session ++ lists:append(New)])
    end.

eol(Sdp) ->
    case binary:match(Sdp, <<"\r\n">>) of
        nomatch -> <<"\n">>;
        _ -> <<"\r\n">>
    end.

mline(Kind, Port, Proto, Fmts) ->
    iolist_to_binary(lists:join(<<" ">>, [Kind, Port, Proto | Fmts])).

cut_media([O | Os], [A | As]) -> [cut_section(O, A) | cut_media(Os, As)];
cut_media(Os, []) -> Os;
cut_media([], _As) -> [].

cut_section([MO | Lines] = O, [MA | ALines]) ->
    case {chappe_sip_sdp:words(MO), chappe_sip_sdp:words(MA)} of
        {[Kind, Port, Proto | Fmts], [_, APort, _ | AFmts]} when
            APort =/= <<"0">>
        ->
            Codecs = [codec(F, rtpmaps(ALines)) || F <- AFmts],
            Maps = rtpmaps(Lines),
            Keep = [F || F <- Fmts, lists:member(codec(F, Maps), Codecs)],
            Media = lists:any(fun(F) -> media(codec(F, Maps)) end, Keep),
            case rtp(Proto) andalso Media andalso Keep =/= Fmts of
                true ->
                    Gone = Fmts -- Keep,
                    [
                        mline(Kind, Port, Proto, Keep)
                        | [L || L <- Lines, not lists:member(fmt_of(L), Gone)]
                    ];
                false ->
                    O
            end;
        _ ->
            O
    end.

rtp(Proto) ->
    binary:match(Proto, <<"RTP">>) =/= nomatch.

media(<<"telephone-event/", _/binary>>) -> false;
media(<<"cn/", _/binary>>) -> false;
media(_Codec) -> true.

fmt_of(<<"a=rtpmap:", V/binary>>) -> first_word(V);
fmt_of(<<"a=fmtp:", V/binary>>) -> first_word(V);
fmt_of(<<"a=rtcp-fb:", V/binary>>) -> first_word(V);
fmt_of(_Line) -> undefined.

first_word(V) ->
    hd(binary:split(V, <<" ">>)).

written(Lines) ->
    maps:from_list([
        {Fmt, string:trim(Enc)}
     || <<"a=rtpmap:", V/binary>> <- Lines,
        [Fmt, Enc] <- [binary:split(V, <<" ">>)]
    ]).

rtpmaps(Lines) ->
    maps:map(fun(_Fmt, Enc) -> encoding(Enc) end, written(Lines)).

encoding(Enc) ->
    case binary:split(string:lowercase(string:trim(Enc)), <<"/">>, [global]) of
        [Name, Rate, <<"1">>] -> <<Name/binary, "/", Rate/binary>>;
        Parts -> iolist_to_binary(lists:join(<<"/">>, Parts))
    end.

codec(Fmt, Maps) ->
    case {Maps, static(Fmt)} of
        {#{Fmt := Codec}, _} -> Codec;
        {#{}, undefined} -> {pt, Fmt};
        {#{}, Name} -> encoding(rated(split_codec(Name)))
    end.

rated({Name, Rate, Channels}) ->
    iolist_to_binary([
        Name, $/, integer_to_binary(Rate), $/, integer_to_binary(Channels)
    ]).

static(<<"0">>) -> <<"PCMU">>;
static(<<"3">>) -> <<"GSM">>;
static(<<"4">>) -> <<"G723">>;
static(<<"8">>) -> <<"PCMA">>;
static(<<"9">>) -> <<"G722">>;
static(<<"10">>) -> <<"L16/44100/2">>;
static(<<"11">>) -> <<"L16/44100">>;
static(<<"13">>) -> <<"CN">>;
static(<<"18">>) -> <<"G729">>;
static(_Fmt) -> undefined.

wideband_first([M | Lines] = Section) ->
    case chappe_sip_sdp:words(M) of
        [<<"m=audio">> = Kind, Port, Proto | Fmts] when Port =/= <<"0">> ->
            Wide = [F || {F, Codec} <- formats(Section), wideband(Codec)],
            case rtp(Proto) andalso Wide ++ (Fmts -- Wide) of
                false ->
                    Section;
                Fmts ->
                    Section;
                Order ->
                    [mline(Kind, Port, Proto, Order) | Lines]
            end;
        _ ->
            Section
    end.

wideband({<<"opus">>, _Rate, _Channels}) -> true;
wideband({<<"g722">>, _Rate, _Channels}) -> true;
wideband({<<"l16">>, Rate, _Channels}) -> Rate >= 16000;
wideband(_Codec) -> false.

section_codecs(Fmts, Lines) ->
    Written = written(Lines),
    Maps = rtpmaps(Lines),
    [
        {codec(F, Maps), Name}
     || F <- Fmts,
        Name <- [maps:get(F, Written, static(F))],
        Name =/= undefined
    ].
