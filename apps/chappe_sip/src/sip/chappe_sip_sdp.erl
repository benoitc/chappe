%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Reading SDP (RFC 8866) for the SIP side.
%%
%% The few facts the stack takes out of a session description: its
%% connection address and media lines (parse/1), its o= line (an
%% unchanged one means an unchanged session, RFC 3264 8), whether it puts
%% the session on hold (RFC 3264 8.4) and whether it comes from a WebRTC
%% endpoint (DTLS-SRTP with ICE, RFC 8829). rtpengine rewrites SDP; the
%% stack only changes its own offer's direction for a hold (hold/2) and
%% cuts a party's offer to what it was answered with, for a re-offer that
%% party never sees (answered/2), names the codecs an SDP offers in
%% rtpengine's form (codecs/2) and puts an offer's wideband codecs first
%% (prefer_wideband/1).
-module(chappe_sip_sdp).

-export([parse/1, address/1, words/1, rtcp_address/2]).
-export([origin/1, same_version/2, on_hold/1, webrtc/1, connection/1]).
-export([sections/1, join/2, refused/1]).
-export([hold/2, next_version/1]).
-export([set_direction/2, set_directions/3, inactive_audio/1]).
-export([answered/2, codecs/2]).
-export([formats/1, split_codec/1, prefer_wideband/1]).
-export([is_t38/1, t38_rejected/1, t38_params/1]).

-export_type([media/0]).

%% A media line: kind, port, proto and formats, with its own connection
%% address when it has one, its direction, RTCP mux and the a=rtcp,
%% a=rtpmap, a=fmtp, a=ptime and a=maxptime it carries.
-type media() :: #{
    media := binary(),
    port := 0..65535,
    proto := binary(),
    fmts := [binary()],
    dir := sendrecv | sendonly | recvonly | inactive,
    _ => _
}.

%% Whether offer A leaves the session B as it is: the same o= line, so the
%% same version (RFC 3264 8); an SDP without one only when equal.
-spec same_version(binary(), binary()) -> boolean().
same_version(A, B) ->
    case {origin(A), origin(B)} of
        {undefined, _} -> A =:= B;
        {O, O} -> true;
        _ -> false
    end.

%% The session-level lines of an SDP (before the first m= line) and each
%% media section's lines, its m= line first, line ends dropped: what a
%% caller that moves media sections between descriptions works on.
-spec sections(iodata()) -> {[binary()], [[binary()]]}.
sections(Sdp) ->
    {Sess, Rest} = lists:splitwith(fun not_m/1, lines(Sdp)),
    {Sess, media_sections(Rest, [])}.

not_m(<<"m=", _/binary>>) -> false;
not_m(_) -> true.

lines(Sdp) ->
    binary:split(iolist_to_binary(Sdp), [<<"\r\n">>, <<"\n">>], [
        global, trim_all
    ]).

media_sections([], Acc) ->
    lists:reverse(Acc);
media_sections([M | Rest], Acc) ->
    {Own, Next} = lists:splitwith(fun not_m/1, Rest),
    media_sections(Next, [[M | Own] | Acc]).

%% RFC 3264 6: a media section refused in an answer: its m= line with port
%% 0, the rest of the line as offered.
-spec refused([binary()]) -> [binary()].
refused([<<"m=", Rest/binary>> | _]) ->
    case words(Rest) of
        [Kind, _Port | More] ->
            [iolist_to_binary(["m=", lists:join(" ", [Kind, <<"0">> | More])])];
        _ ->
            [<<"m=audio 0 RTP/AVP 0">>]
    end.

%% The SDP of session lines and media sections, CRLF line ends.
-spec join([binary()], [[binary()]]) -> binary().
join(Sess, Media) ->
    iolist_to_binary([[L, <<"\r\n">>] || L <- Sess ++ lists:append(Media)]).

%% The o= line without its "o=", or undefined.
-spec origin(iodata()) -> binary() | undefined.
origin(Sdp) ->
    case
        re:run(Sdp, <<"^o=([^\r\n]*)">>, [
            multiline, {capture, all_but_first, binary}
        ])
    of
        {match, [O]} -> O;
        nomatch -> undefined
    end.

