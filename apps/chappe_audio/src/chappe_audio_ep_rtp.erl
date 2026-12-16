%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc RTP wire framing, codec encode/decode, socket opening, and option
%% validation helpers for chappe_audio_ep.
-module(chappe_audio_ep_rtp).

-export([
    validate_opts/1,
    apply_remote/3,
    open_socket/3,
    check_source/2,
    parse_rtp/1,
    decode_payload/2,
    encode_payload/2,
    send_audio/5,
    send_dtmf/6,
    udp_send/4,
    take_rx_frame/2,
    trim_buf/2,
    deliver_taps/5,
    run_detectors/3,
    bounded_send/3,
    build_info/6
]).

-export_type([rate/0, codec/0, addr/0, fmt/0]).

-type rate() :: 8000 | 16000 | 48000.
-type codec() :: pcmu | pcma | l16.
-type addr() :: {inet:ip_address(), inet:port_number()}.
-type fmt() :: #{
    rate := rate(),
    codec := codec(),
    pt := 0..127,
    dtmf_pt := 0..127 | undefined
}.

-spec validate_opts(map()) -> {ok, map()} | {error, {bad_option, atom()}}.
validate_opts(Opts) ->
    Rate = maps:get(rate, Opts, 16000),
    Codec = maps:get(codec, Opts, default_codec(Rate)),
    Pt = maps:get(pt, Opts, default_pt(Codec)),
    DtmfPt = maps:get(dtmf_pt, Opts, 101),
    Owner = maps:get(owner, Opts),
    Ip = maps:get(ip, Opts, {127, 0, 0, 1}),
    Ports = maps:get(ports, Opts, undefined),
    Remote = maps:get(remote, Opts, undefined),
    Tag = maps:get(tag, Opts, chappe_audio_ep),
    MaxQ = maps:get(max_queue, Opts, 500),
    DtmfMaxQ = maps:get(
        dtmf_max_queue,
        Opts,
        application:get_env(chappe_audio, dtmf_max_queue, 64)
    ),
    Checks = [
        {owner, is_pid(Owner)},
        {rate, lists:member(Rate, [8000, 16000, 48000])},
        {codec, valid_codec(Rate, Codec)},
        {pt, valid_pt(Pt)},
        {dtmf_pt, valid_dtmf_pt(DtmfPt, Pt)},
        {ip, valid_ip(Ip)},
        {ports, valid_ports(Ports)},
        {remote, valid_remote(Remote)},
        {tag, is_atom(Tag)},
        {max_queue, is_integer(MaxQ) andalso MaxQ > 0},
        {dtmf_max_queue, is_integer(DtmfMaxQ) andalso DtmfMaxQ > 0}
    ],
    case [K || {K, false} <- Checks] of
        [] ->
            {ok, #{
                owner => Owner,
                ip => Ip,
                ports => Ports,
                rate => Rate,
                codec => Codec,
                pt => Pt,
                dtmf_pt => DtmfPt,
                remote => Remote,
                tag => Tag,
                max_queue => MaxQ,
                dtmf_max_queue => DtmfMaxQ
            }};
        [Bad | _] ->
            {error, {bad_option, Bad}}
    end.

-spec apply_remote(map(), fmt(), map()) -> {ok, fmt(), map()} | {error, badarg}.
apply_remote(Opts, #{rate := Rate} = Fmt0, Net0) ->
    Remote = maps:get(remote, Opts, maps:get(remote, Net0)),
    Pt = maps:get(pt, Opts, maps:get(pt, Fmt0)),
    DtmfPt = maps:get(dtmf_pt, Opts, maps:get(dtmf_pt, Fmt0)),
    Codec = maps:get(codec, Opts, maps:get(codec, Fmt0)),
    case
        valid_remote(Remote) andalso valid_codec(Rate, Codec) andalso
            valid_pt(Pt) andalso valid_dtmf_pt(DtmfPt, Pt)
    of
        true ->
            Latched =
                case Remote =:= maps:get(remote, Net0) of
                    true -> maps:get(latched, Net0);
                    false -> undefined
                end,
            {ok, Fmt0#{codec => Codec, pt => Pt, dtmf_pt => DtmfPt}, Net0#{
                remote => Remote, latched => Latched
            }};
        false ->
            {error, badarg}
    end.

