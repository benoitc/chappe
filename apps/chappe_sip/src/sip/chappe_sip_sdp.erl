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

-export([parse/1, address/1, words/1, rtcp_address/2, rtcp_mux_conflict/1]).
-export([is_invalid_domain/1, ip_family/1, families_match/2]).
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

%% RFC 5761 4: when RTP and RTCP are multiplexed on a single port, RTP
%% payload types 64..95 MUST NOT be used (they collide with RTCP packet
%% types 192..223 when the RTP marker bit is set).
-spec rtcp_mux_conflict(integer()) -> boolean().
rtcp_mux_conflict(Pt) when is_integer(Pt), Pt >= 64, Pt =< 95 -> true;
rtcp_mux_conflict(_) -> false.
-spec address(binary() | undefined) -> {ok, inet:ip_address()} | error.
address(Bin) ->
    chappe_sip_net:address(Bin).

%% RFC 6157 4.1: IPv6 implementations use a domain name within .invalid
%% instead of :: to signal an unspecified / hold connection address.
-spec is_invalid_domain(binary() | undefined) -> boolean().
is_invalid_domain(Bin) when is_binary(Bin) ->
    Lower = chappe_sip_lib:lower(chappe_sip_lib:trim(Bin)),
    Trimmed = string:trim(Lower, trailing, "."),
    Trimmed =:= <<"invalid">> orelse
        (byte_size(Trimmed) > 8 andalso
            binary:part(Trimmed, byte_size(Trimmed) - 8, 8) =:= <<".invalid">>);
is_invalid_domain(_) ->
    false.

%% Address family (ip4 | ip6) of an inet IP tuple or SDP address literal.
-spec ip_family(inet:ip_address() | binary() | undefined) ->
    ip4 | ip6 | undefined.
ip_family(Ip) when tuple_size(Ip) =:= 4 -> ip4;
ip_family(Ip) when tuple_size(Ip) =:= 8 -> ip6;
ip_family(Bin) when is_binary(Bin) ->
    case address(Bin) of
        {ok, Ip} -> ip_family(Ip);
        error -> undefined
    end;
ip_family(_) ->
    undefined.

%% RFC 6157 4.1: each live media description in an SDP answer MUST use the
%% same c= network type (IP4 or IP6) as the corresponding media description
%% in the offer.
-spec families_match(iodata(), iodata()) -> boolean().
families_match(Offer, Answer) ->
    {_, OMedia} = parse(Offer),
    {_, AMedia} = parse(Answer),
    check_families(OMedia, AMedia).

check_families([O | Os], [#{port := P} = A | As]) ->
    Ok =
        case
            {
                P > 0,
                maps:get(addrtype, O, undefined),
                maps:get(addrtype, A, undefined)
            }
        of
            {true, OFam, AFam} when OFam =/= undefined, AFam =/= undefined ->
                OFam =:= AFam;
            _ ->
                true
        end,
    Ok andalso check_families(Os, As);
check_families(_, _) ->
    true.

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
%% fmts, dir, addr (when it has its own c=), addrtype (ip4 | ip6), mux,
%% rtcp, rtpmap, fmtp, ptime, maxptime}.
-spec parse(iodata()) -> {binary() | undefined, [media()]}.
parse(Sdp) ->
    Lines = lines(Sdp),
    {Sess, SessFam, Rev} = lists:foldl(
        fun line/2, {undefined, undefined, []}, Lines
    ),
    %% a session-level direction and c= addrtype hold for m-lines without their own
    SessDir = session_dir(Lines),
    Base =
        case SessFam of
            undefined -> #{dir => SessDir};
            _ -> #{dir => SessDir, addrtype => SessFam}
        end,
    {Sess, [maps:merge(Base, M) || M <- lists:reverse(Rev)]}.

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

line(<<"m=", Rest/binary>>, {Sess, SessFam, Media}) ->
    case words(Rest) of
        [Kind, Port, Proto | Fmts] ->
            M = #{
                media => Kind,
                port => port(Port),
                proto => Proto,
                fmts => Fmts
            },
            {Sess, SessFam, [M | Media]};
        _ ->
            {Sess, SessFam, Media}
    end;
