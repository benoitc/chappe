%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc One recorded stream of the SIPREC recording server
%% (chappe_sip_siprec_srs): what a media section of an offer asks, the
%% receiver that takes it (chappe_audio_rtp) and its m-line in the answer.
%%
%% take/4 takes a stream of an offer: a receiver and its m-line, recvonly
%% or inactive as the offer asks (RFC 3264 6.1), or the m-line at port 0
%% (RFC 3264 6) when it is past max_streams, offers none of the server's
%% codecs, or is in a profile or with a key the server does not take. The
%% codec is the first of the server's codecs (l16, pcmu, pcma, in its
%% order of preference) that the stream lists: L16 mono at the rate of
%% the first L16 format the stream lists, answered alone, or G.711 with
%% every law of the server's codecs the stream lists, in the stream's
%% order. retake/4 answers a re-offer stream by stream: a stream with a
%% receiver keeps it, with the offer's key (RFC 4568 7.1.4), direction and
%% codec when its rate is the same, and stops when the offer sets its port
%% to 0 (RFC 3264 8.2); a stream new to the session, or whose rate changes,
%% goes through take/4. Each receiver runs RTCP (RFC 7866 8.1.1): muxed
%% when the offer has a=rtcp-mux, else on the port above, with the
%% session's CNAME and, on SRTP, the answer's own key for its SRTCP.
-module(chappe_sip_siprec_srs_stream).

-export([offer/3, take/4, retake/4, secure/1, audio/1, is_codecs/1]).

%% the stream at index I of an offer: a receiver, or port 0 past
%% max_streams or when it cannot be taken; an offer on hold (c=0.0.0.0)
%% learns its source
take(_I, [M | _], {_Remote, _Dir, bad_mux_only, _Fam}, _Ctx) ->
    {rejected(M), undefined};
take(I, Sec, {hold, Dir, Rtcp, Fam}, Ctx) ->
    take(I, Sec, {undefined, Dir, Rtcp, Fam}, Ctx);
take(
    I, [M | _] = Sec, {Remote, Dir, Rtcp, Fam}, #{opts := Opts, ip := Ip} = Ctx
) ->
    case family_ok(Fam, Ip) of
        false ->
            {rejected(M), undefined};
        true ->
            #{senders := Senders, call_ref := CallRef, sink := Sink} = Ctx,
            stream(
                I =< maps:get(max_streams, Opts, 4),
                Sec,
                Senders,
                CallRef,
                Sink,
                Ip,
                Opts#{
                    remote => Remote,
                    index => I,
                    dir => Dir,
                    rtcp => Rtcp,
                    cname => maps:get(cname, Ctx)
                }
            )
    end.

family_ok(undefined, _Ip) -> true;
family_ok(Fam, Ip) -> Fam =:= chappe_sip_sdp:ip_family(Ip).