%% RFC 3264 8.4: a session is on hold when none of its live streams
%% (a port other than 0) receives: each is sendonly or inactive. A session
%% with no live stream is not on hold.
-spec on_hold(iodata()) -> boolean().
on_hold(Sdp) ->
    {_, Media} = parse(Sdp),
    case [Dir || #{port := P, dir := Dir} <- Media, P =/= 0] of
        [] ->
            false;
        Dirs ->
            lists:all(fun(D) -> D =:= sendonly orelse D =:= inactive end, Dirs)
    end.

%% A WebRTC endpoint: a SAVPF profile (UDP/TLS/RTP/SAVPF, RTP/SAVPF) or
%% ICE candidates in the offer.
-spec webrtc(iodata()) -> boolean().
webrtc(Sdp0) ->
    Sdp = iolist_to_binary(Sdp0),
    {_, Media} = parse(Sdp),
    binary:match(Sdp, <<"a=ice-ufrag:">>) =/= nomatch orelse
        lists:any(
            fun(#{proto := Proto}) ->
                binary:match(Proto, <<"SAVPF">>) =/= nomatch
            end,
            Media
        ).

%% The address media goes to: the session c= line, else the first media
%% one. undefined when there is none or it is not an IP literal.
-spec connection(iodata()) -> inet:ip_address() | undefined.
connection(Sdp) ->
    {Sess, Media} = parse(Sdp),
    Addrs = [Sess | [maps:get(addr, M, undefined) || M <- Media]],
    case [Ip || A <- Addrs, A =/= undefined, {ok, Ip} <- [address(A)]] of
        [Ip | _] -> Ip;
        [] -> undefined
    end.

%% An IP literal out of SDP text.
-spec address(binary() | undefined) -> {ok, inet:ip_address()} | error.
address(Bin) ->
    chappe_sip_net:address(Bin).

%% Where a media line of parse/1 wants its RTCP when its a=rtcp names it
%% (RFC 3605): that port, at the attribute's address or else Ip, the
%% media's. undefined when RTCP is muxed (RFC 5761), without an a=rtcp or
%% with one that does not parse.
-spec rtcp_address(media(), inet:ip_address()) ->
    {inet:ip_address(), inet:port_number()} | undefined.
rtcp_address(#{mux := true}, _Ip) ->
    undefined;
rtcp_address(#{rtcp := V}, Ip) ->
    case words(V) of
        [P] -> rtcp_port(P, {ok, Ip});
        [P, <<"IN">>, _Family, Addr | _] -> rtcp_port(P, address(Addr));
        _ -> undefined
    end;
rtcp_address(_M, _Ip) ->
    undefined.

rtcp_port(P, {ok, Ip}) ->
    case string:to_integer(P) of
        {N, <<>>} when is_integer(N), N > 0, N =< 65535 -> {Ip, N};
        _ -> undefined
    end;
rtcp_port(_P, error) ->
    undefined.

%% {SessionAddress, [Media]} where each media is #{media, port, proto,
%% fmts, dir, addr (when it has its own c=), mux, rtcp, rtpmap, fmtp,
%% ptime, maxptime}.
-spec parse(iodata()) -> {binary() | undefined, [media()]}.
parse(Sdp) ->
    Lines = lines(Sdp),
    {Sess, Rev} = lists:foldl(fun line/2, {undefined, []}, Lines),
    %% a session-level direction holds for the m-lines without their own
    SessDir = session_dir(Lines),
    {Sess, [maps:merge(#{dir => SessDir}, M) || M <- lists:reverse(Rev)]}.

%% the last direction before the first m= line, as hold/2 reads it
session_dir(Lines) ->
    {Sess, _} = lists:splitwith(fun not_m/1, Lines),
    case [D || L <- Sess, D <- [dir_attr(L)], D =/= undefined] of
        [] -> sendrecv;
        Dirs -> lists:last(Dirs)
    end.

dir_attr(<<"a=sendrecv">>) -> sendrecv;
dir_attr(<<"a=sendonly">>) -> sendonly;
dir_attr(<<"a=recvonly">>) -> recvonly;
dir_attr(<<"a=inactive">>) -> inactive;
dir_attr(_) -> undefined.

line(<<"m=", Rest/binary>>, {Sess, Media}) ->
    case words(Rest) of
        [Kind, Port, Proto | Fmts] ->
            M = #{
                media => Kind,
                port => port(Port),
                proto => Proto,
                fmts => Fmts
            },
            {Sess, [M | Media]};
        _ ->
            {Sess, Media}
    end;
line(<<"c=", Rest/binary>>, {Sess, Media}) ->
    case {conn_addr(Rest), Media} of
        {undefined, _} -> {Sess, Media};
        {Addr, []} -> {Addr, Media};
        {Addr, [M | Ms]} -> {Sess, [M#{addr => Addr} | Ms]}
    end;
line(<<"a=rtcp-mux", _/binary>>, {Sess, [M | Ms]}) ->
    {Sess, [M#{mux => true} | Ms]};
line(<<"a=", _/binary>> = L, {Sess, [M | Ms]}) when
    L =:= <<"a=sendrecv">>;
    L =:= <<"a=sendonly">>;
    L =:= <<"a=recvonly">>;
    L =:= <<"a=inactive">>
->
    {Sess, [M#{dir => dir_attr(L)} | Ms]};
line(<<"a=rtcp:", V/binary>>, {Sess, [M | Ms]}) ->
    %% media level only: RFC 3605 2.1 forbids it at session level
    {Sess, [M#{rtcp => V} | Ms]};
line(<<"a=rtpmap:", V/binary>>, {Sess, [M | Ms]}) ->
    {Sess, [put_fmt(rtpmap, V, M) | Ms]};
line(<<"a=fmtp:", V/binary>>, {Sess, [M | Ms]}) ->
    {Sess, [put_fmt(fmtp, V, M) | Ms]};
line(<<"a=ptime:", V/binary>>, {Sess, [M | Ms]}) ->
    {Sess, [put_ms(ptime, V, M) | Ms]};
line(<<"a=maxptime:", V/binary>>, {Sess, [M | Ms]}) ->
    {Sess, [put_ms(maxptime, V, M) | Ms]};
line(_Other, Acc) ->
    Acc.

%% a=rtpmap:<fmt> <rest> and a=fmtp:<fmt> <rest>, kept by format.
put_fmt(Key, V, M) ->
    case binary:split(V, <<" ">>) of
        [Fmt, Rest] ->
            M#{Key => maps:put(Fmt, string:trim(Rest), maps:get(Key, M, #{}))};
        _ ->
            M
    end.

%% A packet time in ms; RFC 8866 (6.4, 6.5) allows a fraction, rounded here.
put_ms(Key, V, M) ->
    case string:to_float(V) of
        {F, _} when is_float(F), F > 0 ->
            M#{Key => max(1, round(F))};
        _ ->
            case string:to_integer(V) of
                {N, _} when is_integer(N), N > 0 -> M#{Key => N};
                _ -> M
            end
    end.

conn_addr(Rest) ->
    case words(Rest) of
        [<<"IN">>, _Family, Addr | _] ->
            %% a multicast c= may carry /ttl; unicast is what a leg uses
            hd(binary:split(Addr, <<"/">>));
        _ ->
            undefined
    end.

%% The words of an SDP value.
-spec words(binary()) -> [binary()].
words(Bin) ->
    binary:split(Bin, <<" ">>, [global, trim_all]).

port(Bin) ->
    %% m=<media> <port>/<count>: only the base port matters for one leg
    case string:to_integer(Bin) of
        {N, _} when is_integer(N), N >= 0, N =< 65535 -> N;
        _ -> 0
    end.

%% RFC 3261 14.1 (RFC 3264 8): a new offer built from our last session
%% description carries the next o= session version
-spec next_version(binary()) -> binary().
next_version(Sdp) ->
    case
        re:run(Sdp, "^(o=\\S+ \\S+ )([0-9]+)", [
            multiline, {capture, [1, 2], index}
        ])
    of
        {match, [{S, L}, {VS, VL}]} ->
            V = binary_to_integer(binary:part(Sdp, VS, VL)),
            <<
                (binary:part(Sdp, 0, S))/binary,
                (binary:part(Sdp, S, L))/binary,
                (integer_to_binary(V + 1))/binary,
                (binary:part(Sdp, VS + VL, byte_size(Sdp) - VS - VL))/binary
            >>;
        nomatch ->
            Sdp
    end.

%% RFC 3264 8.4: hold moves every live stream to sendonly
%% (or inactive when it was recvonly); unhold reverses that. Each m= section
%% gets its own direction attribute, so a session-level one is folded into
%% them. A rejected stream (port 0) is left alone.
-spec hold(binary(), boolean()) -> binary().
hold(Sdp, Hold) ->
    Eol = eol(Sdp),
    {Session, Medias} = sections(Sdp),
    SessDir = sdp_direction(Session, <<"sendrecv">>),
    Out =
        case Medias of
            [] ->
                set_direction(Session, hold_direction(SessDir, Hold));
            _ ->
                [L || L <- Session, not is_direction(L)] ++
                    lists:append([
                        media_hold(M, SessDir, Hold)
                     || M <- Medias
                    ])
        end,
    iolist_to_binary([[L, Eol] || L <- Out]).

media_hold([M | _] = Section, SessDir, Hold) ->
    case binary:split(M, <<" ">>, [global]) of
        [_, <<"0">> | _] ->
            Section;
        _ ->
            Dir = sdp_direction(Section, SessDir),
            set_direction(Section, hold_direction(Dir, Hold))
    end.

hold_direction(<<"sendrecv">>, true) -> <<"sendonly">>;
hold_direction(<<"recvonly">>, true) -> <<"inactive">>;
hold_direction(<<"sendonly">>, false) -> <<"sendrecv">>;
hold_direction(<<"inactive">>, false) -> <<"recvonly">>;
hold_direction(Dir, _Hold) -> Dir.

sdp_direction(Lines, Default) ->
    case [D || <<"a=", D/binary>> <- Lines, is_direction(<<"a=", D/binary>>)] of
        [] -> Default;
        Dirs -> lists:last(Dirs)
    end.

is_direction(<<"a=", D/binary>>) ->
    lists:member(D, [
        <<"sendrecv">>, <<"sendonly">>, <<"recvonly">>, <<"inactive">>
    ]);
is_direction(_) ->
    false.

%% The lines of a section (or a session) with its direction attribute
%% replaced in place by a=Dir, or a=Dir added when it has none.
-spec set_direction([binary()], binary()) -> [binary()].
set_direction(Lines, Dir) ->
    Attr = <<"a=", Dir/binary>>,
    case lists:any(fun is_direction/1, Lines) of
        true ->
            {Out, _} = lists:mapfoldl(
                fun(L, Done) ->
                    case is_direction(L) of
                        true when not Done -> {[Attr], true};
                        true -> {[], Done};
                        false -> {[L], Done}
                    end
                end,
                false,
                Lines
            ),
            lists:append(Out);
        false ->
            Lines ++ [Attr]
    end.

%% The live audio m-lines of an SDP (a port other than 0) that are
%% inactive, a session-level direction counted, numbered from 1 as
%% sections/1 (and set_directions/3) number them: an m= line too short to
%% parse still counts.
-spec inactive_audio(iodata()) -> [pos_integer()].
inactive_audio(Sdp) ->
    {Sess, Media} = sections(Sdp),
    SessDir = sdp_direction(Sess, <<"sendrecv">>),
    [
        N
     || {N, [M | _] = Section} <- lists:enumerate(Media),
        live_audio(M),
        sdp_direction(Section, SessDir) =:= <<"inactive">>
    ].

live_audio(<<"m=", Rest/binary>>) ->
    case words(Rest) of
        [<<"audio">>, Port | _] -> port(Port) =/= 0;
        _ -> false
    end.

%% The SDP with its m-lines Ns (numbered from 1) given direction Dir
%% (set_direction/2), the others and the session lines as they were;
%% CRLF line ends.
-spec set_directions(iodata(), [pos_integer()], binary()) -> binary().
set_directions(Sdp, Ns, Dir) ->
    {Sess, Media} = sections(Sdp),
    join(Sess, [
        case lists:member(N, Ns) of
            true -> set_direction(Section, Dir);
            false -> Section
        end
     || {N, Section} <- lists:enumerate(Media)
    ]).

%% the line end an SDP uses: CRLF, or LF when it has no CRLF
eol(Sdp) ->
    case binary:match(Sdp, <<"\r\n">>) of
        nomatch -> <<"\n">>;
        _ -> <<"\r\n">>
    end.

%% RFC 3264 6.1: the formats of an answer's stream are the ones the
%% offerer sends and receives on it from then on. Offer with each RTP
%% media section cut to the formats its counterpart in Answer (the
%% section at the same place) names, the a=rtpmap, a=fmtp and a=rtcp-fb
%% lines of the others dropped: a re-offer made from the offerer's own
%% SDP, which the offerer never sees, then keeps it on what it was
%% answered with (chappe_sip_b2b_media:offer/4). A format is the same codec
%% in both by its a=rtpmap, case aside and a channel count of 1 the same
%% as none, or without one by its static payload type (RFC 3551 6). A
%% section the answer refused (port 0) or has no counterpart for, or that
%% would keep no format carrying media (telephone-event, RFC 4733, and
%% comfort noise, RFC 3389, carry none), stays as offered; so does Offer
%% when Answer has no media.
-spec answered(binary(), binary()) -> binary().
answered(Offer, Answer) ->
    {_, Answered} = sections(Answer),
    with_media(fun(Offered) -> cut_media(Offered, Answered) end, Offer).

%% Sdp with its media sections (sections/1) as F returns them: Sdp as it
%% is when F changes none, else rebuilt with Sdp's own line ends.
with_media(F, Sdp) ->
    {Session, Media} = sections(Sdp),
    case F(Media) of
        Media ->
            Sdp;
        New ->
            Eol = eol(Sdp),
            iolist_to_binary([[L, Eol] || L <- Session ++ lists:append(New)])
    end.

%% an m= line of Kind (m=audio), Port, Proto and Fmts
mline(Kind, Port, Proto, Fmts) ->
    iolist_to_binary(lists:join(<<" ">>, [Kind, Port, Proto | Fmts])).

cut_media([O | Os], [A | As]) -> [cut_section(O, A) | cut_media(Os, As)];
cut_media(Os, []) -> Os;
cut_media([], _As) -> [].

cut_section([MO | Lines] = O, [MA | ALines]) ->
    case {words(MO), words(MA)} of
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

%% whether a codec (codec/2) carries media: not events or comfort noise
media(<<"telephone-event/", _/binary>>) -> false;
media(<<"cn/", _/binary>>) -> false;
media(_Codec) -> true.

%% the format an a=rtpmap, a=fmtp or a=rtcp-fb line is about
fmt_of(<<"a=rtpmap:", V/binary>>) -> first_word(V);
fmt_of(<<"a=fmtp:", V/binary>>) -> first_word(V);
fmt_of(<<"a=rtcp-fb:", V/binary>>) -> first_word(V);
fmt_of(_Line) -> undefined.

first_word(V) ->
    hd(binary:split(V, <<" ">>)).

%% #{Fmt => Encoding} of a section's a=rtpmap lines, as written
written(Lines) ->
    maps:from_list([
        {Fmt, string:trim(Enc)}
     || <<"a=rtpmap:", V/binary>> <- Lines,
        [Fmt, Enc] <- [binary:split(V, <<" ">>)]
    ]).

%% #{Fmt => codec} of a section's a=rtpmap lines
rtpmaps(Lines) ->
    maps:map(fun(_Fmt, Enc) -> encoding(Enc) end, written(Lines)).

encoding(Enc) ->
    case binary:split(string:lowercase(string:trim(Enc)), <<"/">>, [global]) of
        [Name, Rate, <<"1">>] -> <<Name/binary, "/", Rate/binary>>;
        Parts -> iolist_to_binary(lists:join(<<"/">>, Parts))
    end.

%% a format's codec, to compare by: its a=rtpmap, else its static payload
%% type's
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

%% RFC 3551 6: the codecs of the static audio payload types, by the names
%% rtpengine gives them: a name alone is at 8000 with one channel
%% (split_codec/1); L16 is at 44100, stereo (10) or mono (11)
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

%% The codecs the live (port not 0) RTP media lines of Kind (<<"audio">>)
%% of Sdp offer, in rtpengine's form: a format's a=rtpmap as written
%% (opus/48000/2, telephone-event/8000), or the name of a static payload
%% type without one (PCMU, G722). Each codec comes once, as first written
%% (case and a channel count of 1 aside, as answered/2 compares them); a
%% dynamic type without a=rtpmap names none.
-spec codecs(iodata(), binary()) -> [binary()].
codecs(Sdp, Kind) ->
    {_, Sections} = sections(Sdp),
    MLine = <<"m=", Kind/binary>>,
    Named = lists:append([
        section_codecs(Fmts, Lines)
     || [M | Lines] <- Sections,
        [K, Port, Proto | Fmts] <- [words(M)],
        K =:= MLine,
        Port =/= <<"0">>,
        rtp(Proto)
    ]),
    [Name || {_Codec, Name} <- lists:uniq(fun({C, _}) -> C end, Named)].

%% The formats of a media section (its lines, m= line first, as
%% sections/1 gives them), in its order, each with its codec
%% (split_codec/1): from its a=rtpmap, else from its static payload type
%% (RFC 3551 6). A dynamic type without a=rtpmap is left out.
-spec formats([binary()]) ->
    [{binary(), {binary(), non_neg_integer(), pos_integer()}}].
formats([M | Lines]) ->
    case words(M) of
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

%% A codec as an a=rtpmap or rtpengine writes it (PCMU, G722/8000,
%% opus/48000/2): {Name, ClockRate, Channels}, the name in lower case. A
%% name alone is a static payload type's, at 8000 with one channel (RFC
%% 3551 6); a rate that is no number reads 0.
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

%% Sdp with the wideband formats of each live (port not 0) RTP audio
%% section first: Opus, G.722 and L16 at 16 kHz or more (formats/1), in
%% the order Sdp lists them, then the others as listed, telephone-event
%% and comfort noise among them. rtpengine answers an offer with the
%% first codec it can use or convert to, so a phone that lists PCMU
%% before G.722 is answered PCMU; this offer has it answered G.722.
%% Sdp comes back as it is when no section changes (no wideband codec,
%% or wideband codecs first already).
-spec prefer_wideband(binary()) -> binary().
prefer_wideband(Sdp) ->
    with_media(fun(Media) -> [wideband_first(S) || S <- Media] end, Sdp).

wideband_first([M | Lines] = Section) ->
    case words(M) of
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

%% a codec (split_codec/1) that carries more than the telephone band
wideband({<<"opus">>, _Rate, _Channels}) -> true;
wideband({<<"g722">>, _Rate, _Channels}) -> true;
wideband({<<"l16">>, Rate, _Channels}) -> Rate >= 16000;
wideband(_Codec) -> false.

%% {codec, name} of each format of a section that names one
section_codecs(Fmts, Lines) ->
    Written = written(Lines),
    Maps = rtpmaps(Lines),
    [
        {codec(F, Maps), Name}
     || F <- Fmts,
        Name <- [maps:get(F, Written, static(F))],
        Name =/= undefined
    ].

%% Whether Sdp carries a live (port not 0) ITU-T T.38 image media line.
-spec is_t38(iodata()) -> boolean().
is_t38(Sdp) -> chappe_sip_b2b_t38:is_t38(Sdp).

%% Whether Sdp refused T.38 with port 0 (`m=image 0 udptl t38') and carries
%% no live T.38 stream.
-spec t38_rejected(iodata()) -> boolean().
t38_rejected(Sdp) -> chappe_sip_b2b_t38:t38_rejected(Sdp).

%% ITU-T T.38 attributes (`a=T38...') from the first live T.38 section of
%% Sdp, or undefined when Sdp has no live T.38 stream.
-spec t38_params(iodata()) -> map() | undefined.
t38_params(Sdp) -> chappe_sip_b2b_t38:t38_params(Sdp).