-spec open_socket(
    inet:ip_address(),
    {inet:port_number(), inet:port_number()} | undefined,
    pos_integer()
) ->
    {ok, gen_udp:socket(), inet:port_number()} | {error, term()}.
open_socket(Ip, undefined, Active) ->
    case open_udp(0, Ip, Active) of
        {ok, Sock} ->
            {ok, Port} = inet:port(Sock),
            {ok, Sock, Port};
        {error, _} = Err ->
            Err
    end;
open_socket(Ip, {Lo, Hi}, Active) ->
    Span = Hi - Lo + 1,
    Start = Lo + rand:uniform(Span) - 1,
    try_ports(Ip, Lo, Hi, Start, Span, Active).

try_ports(_Ip, _Lo, _Hi, _P, 0, _Active) ->
    {error, eaddrinuse};
try_ports(Ip, Lo, Hi, P, Left, Active) ->
    case open_udp(P, Ip, Active) of
        {ok, Sock} ->
            {ok, Sock, P};
        {error, eaddrinuse} ->
            Next =
                case P + 1 > Hi of
                    true -> Lo;
                    false -> P + 1
                end,
            try_ports(Ip, Lo, Hi, Next, Left - 1, Active);
        {error, _} = Err ->
            Err
    end.

open_udp(Port, Ip, Active) ->
    gen_udp:open(Port, [binary, {ip, Ip}, {active, Active}]).

