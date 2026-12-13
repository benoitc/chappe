%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc SDP negotiation, re-INVITE handling, and source/URI normalization
%% for native chappe_audio_ep endpoints (chappe_mrf_ep_native).
-module(chappe_mrf_ep_native_sdp).

-export([
    configure/1,
    endpoint_net/1,
    open_audio/5,
    reoffer/5,
    accept_offer/2,
    build_answer/5,
    inactive_sdp/1,
    normalize_source/1,
    map_play_error/1
]).

%% ---- native endpoint network configuration ----

-spec configure(map()) -> ok | {error, {bad_option, atom()}}.
configure(Opts) ->
    Keys = [native_ip, native_advertise, native_ports],
    apply_net(Keys, Opts).

apply_net([], _Opts) ->
    ok;
apply_net([Key | Rest], Opts) ->
    case maps:find(Key, Opts) of
        error ->
            apply_net(Rest, Opts);
        {ok, Val} ->
            case parse_net_opt(Key, Val) of
                {ok, Parsed} ->
                    ok = application:set_env(chappe_mrf, Key, Parsed),
                    apply_net(Rest, Opts);
                error ->
                    {error, {bad_option, Key}}
            end
    end.

-spec endpoint_net(map()) ->
    #{
        ip := inet:ip_address(),
        advertise := inet:ip_address(),
        ports := {inet:port_number(), inet:port_number()} | undefined
    }.
endpoint_net(Args) ->
    Ip = resolve_ip(maps:find(ip, Args), native_ip, {127, 0, 0, 1}),
    Adv = resolve_ip(maps:find(advertise, Args), native_advertise, Ip),
    Ports = resolve_ports(maps:find(ports, Args)),
    #{ip => Ip, advertise => Adv, ports => Ports}.

resolve_ip({ok, V}, _EnvKey, Default) ->
    case parse_ip(V) of
        {ok, Ip} -> Ip;
        error -> Default
    end;
resolve_ip(error, EnvKey, Default) ->
    case application:get_env(chappe_mrf, EnvKey) of
        {ok, V} ->
            case parse_ip(V) of
                {ok, Ip} -> Ip;
                error -> Default
            end;
        undefined ->
            Default
    end.

resolve_ports({ok, {Lo, Hi}}) when is_integer(Lo), is_integer(Hi) ->
    {Lo, Hi};
resolve_ports({ok, undefined}) ->
    undefined;
resolve_ports(_) ->
    case application:get_env(chappe_mrf, native_ports) of
        {ok, {Lo, Hi}} when is_integer(Lo), is_integer(Hi) -> {Lo, Hi};
        _ -> undefined
    end.

parse_net_opt(native_ports, {Lo, Hi}) when
    is_integer(Lo), is_integer(Hi), Lo > 0, Lo =< Hi, Hi =< 65535
->
    {ok, {Lo, Hi}};
parse_net_opt(native_ports, _) ->
    error;
parse_net_opt(_IpKey, Val) ->
    parse_ip(Val).

parse_ip(Ip) when is_tuple(Ip), tuple_size(Ip) =:= 4 -> {ok, Ip};
parse_ip(Ip) when is_tuple(Ip), tuple_size(Ip) =:= 8 -> {ok, Ip};
parse_ip(Bin) when is_binary(Bin) -> parse_ip(binary_to_list(Bin));
parse_ip(Str) when is_list(Str) ->
    case inet:parse_address(Str) of
        {ok, Ip} -> {ok, Ip};
        {error, _} -> error
    end;
parse_ip(_) ->
    error.

%% ---- SDP and audio worker setup ----

-spec open_audio(
    iodata(),
    8000 | 16000 | 48000,
    inet:ip_address(),
    inet:ip_address(),
    {inet:port_number(), inet:port_number()} | undefined
) -> {ok, pid(), binary()} | {error, term()}.
open_audio(Offer, Rate, Ip, Adv, Ports) ->
    case accept_offer(Offer, Rate) of
        {ok,
            #{
                remote := Remote, codec := Codec, pt := Pt, dtmf_pt := DtmfPt
            } = Parsed} ->
            Opts = #{
                owner => self(),
                ip => Ip,
                ports => Ports,
                rate => Rate,
                codec => Codec,
                pt => Pt,
                dtmf_pt => DtmfPt,
                remote => Remote
            },
            case chappe_audio:endpoint(Opts) of
                {ok, Audio} ->
                    Port = chappe_audio_ep:port(Audio),
                    Answer = build_answer(Offer, Adv, Port, Rate, Parsed),
                    {ok, Audio, Answer};
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