%% what a media section of an offer asks of its answer: where its stream
%% comes from (its c= address, else the session's, and its port;
%% undefined when that is no IP literal, hold for c=0.0.0.0, RFC 3264
%% 8.4; {learn, Where} when the app said to learn it, Where what the SDP
%% says, so a re-offer that moves it is seen; the stream keeps it as
%% learned, its remote undefined as ever) and
%% the direction to answer it with (RFC 3264 6.1: the SRS only receives,
%% so recvonly, or inactive when the offer does not send), and where its
%% RTCP goes (rtcp_of/2)
offer(Sess, Sec, Opts) ->
    case chappe_sip_sdp:parse(chappe_sip_sdp:join(Sess, [Sec])) of
        {Addr, [#{port := P, dir := Dir} = M]} ->
            Remote = remote_of(maps:get(addr, M, Addr), P, Opts),
            {Remote, answer_dir(Dir), rtcp_of(M, Remote),
                maps:get(addrtype, M, undefined)};
        {_, _} ->
            {undefined, <<"recvonly">>, {port, undefined}, undefined}
    end.

%% RTCP on the RTP port when the offer muxes it (RFC 5761 5.1.1: the
%% answer then carries a=rtcp-mux), else on the port above (RFC 3550 11),
%% the reports sent to the offer's a=rtcp when it names another place than
%% the port above its RTP (RFC 3605); a source learned or on hold has no
%% address to compare it with, and gets its reports where its RTCP comes
%% from
rtcp_of(#{mux_only := true} = M, _Remote) when
    not is_map_key(mux, M)
->
    %% RFC 8858 4.2: a=rtcp-mux-only without a=rtcp-mux is malformed
    bad_mux_only;
rtcp_of(#{mux := true}, _Remote) ->
    mux;
rtcp_of(_M, {learn, _Where}) ->
    {port, undefined};
rtcp_of(M, {Ip, P}) ->
    case chappe_sip_sdp:rtcp_address(M, Ip) of
        {Ip, Above} when Above =:= P + 1 -> {port, undefined};
        Where -> {port, Where}
    end;
rtcp_of(_M, _Remote) ->
    {port, undefined}.

answer_dir(sendonly) -> <<"recvonly">>;
answer_dir(sendrecv) -> <<"recvonly">>;
answer_dir(recvonly) -> <<"inactive">>;
answer_dir(inactive) -> <<"inactive">>.

remote_of(Addr, Port, #{rtp_source := learn}) -> {learn, remote(Addr, Port)};
remote_of(Addr, Port, _Opts) -> remote(Addr, Port).

%% a media section of audio
audio([M | _]) ->
    case m_line(M) of
        {<<"audio">>, _, _, _} -> true;
        _ -> false
    end.

%% the answer to each stream of a re-offer ({Index, Section, offer/3}),
%% against the streams the session has: one per offered m-line (RFC 3264
%% 6). The offer has at least as many as the session (RFC 3264 8).
retake([{I, Sec, Offer} | Offers], [T | Ts], Media, Ctx) ->
    [kept(T, I, Sec, Offer, Media, Ctx) | retake(Offers, Ts, Media, Ctx)];
retake([{I, Sec, Offer} | Offers], [], Media, Ctx) ->
    [take(I, Sec, Offer, Ctx) | retake(Offers, [], Media, Ctx)];
retake([], _Taken, _Media, _Ctx) ->
    [].

%% A stream with a receiver follows its re-offer (RFC 3264 8.2, 8.3):
%% port 0 stops it; the same audio profile keeps it, re-latched to a moved
%% source (8.3.1; an old-style hold, c=0.0.0.0, keeps its source, 8.4; a
%% learned source is learned again), with the offer's formats, key and
%% direction, unless no codec it takes is left (8.3.2: port 0, stopped),
%% the offer's keys came over a transport that is not secure (RFC 4568
%% 8.3, judged on the request of this offer) or an SDES stream has no key
%% line it takes (RFC 4568 5.1.2, 7.1.2: port 0, stopped); another media
%% type or profile (8.3.1, 8.3.3), RTCP moved (a=rtcp-mux added or
%% dropped, another a=rtcp address) or a codec of another rate (its
%% recording is of one rate) stops it and takes the stream as a new one,
%% under the same rules (keys included).
kept({_, undefined}, I, Sec, Offer, _Media, Ctx) ->
    take(I, Sec, Offer, Ctx);
kept(
    {_, #{pid := Pid, profile := Proto, rtcp := Rtcp, remote := Had} = S} = T,
    I,
    [M | _] = Sec,
    {Remote, _Dir, Wanted, Fam} = Offer,
    Media,
    #{opts := Opts, ip := Ip} = Ctx
) ->
    #{codec := #{rate := Rate}} = S,
    case {family_ok(Fam, Ip), Wanted =/= bad_mux_only, m_line(M)} of
        {false, _, _} ->
            stopped(Pid, M);
        {_, false, _} ->
            stopped(Pid, M);
        {true, true, {_, 0, _, _}} ->
            stopped(Pid, M);
        {true, true, {<<"audio">>, _, Proto, _Fmts}} ->
            case
                {
                    select(Sec, Opts#{rtcp => Wanted}),
                    sdes(Proto) andalso keys_refused(Opts),
                    rtcp_moved(Rtcp, Wanted, Remote, Had)
                }
            of
                {none, _, _} ->
                    stopped(Pid, M);
                {_, true, _} ->
                    stopped(Pid, M);
                {_, false, true} ->
                    retaken(Pid, I, Sec, Offer, Ctx);
                {#{rate := Rate} = C, false, false} ->
                    followed(T, M, C, Offer, Media);
                {#{}, false, false} ->
                    retaken(Pid, I, Sec, Offer, Ctx)
            end;
        _ ->
            retaken(Pid, I, Sec, Offer, Ctx)
    end.

retaken(Pid, I, Sec, Offer, Ctx) ->
    _ = chappe_audio_rtp:stop(Pid),
    take(I, Sec, Offer, Ctx).

%% the receiver takes its RTCP mode and report address at its start, so a
%% re-offer that changes either restarts it; a hold keeps both, and a
%% stream taken with no source (on hold, or learned) had no address to
%% compare an a=rtcp with: it keeps its receiver, whose reports go where
%% its RTCP comes from
rtcp_moved(Rtcp, Rtcp, _Remote, _Had) -> false;
rtcp_moved({port, _}, {port, _}, hold, _Had) -> false;
rtcp_moved({port, undefined}, {port, _}, _Remote, undefined) -> false;
rtcp_moved(_Rtcp, _Wanted, _Remote, _Had) -> true.

stopped(Pid, M) ->
    _ = chappe_audio_rtp:stop(Pid),
    {rejected(M), undefined}.

followed({_, #{pid := Pid}} = T, M, Codec, {Remote, Dir, Rtcp, _Fam}, Media) ->
    case rekey_one(T, Media) of
        {ok, {Lines, S}} ->
            {
                chappe_sip_sdp:set_direction(formats(Lines, Codec), Dir),
                rtcp_kept(
                    recoded(relatched(S, Remote), Codec), Remote, Rtcp
                )
            };
        refused ->
            stopped(Pid, M)
    end.

%% a kept stream's receiver decodes the payload types of the re-offer's
%% codec (a re-offer may number them anew)
recoded(#{codec := #{rtpmap := Map}} = S, #{rtpmap := Map} = Codec) ->
    S#{codec := Codec};
recoded(#{pid := Pid} = S, Codec) ->
    ok = chappe_audio_rtp:rtpmap(Pid, receiver_map(Codec)),
    S#{codec := Codec}.

receiver_map(#{rtpmap := default}) -> g711_map(true);
receiver_map(#{rtpmap := Map}) -> Map.

%% the stream's answer lines with the formats of the re-offer, in its
%% order (RFC 3264 6.1), the rest of the m-line and the other lines kept
formats([<<"m=", M/binary>> | Rest], #{fmts := Fmts, lines := Maps}) ->
    [Kind, Port, Proto | _] = chappe_sip_sdp:words(M),
    [
        iolist_to_binary([
            <<"m=">>, lists:join(<<" ">>, [Kind, Port, Proto | Fmts])
        ])
    ] ++
        Maps ++
        [L || L <- Rest, not is_rtpmap(L)].

is_rtpmap(<<"a=rtpmap:", _/binary>>) -> true;
is_rtpmap(_) -> false.

%% Whether Codecs is a list of the codecs the server takes, the first
%% preferred.
-spec is_codecs(term()) -> boolean().
is_codecs([_ | _] = Codecs) ->
    lists:all(fun(C) -> lists:member(C, [l16, pcmu, pcma]) end, Codecs);
is_codecs(_) ->
    false.

%% The codec a section is answered with: the first of the server's codecs
%% (Opts' codecs) the section lists, none when it lists none. L16 is
%% answered alone, at the rate of the first L16 format of the section;
%% G.711 with each law of the server's codecs the section lists, in its
%% order (both are 8 kHz). #{fmts, rate, lines (the a=rtpmap lines of the
%% answer), rtpmap (the receiver's)}. A server that takes l16 gives every
%% receiver its rtpmap, G.711 ones too, so a process sink that asked for
%% L16 hears the format of each stream, whatever its codec; one that did
%% not keeps the receiver's default (PCMU, PCMA, no format message).
select(Sec, #{codecs := Codecs} = Opts) ->
    Mux = maps:get(rtcp, Opts, undefined) =:= mux,
    first(Codecs, Codecs, offered(Sec, Mux)).

first([], _Codecs, _Offered) ->
    none;
first([l16 | Rest], Codecs, Offered) ->
    case [{F, R} || {F, {l16, R}} <- Offered] of
        [{F, R} | _] ->
            #{
                fmts => [F],
                rate => R,
                lines => [
                    <<"a=rtpmap:", F/binary, " L16/",
                        (integer_to_binary(R))/binary>>
                ],
                rtpmap => #{binary_to_integer(F) => {l16, R}}
            };
        [] ->
            first(Rest, Codecs, Offered)
    end;
first([Law | Rest], Codecs, Offered) ->
    case lists:keymember(Law, 2, Offered) of
        true ->
            Laws = [
                F
             || {F, L} <- Offered,
                L =:= pcmu orelse L =:= pcma,
                lists:member(L, Codecs)
            ],
            #{
                fmts => Laws,
                rate => 8000,
                lines => [rtpmap(F) || F <- Laws],
                rtpmap => g711_map(lists:member(l16, Codecs))
            };
        false ->
            first(Rest, Codecs, Offered)
    end.

%% the receiver's map of a G.711 stream: PCMU and PCMA, as the receiver
%% takes by default, given when the server takes l16 so its process sink
%% hears the format; default otherwise
g711_map(true) -> #{0 => pcmu, 8 => pcma};
g711_map(false) -> default.

%% the formats of a section the server can take, in its order, with their
%% codec (chappe_sip_sdp:formats/1): G.711 on its static payload type (RFC
%% 3551 6), L16 mono by its a=rtpmap (RFC 3551 4.5.11). Under a=rtcp-mux,
%% payload types 64..95 are excluded (RFC 5761 4).
offered(Sec, Mux) ->
    [
        {F, C}
     || {F, Codec} <- chappe_sip_sdp:formats(Sec),
        C <- [codec_of(F, Codec, Mux)],
        C =/= undefined
    ].

codec_of(<<"0">>, {<<"pcmu">>, 8000, 1}, _Mux) ->
    pcmu;
codec_of(<<"8">>, {<<"pcma">>, 8000, 1}, _Mux) ->
    pcma;
codec_of(F, {<<"l16">>, Rate, 1}, Mux) when Rate > 0 ->
    case chappe_sip_lib:to_int(F, -1) of
        Pt when Pt >= 0, Pt =< 127 ->
            case Mux andalso chappe_sip_sdp:rtcp_mux_conflict(Pt) of
                true -> undefined;
                false -> {l16, Rate}
            end;
        _ ->
            undefined
    end;
codec_of(_F, _Codec, _Mux) ->
    undefined.

%% a profile keyed with SDES (RFC 7866 12.2)
sdes(<<"RTP/SAVP">>) -> true;
sdes(<<"RTP/SAVPF">>) -> true;
sdes(_) -> false.

%% RFC 4568 8.3: inline keys taken only over TLS or WSS, unless the app
%% said otherwise (keys_over_tls => false)
keys_refused(#{keys_over_tls := true, tls_in := false}) -> true;
keys_refused(_Opts) -> false.

%% the receiver takes the source the re-offer gives, when it moved, or
%% learns it again when it was learned (a re-tap sends from another port);
%% a hold keeps the source it has
relatched(S, hold) ->
    S;
relatched(S, {learn, hold}) ->
    S;
relatched(#{learned := Where} = S, {learn, Where}) ->
    S;
relatched(#{pid := Pid} = S, {learn, Where}) ->
    ok = chappe_audio_rtp:remote(Pid, undefined),
    S#{learned => Where};
relatched(#{remote := Remote} = S, Remote) ->
    S;
relatched(#{pid := Pid} = S, Remote) ->
    ok = chappe_audio_rtp:remote(Pid, Remote),
    S#{remote := Remote}.

%% a kept stream takes the RTCP its re-offer asks, so the next one that
%% asks it again is no move; a hold keeps what it had
rtcp_kept(S, hold, _Rtcp) -> S;
rtcp_kept(S, _Remote, Rtcp) -> S#{rtcp := Rtcp}.

%% RFC 4568 7.1.4: a re-offer may change a stream's key; its receiver
%% takes the new one, and the answer echoes the new line's tag with a new
%% key of the server's, which its SRTCP reports then take. A stream
%% whose re-offer has no line it can take is refused (5.1.2, 7.1.2).
rekey_one({Lines, #{index := I, srtp := Hash, pid := Pid} = S} = T, Media) when
    is_binary(Hash), I =< length(Media)
->
    [_M | Rest] = lists:nth(I, Media),
    case chappe_sip_sdes:select(Rest) of
        {ok, C} ->
            case key_hash(C) of
                Hash ->
                    {ok, T};
                New ->
                    case srtp_ctx(C) of
                        {ok, Ctx} ->
                            {[Line], Out} = answer_key({C, Ctx}),
                            ok = chappe_audio_rtp:rekey(Pid, Ctx, Out),
                            {ok, {crypto_line(Lines, Line), S#{srtp := New}}};
                        error ->
                            refused
                    end
            end;
        {error, _} ->
            refused
    end;
rekey_one(T, _Media) ->
    {ok, T}.

crypto_line(Lines, Line) ->
    [
        case L of
            <<"a=crypto:", _/binary>> -> Line;
            _ -> L
        end
     || L <- Lines
    ].

%% what tells a key line from another without keeping its key: the tag and
%% every parameter the SRTP context is built from, so a new tag or suite
%% with the same key is rekeyed and answered with that tag and suite
key_hash(C = #{tag := Tag}) ->
    crypto:hash(sha256, term_to_binary({Tag, srtp_params(C)})).

srtp_params(C) ->
    maps:with([suite, key, salt, mki, lifetime, window], C).

srtp_ctx(C) ->
    case chappe_audio_srtp:new(srtp_params(C)) of
        {ok, Ctx} -> {ok, Ctx};
        {error, _} -> error
    end.

%% RFC 6157 4.1: recognize .invalid domain names as IPv6 unspecified/hold
%% addresses alongside 0.0.0.0 and ::.
remote(Addr, Port) ->
    case chappe_sip_sdp:is_invalid_domain(Addr) of
        true ->
            hold;
        false ->
            case chappe_sip_sdp:address(Addr) of
                {ok, {0, 0, 0, 0}} -> hold;
                {ok, {0, 0, 0, 0, 0, 0, 0, 0}} -> hold;
                {ok, Ip} -> {Ip, Port};
                error -> undefined
            end
    end.

%% an m-line of a secure profile (RTP/SAVP, RTP/SAVPF, UDP/TLS/RTP/SAVP...)
secure([M | _]) ->
    case m_line(M) of
        {_, _, Proto, _} -> binary:match(Proto, <<"SAVP">>) =/= nomatch;
        undefined -> false
    end.

%% one recorded stream: a receiver and its recvonly (or inactive) m-line,
%% or port 0
stream(Room, [M | Rest], Senders, CallRef, Sink, Ip, Opts) ->
    Label = label(Rest),
    case {Room, m_line(M)} of
        {true, {<<"audio">>, Port, Proto, _Fmts}} when Port =/= 0 ->
            case {profile(Proto, Rest, Opts), select([M | Rest], Opts)} of
                {_, none} ->
                    {rejected(M), undefined};
                {error, _} ->
                    {rejected(M), undefined};
                {Profile, Codec} ->
                    receiver(
                        Label,
                        Codec,
                        Senders,
                        CallRef,
                        Sink,
                        Ip,
                        Opts,
                        M,
                        Profile
                    )
            end;
        _ ->
            {rejected(M), undefined}
    end.

%% RTP/AVP, or RTP/SAVP and RTP/SAVPF with an SDES key it takes (RFC 7866
%% 12.2, RFC 4568 7.1.2); every other profile is refused
profile(<<"RTP/AVP">> = P, _Lines, _Opts) ->
    {P, undefined};
profile(P, Lines, Opts) ->
    case sdes(P) andalso not keys_refused(Opts) of
        true -> sdes_profile(P, Lines);
        false -> error
    end.

sdes_profile(P, Lines) ->
    case chappe_sip_sdes:select(Lines) of
        {ok, C} ->
            case srtp_ctx(C) of
                {ok, Ctx} -> {P, {C, Ctx}};
                error -> error
            end;
        {error, _} ->
            error
    end.

receiver(Label, Codec, Senders, CallRef, Sink0, Ip, Opts, M, {Proto, Srtp}) ->
    Parties = [
        Aor
     || #{participants := Ps} <- [
            maps:get(Label, Senders, #{participants => []})
        ],
        #{names := [#{aor := Aor} | _]} <- Ps
    ],
    {Mode, RtcpRemote} = rtcp_args(maps:get(rtcp, Opts)),
    {Crypto, Out} = answer_key(Srtp),
    #{fmts := Fmts, rate := Rate, lines := Maps} = Codec,
    Args0 = #{
        owner => self(),
        ip => Ip,
        label => label_or(Label),
        sink => sink(Sink0, CallRef, Parties, Rate),
        max_queue => maps:get(max_queue, Opts, 500),
        remote => source(maps:get(remote, Opts)),
        srtp => srtp_of(Srtp),
        ports => maps:get(rtp_ports, Opts),
        %% the tag a sink process has always matched
        tag => chappe_sip_siprec_rtp,
        rtcp => Mode,
        rtcp_remote => RtcpRemote,
        cname => maps:get(cname, Opts),
        srtcp_out => Out
    },
    %% a G.711 receiver takes PCMU and PCMA as it always did, and tells a
    %% process sink no format
    Args =
        case Codec of
            #{rtpmap := default} -> Args0;
            #{rtpmap := Map} -> Args0#{rtpmap => Map}
        end,
    case chappe_audio:rtp_receiver(Args) of
        {ok, Pid} ->
            Port = chappe_audio_rtp:port(Pid),
            Lines =
                [
                    <<"m=audio ", (integer_to_binary(Port))/binary, " ",
                        Proto/binary, " ",
                        (iolist_to_binary(lists:join(<<" ">>, Fmts)))/binary>>
                ] ++
                    Maps ++
                    [<<"a=", (maps:get(dir, Opts))/binary>>] ++
                    rtcp_lines(Mode) ++
                    [<<"a=label:", Label/binary>> || Label =/= undefined] ++
                    Crypto,
            {Lines,
                maps:merge(source_of(maps:get(remote, Opts)), #{
                    label => Label,
                    pid => Pid,
                    port => Port,
                    parties => Parties,
                    profile => Proto,
                    rtcp => maps:get(rtcp, Opts),
                    index => maps:get(index, Opts),
                    srtp => srtp_hash(Srtp),
                    codec => Codec
                })};
        {error, _} ->
            {rejected(M), undefined}
    end.

%% a store sink opens its recording with the stream's call and parties,
%% at the rate of its codec
sink({store, Mod}, CallRef, Parties, Rate) ->
    {store, Mod, #{
        call_ref => store_ref(CallRef),
        source => siprec,
        parties => Parties,
        format => #{rate => Rate, channels => 1}
    }};
sink({pid, _} = P, _CallRef, _Parties, _Rate) ->
    P.

%% the source a receiver latches to: none known for one learned
source({learn, _Where}) -> undefined;
source(Remote) -> Remote.

%% what a stream shows of its source: remote, the SDP's (undefined for one
%% learned, as callers of serve/3 have always seen), and for one learned
%% where the SDP put it, so a re-offer that moves it is seen
source_of({learn, Where}) -> #{remote => undefined, learned => Where};
source_of(Remote) -> #{remote => Remote}.

srtp_of(undefined) -> undefined;
srtp_of({_C, Ctx}) -> Ctx.

srtp_hash(undefined) -> undefined;
srtp_hash({C, _Ctx}) -> key_hash(C).

%% the answer's a=crypto line, a key of the server's (RFC 4568 7.1.2), and
%% the context of that key, which protects its reports (SRTCP)
answer_key(undefined) ->
    {[], undefined};
answer_key({C, _Ctx}) ->
    {Line, Own} = chappe_sip_sdes:answer(C),
    {ok, Out} = srtp_ctx(Own),
    {[Line], Out}.

rtcp_args(mux) -> {mux, undefined};
rtcp_args({port, Where}) -> {port, Where}.

%% RFC 5761 5.1.1: a muxed offer is answered a=rtcp-mux; otherwise RTCP
%% is on the port above the RTP one, which the answer leaves unsaid (RFC
%% 3605)
rtcp_lines(mux) -> [<<"a=rtcp-mux">>];
rtcp_lines(port) -> [].

store_ref(undefined) -> chappe_sip_call:new_ref();
store_ref(R) -> R.

label_or(undefined) -> <<>>;
label_or(L) -> L.

rtpmap(<<"0">>) -> <<"a=rtpmap:0 PCMU/8000">>;
rtpmap(<<"8">>) -> <<"a=rtpmap:8 PCMA/8000">>.

label(Lines) ->
    case [L || <<"a=label:", L/binary>> <- Lines] of
        [L | _] -> L;
        [] -> undefined
    end.

m_line(<<"m=", Rest/binary>>) ->
    case chappe_sip_sdp:words(Rest) of
        [Kind, Port, Proto | Fmts] ->
            {Kind, chappe_sip_lib:to_int(Port, 0), Proto, Fmts};
        _ ->
            undefined
    end.

%% RFC 3264 6: a stream refused keeps its m-line, port 0
rejected(M) ->
    chappe_sip_sdp:refused([M]).