line(<<"c=", Rest/binary>>, {Sess, SessFam, Media}) ->
    case {conn_info(Rest), Media} of
        {undefined, _} ->
            {Sess, SessFam, Media};
        {{Fam, Addr}, []} ->
            {Addr, Fam, Media};
        {{Fam, Addr}, [M | Ms]} ->
            {Sess, SessFam, [M#{addr => Addr, addrtype => Fam} | Ms]}
    end;
line(<<"a=rtcp-mux">>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [M#{mux => true} | Ms]};
line(<<"a=rtcp-mux-only">>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [M#{mux_only => true} | Ms]};
line(<<"a=", _/binary>> = L, {Sess, SessFam, [M | Ms]}) when
    L =:= <<"a=sendrecv">>;
    L =:= <<"a=sendonly">>;
    L =:= <<"a=recvonly">>;
    L =:= <<"a=inactive">>
->
    {Sess, SessFam, [M#{dir => dir_attr(L)} | Ms]};
line(<<"a=rtcp:", V/binary>>, {Sess, SessFam, [M | Ms]}) ->
    %% media level only: RFC 3605 2.1 forbids it at session level
    {Sess, SessFam, [M#{rtcp => V} | Ms]};
line(<<"a=rtpmap:", V/binary>>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [put_fmt(rtpmap, V, M) | Ms]};
line(<<"a=fmtp:", V/binary>>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [put_fmt(fmtp, V, M) | Ms]};
line(<<"a=ptime:", V/binary>>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [put_ms(ptime, V, M) | Ms]};
line(<<"a=maxptime:", V/binary>>, {Sess, SessFam, [M | Ms]}) ->
    {Sess, SessFam, [put_ms(maxptime, V, M) | Ms]};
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

conn_info(Rest) ->
    case words(Rest) of
        [<<"IN">>, <<"IP4">>, Addr0 | _] ->
            %% a multicast c= may carry /ttl; unicast is what a leg uses
            Addr = hd(binary:split(Addr0, <<"/">>)),
            case valid_c_addr(ip4, Addr) of
                true -> {ip4, Addr};
                false -> undefined
            end;
        [<<"IN">>, <<"IP6">>, Addr0 | _] ->
            Addr = hd(binary:split(Addr0, <<"/">>)),
            case valid_c_addr(ip6, Addr) of
                true -> {ip6, Addr};
                false -> undefined
            end;
        _ ->
            undefined
    end.

valid_c_addr(ip4, Addr) ->
    case chappe_sip_host:parse_ipv4(Addr) of
        {ok, _} -> true;
        error -> chappe_sip_host:is_hostname(Addr)
    end;
valid_c_addr(ip6, Addr) ->
    case chappe_sip_host:parse_ipv6(Addr) of
        {ok, _} ->
            true;
        error ->
            %% RFC 6157 4.1 allows a domain name (e.g. .invalid) with IN IP6,
            %% never an IPv4 literal
            chappe_sip_host:parse_ipv4(Addr) =:= error andalso
                chappe_sip_host:is_hostname(Addr)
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
    chappe_sip_sdp_codecs:answered(Offer, Answer).

-spec codecs(iodata(), binary()) -> [binary()].
codecs(Sdp, Kind) ->
    chappe_sip_sdp_codecs:codecs(Sdp, Kind).

-spec formats([binary()]) ->
    [{binary(), {binary(), non_neg_integer(), pos_integer()}}].
formats(Lines) ->
    chappe_sip_sdp_codecs:formats(Lines).

-spec split_codec(binary()) -> {binary(), non_neg_integer(), pos_integer()}.
split_codec(Codec) ->
    chappe_sip_sdp_codecs:split_codec(Codec).

-spec prefer_wideband(binary()) -> binary().
prefer_wideband(Sdp) ->
    chappe_sip_sdp_codecs:prefer_wideband(Sdp).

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