-spec reoffer(
    modify | update,
    chappe_sip_req:req(),
    chappe_sip_res:res(),
    pid(),
    #{rate := 8000 | 16000 | 48000, advertise := inet:ip_address()}
) -> ok.
reoffer(Ev, Req, Res, Audio, #{rate := Rate, advertise := Adv}) ->
    case chappe_sip_req:body(Req) of
        <<>> when Ev =:= update ->
            _ = chappe_sip_res:send(Res, 200),
            ok;
        <<>> ->
            _ = chappe_sip_res:send(Res, 488),
            ok;
        Offer ->
            apply_reoffer(Offer, Res, Audio, Rate, Adv)
    end.

apply_reoffer(Offer, Res, Audio, Rate, Ip) ->
    case accept_offer(Offer, Rate) of
        {ok, Parsed} ->
            Upd = maps:with([remote, codec, pt, dtmf_pt], Parsed),
            case chappe_audio_ep:set_remote(Audio, Upd) of
                ok ->
                    Port = chappe_audio_ep:port(Audio),
                    Answer = build_answer(Offer, Ip, Port, Rate, Parsed),
                    _ = chappe_sip_res:send(Res, 200, #{
                        body => Answer,
                        headers => [{<<"Content-Type">>, <<"application/sdp">>}]
                    }),
                    ok;
                {error, _} ->
                    _ = chappe_sip_res:send(Res, 488),
                    ok
            end;
        {error, _} ->
            _ = chappe_sip_res:send(Res, 488),
            ok
    end.

-spec accept_offer(iodata(), 8000 | 16000 | 48000) ->
    {ok, map()} | {error, term()}.
accept_offer(Offer, Rate) ->
    case chappe_sip_media_mix_sdp:accept_offer(Offer, Rate) of
        {ok, #{
            endpoint := {_Ip, Port} = Ep,
            law := Law,
            pt := Pt,
            dtmf := Dtmf,
            mux := Mux,
            direction := Dir
        }} ->
            Remote =
                case Dir =:= inactive orelse Port =:= 9 of
                    true -> undefined;
                    false -> Ep
                end,
            DtmfPt =
                case Dtmf of
                    #{pt := DPt} -> DPt;
                    undefined -> undefined
                end,
            {ok, #{
                remote => Remote,
                law => Law,
                codec => law_to_codec(Law),
                pt => Pt,
                dtmf_pt => DtmfPt,
                mux => Mux,
                direction => Dir
            }};
        {error, _} = Err ->
            Err
    end.

-spec build_answer(
    iodata(), inet:ip_address(), inet:port_number(), 8000 | 16000 | 48000, map()
) -> binary().
build_answer(Offer, Ip, Port, Rate, #{
    law := Law, pt := Pt, dtmf_pt := DtmfPt, mux := Mux, direction := Dir
}) ->
    Local0 = #{
        addr => Ip,
        port => Port,
        law => Law,
        rate => Rate,
        pt => Pt,
        mux => Mux,
        direction => Dir
    },
    Local =
        case DtmfPt of
            undefined -> Local0;
            _ -> Local0#{dtmf_pt => DtmfPt}
        end,
    chappe_sip_media_mix_sdp:answer(Offer, Local).

-spec inactive_sdp(8000 | 16000 | 48000) -> binary().
inactive_sdp(8000) ->
    <<
        "v=0\r\no=chappe-mrf 1 1 IN IP4 127.0.0.1\r\ns=-\r\n"
        "c=IN IP4 127.0.0.1\r\nt=0 0\r\n"
        "m=audio 9 RTP/AVP 0 8 101\r\n"
        "a=rtpmap:0 PCMU/8000\r\na=rtpmap:8 PCMA/8000\r\n"
        "a=rtpmap:101 telephone-event/8000\r\na=fmtp:101 0-16\r\n"
        "a=inactive\r\n"
    >>;