-spec check_source(addr(), map()) -> {ok, map()} | drop.
check_source(Src, #{latched := Src} = Net) ->
    {ok, Net};
check_source(Src, #{remote := undefined, latched := undefined} = Net) ->
    {ok, Net#{latched => Src}};
check_source({Ip, _} = Src, #{remote := {Ip, _}, latched := undefined} = Net) ->
    {ok, Net#{latched => Src}};
check_source(_Src, _Net) ->
    drop.

-spec parse_rtp(binary()) -> {ok, 0..127, non_neg_integer(), binary()} | error.
parse_rtp(
    <<2:2, P:1, X:1, CC:4, _M:1, PT:7, _Seq:16, Ts:32, _Ssrc:32, Rest/binary>>
) ->
    case rtp_payload(P, X, CC, Rest) of
        {ok, Payload} -> {ok, PT, Ts, Payload};
        error -> error
    end;
parse_rtp(_) ->
    error.

-spec decode_payload(codec(), binary()) -> {ok, binary()} | error.
decode_payload(pcmu, Payload) ->
    {ok, chappe_audio_pcm:decode(ulaw, Payload)};
decode_payload(pcma, Payload) ->
    {ok, chappe_audio_pcm:decode(alaw, Payload)};
decode_payload(l16, Payload) when byte_size(Payload) rem 2 =:= 0 ->
    {ok, chappe_audio_pcm:l16_from_net(Payload)};
decode_payload(l16, _) ->
    error.

-spec encode_payload(codec(), binary()) -> binary().
encode_payload(pcmu, Pcm) -> chappe_audio_pcm:encode(ulaw, Pcm);
encode_payload(pcma, Pcm) -> chappe_audio_pcm:encode(alaw, Pcm);
encode_payload(l16, Pcm) -> chappe_audio_pcm:l16_to_net(Pcm).

%% Send one 20 ms tick of audio (two 10 ms packets at 48 kHz L16 to stay under
%% a 1500-byte MTU; one 20 ms packet at 8 kHz and 16 kHz).
-spec send_audio(gen_udp:socket(), addr(), binary(), fmt(), map()) ->
    {pos_integer(), map()}.
send_audio(
    Sock,
    Addr,
    Pcm,
    #{rate := 48000, codec := l16, pt := Pt},
    Net0
) ->
    <<First:960/binary, Second:960/binary>> = Pcm,
    Net1 = send_l16_10ms(Sock, Addr, Pt, First, Net0),
    Net2 = send_l16_10ms(Sock, Addr, Pt, Second, Net1),
    {2, Net2};
send_audio(
    Sock,
    {Ip, Port},
    Pcm,
    #{rate := Rate, codec := Codec, pt := Pt},
    #{ssrc := Ssrc, seq := Seq, ts := Ts} = Net
) ->
    Wire = encode_payload(Codec, Pcm),
    ok_send(Sock, Ip, Port, rtp_pkt(Pt, 0, Seq, Ts, Ssrc, Wire)),
    Seq1 = (Seq + 1) band 16#FFFF,
    Ts1 = (Ts + (Rate div 50)) band 16#FFFFFFFF,
    {1, Net#{seq => Seq1, ts => Ts1}}.

-spec send_dtmf(
    gen_udp:socket(), addr(), 0..127, non_neg_integer(), 0 | 1, {
        binary(), map()
    }
) -> map().
send_dtmf(
    Sock,
    {Ip, Port},
    DtmfPt,
    StartTs,
    MBit,
    {Payload, #{ssrc := Ssrc, seq := Seq} = Net}
) ->
    ok_send(Sock, Ip, Port, rtp_pkt(DtmfPt, MBit, Seq, StartTs, Ssrc, Payload)),
    Net#{seq => (Seq + 1) band 16#FFFF}.

-spec udp_send(
    gen_udp:socket(), inet:ip_address(), inet:port_number(), binary()
) ->
    ok | {error, term()}.
udp_send(Sock, Ip, Port, Bin) ->
    try
        gen_udp:send(Sock, Ip, Port, Bin)
    catch
        error:Why -> {error, Why}
    end.

-spec take_rx_frame(pos_integer(), map()) -> {binary(), map()}.
take_rx_frame(FrameBytes, #{mute_read := true} = F) ->
    {chappe_audio_pcm:silence(FrameBytes div 2), F#{rx_buf => <<>>}};
take_rx_frame(FrameBytes, #{rx_buf := Buf} = F) when
    byte_size(Buf) >= FrameBytes
->
    <<Frame:FrameBytes/binary, Rest/binary>> = Buf,
    {Frame, F#{rx_buf => Rest}};
take_rx_frame(FrameBytes, #{rx_buf := <<>>} = F) ->
    {chappe_audio_pcm:silence(FrameBytes div 2), F};
take_rx_frame(FrameBytes, #{rx_buf := Buf} = F) ->
    Pad = chappe_audio_pcm:silence((FrameBytes - byte_size(Buf)) div 2),
    {<<Buf/binary, Pad/binary>>, F#{rx_buf => <<>>}}.

-spec trim_buf(binary(), pos_integer()) -> binary().
trim_buf(Bin, Max) when byte_size(Bin) > Max ->
    binary:part(Bin, byte_size(Bin) - Max, Max);
trim_buf(Bin, _Max) ->
    Bin.

-spec deliver_taps(map(), atom(), pid(), binary(), binary()) -> ok.
deliver_taps(Taps, _Tag, _Self, _RxPcm, _TxPcm) when map_size(Taps) =:= 0 ->
    ok;
deliver_taps(Taps, Tag, Self, RxPcm, TxPcm) ->
    maps:foreach(
        fun(Pid, #{dir := Dir, max_queue := MaxQ}) ->
            send_tap(Pid, Dir, MaxQ, Tag, Self, RxPcm, TxPcm)
        end,
        Taps
    ).

send_tap(Pid, read, MaxQ, Tag, Self, RxPcm, _TxPcm) ->
    bounded_send(Pid, MaxQ, {Tag, Self, {audio, read, RxPcm}});
send_tap(Pid, write, MaxQ, Tag, Self, _RxPcm, TxPcm) ->
    bounded_send(Pid, MaxQ, {Tag, Self, {audio, write, TxPcm}});
send_tap(Pid, both, MaxQ, Tag, Self, RxPcm, TxPcm) ->
    Stereo = chappe_audio_pcm:stereo_interleave(RxPcm, TxPcm),
    bounded_send(Pid, MaxQ, {Tag, Self, {audio, both, Stereo}}).

-spec run_detectors(binary(), map(), fun((term()) -> ok)) -> map().
run_detectors(_RxPcm, Dets, _Emit) when map_size(Dets) =:= 0 ->
    Dets;
run_detectors(RxPcm, Dets, Emit) ->
    maps:map(
        fun(Name, {Fun, Acc}) ->
            {Events, Acc1} = Fun(RxPcm, Acc),
            [Emit({detector, Name, Ev}) || Ev <- Events],
            {Fun, Acc1}
        end,
        Dets
    ).

-spec bounded_send(pid(), pos_integer(), term()) -> ok.
bounded_send(Pid, MaxQ, Msg) ->
    case process_info(Pid, message_queue_len) of
        {message_queue_len, N} when N < MaxQ ->
            Pid ! Msg,
            ok;
        _ ->
            ok
    end.

-spec build_info(
    inet:port_number(),
    fmt(),
    map(),
    chappe_audio_ep_media:media(),
    map(),
    map()
) -> map().
build_info(
    Port,
    #{rate := Rate, codec := Codec, pt := Pt, dtmf_pt := DtmfPt},
    #{remote := Remote, latched := Latched},
    Media,
    #{echo := Echo, mute_read := MR, mute_write := MW},
    Stats
) ->
    #{
        port => Port,
        rate => Rate,
        codec => Codec,
        pt => Pt,
        dtmf_pt => DtmfPt,
        remote => Remote,
        latched => Latched,
        playing => chappe_audio_ep_media:play_active(Media),
        recording => chappe_audio_ep_media:rec_active(Media),
        echo => Echo,
        mute_read => MR,
        mute_write => MW,
        stats => Stats
    }.

%% ---- internal ----

send_l16_10ms(
    Sock, {Ip, Port}, Pt, Chunk, #{ssrc := Ssrc, seq := Seq, ts := Ts} = Net
) ->
    Pkt = rtp_pkt(Pt, 0, Seq, Ts, Ssrc, chappe_audio_pcm:l16_to_net(Chunk)),
    ok_send(Sock, Ip, Port, Pkt),
    Net#{seq => (Seq + 1) band 16#FFFF, ts => (Ts + 480) band 16#FFFFFFFF}.

ok_send(Sock, Ip, Port, Bin) ->
    _ = udp_send(Sock, Ip, Port, Bin),
    ok.

rtp_pkt(Pt, MBit, Seq, Ts, Ssrc, Payload) ->
    <<2:2, 0:1, 0:1, 0:4, MBit:1, Pt:7, Seq:16, Ts:32, Ssrc:32,
        Payload/binary>>.

rtp_payload(P, X, CC, Bin) ->
    Skip = CC * 4,
    case Bin of
        <<_:Skip/binary, Rest/binary>> -> rtp_ext(P, X, Rest);
        _ -> error
    end.

rtp_ext(P, 1, <<_:16, Len:16, Rest/binary>>) ->
    Skip = Len * 4,
    case Rest of
        <<_:Skip/binary, Body/binary>> -> rtp_pad(P, Body);
        _ -> error
    end;
rtp_ext(_P, 1, _) ->
    error;
rtp_ext(P, 0, Body) ->
    rtp_pad(P, Body).

rtp_pad(0, Body) ->
    {ok, Body};
rtp_pad(1, <<>>) ->
    error;
rtp_pad(1, Body) ->
    case binary:last(Body) of
        N when N =< byte_size(Body) ->
            {ok, binary:part(Body, 0, byte_size(Body) - N)};
        _ ->
            error
    end.

default_codec(8000) -> pcma;
default_codec(_) -> l16.

default_pt(pcmu) -> 0;
default_pt(pcma) -> 8;
default_pt(_) -> 96.

valid_codec(8000, C) -> lists:member(C, [pcmu, pcma, l16]);
valid_codec(16000, l16) -> true;
valid_codec(48000, l16) -> true;
valid_codec(_, _) -> false.

valid_pt(Pt) ->
    is_integer(Pt) andalso Pt >= 0 andalso Pt =< 127.

valid_dtmf_pt(undefined, _Pt) -> true;
valid_dtmf_pt(DtmfPt, Pt) -> valid_pt(DtmfPt) andalso DtmfPt =/= Pt.

valid_ip(Ip) ->
    is_tuple(Ip) andalso (tuple_size(Ip) =:= 4 orelse tuple_size(Ip) =:= 8).

valid_ports(undefined) ->
    true;
valid_ports({Lo, Hi}) ->
    is_integer(Lo) andalso is_integer(Hi) andalso Lo > 0 andalso Lo =< Hi andalso
        Hi =< 65535;
valid_ports(_) ->
    false.

valid_remote(undefined) ->
    true;
valid_remote({Ip, P}) ->
    valid_ip(Ip) andalso is_integer(P) andalso P > 0 andalso P =< 65535;
valid_remote(_) ->
    false.