inactive_sdp(Rate) when Rate =:= 16000; Rate =:= 48000 ->
    R = integer_to_binary(Rate),
    <<
        "v=0\r\no=chappe-mrf 1 1 IN IP4 127.0.0.1\r\ns=-\r\n"
        "c=IN IP4 127.0.0.1\r\nt=0 0\r\n"
        "m=audio 9 RTP/AVP 96 101\r\n"
        "a=rtpmap:96 L16/",
        R/binary,
        "/1\r\n"
        "a=rtpmap:101 telephone-event/",
        R/binary,
        "\r\n"
        "a=fmtp:101 0-16\r\n"
        "a=inactive\r\n"
    >>.

law_to_codec(ulaw) -> pcmu;
law_to_codec(alaw) -> pcma;
law_to_codec(l16) -> l16.

%% ---- source normalization ----

%% Normalize chappe_audio_ep sources and FreeSWITCH silence_stream:// /
%% tone_stream:// URIs into {ok, AudioEpSource, Label}.
-spec normalize_source(term()) ->
    {ok, chappe_audio_ep_media:source(), binary()} | {error, term()}.
normalize_source(<<"silence_stream://", Rest/binary>> = Raw) ->
    case parse_int(Rest) of
        {ok, Ms} when Ms >= 0 -> {ok, {silence, Ms}, Raw};
        _ -> {error, {bad_source, Raw}}
    end;
normalize_source(<<"tone_stream://", Rest/binary>> = Raw) ->
    case parse_tone_stream(Rest) of
        {ok, Spec} -> {ok, {tone, Spec}, Raw};
        error -> {error, {bad_source, Raw}}
    end;
normalize_source({file, Path}) ->
    Bin = iolist_to_binary(Path),
    {ok, {file, Bin}, Bin};
normalize_source({wav, Bin} = S) when is_binary(Bin) ->
    {ok, S, <<"wav">>};
normalize_source({pcm, Rate, Bin} = S) when
    is_integer(Rate), Rate > 0, is_binary(Bin)
->
    {ok, S, <<"pcm">>};
normalize_source({tone, _Spec} = S) ->
    {ok, S, <<"tone">>};
normalize_source({silence, Ms} = S) when is_integer(Ms), Ms >= 0 ->
    {ok, S, <<"silence">>};
normalize_source(Path) when is_binary(Path), Path =/= <<>> ->
    {ok, {file, Path}, Path};
normalize_source(Path) when is_list(Path) ->
    try iolist_to_binary(Path) of
        <<>> -> {error, bad_source};
        Bin -> normalize_source(Bin)
    catch
        error:badarg -> {error, bad_source}
    end;
normalize_source(_) ->
    {error, bad_source}.

%% Parse TGML subset `%(OnMs,OffMs,Freq1[,Freq2...])[;loops=N]'.
parse_tone_stream(Rest) ->
    {Body, Repeat} =
        case binary:split(Rest, <<";loops=">>) of
            [B, L] -> {B, parse_loops(L)};
            [B] -> {B, 1}
        end,
    case {Repeat, Body} of
        {error, _} ->
            error;
        {_, <<"%(", Inner/binary>>} ->
            case binary:split(Inner, <<")">>) of
                [Csv, <<>>] -> parse_tone_csv(Csv, Repeat);
                _ -> error
            end;
        _ ->
            error
    end.

parse_tone_csv(Csv, Repeat) ->
    Parts = [parse_int(P) || P <- binary:split(Csv, <<",">>, [global])],
    case Parts of
        [{ok, On}, {ok, Off} | FreqRes] when
            On >= 0, Off >= 0, FreqRes =/= []
        ->
            case [F || {ok, F} <- FreqRes, F > 0] of
                Freqs when length(Freqs) =:= length(FreqRes) ->
                    {ok, #{
                        freqs => Freqs,
                        on_ms => On,
                        off_ms => Off,
                        repeat => Repeat
                    }};
                _ ->
                    error
            end;
        _ ->
            error
    end.

parse_loops(Bin) ->
    case parse_int(Bin) of
        {ok, N} when N < 0 -> infinity;
        {ok, N} when N > 0 -> N;
        _ -> error
    end.

parse_int(Bin) ->
    case string:to_integer(string:trim(Bin)) of
        {N, <<>>} when is_integer(N) -> {ok, N};
        _ -> error
    end.

%% Map chappe_audio_ep playback errors to chappe_mrf's standard error atoms.
-spec map_play_error(term()) -> term().
map_play_error({file, enoent}) -> not_found;
map_play_error({file, _}) -> playback_error;
map_play_error(bad_wav) -> playback_error;
map_play_error(unsupported_wav) -> playback_error;
map_play_error(Other) -> Other.
