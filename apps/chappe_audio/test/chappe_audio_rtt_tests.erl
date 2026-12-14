%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Unit and loopback UDP tests for RFC 4103 Real-Time Text (T.140 + RFC 2198
%% RED) in chappe_audio_rtt_codec and chappe_audio_rtt.
-module(chappe_audio_rtt_tests).

-include_lib("eunit/include/eunit.hrl").

-define(C, chappe_audio_rtt_codec).

utf8_french_codepoint_splitting_test() ->
    Text = <<"Urgence à l'hôpital: éàçœ€!"/utf8>>,
    %% Split 3 codepoints at a time and reassemble: must never corrupt UTF-8
    Chunks = split_all(Text, 3, []),
    ?assertEqual(Text, iolist_to_binary(Chunks)),
    ?assert(
        lists:all(
            fun(B) ->
                unicode:characters_to_list(B, utf8) =/= {error, [], []}
            end,
            Chunks
        )
    ),
    ?assertEqual({<<>>, Text}, ?C:take_utf8_chars(Text, 0)).

split_all(<<>>, _N, Acc) ->
    lists:reverse(Acc);
split_all(Bin, N, Acc) ->
    {Chunk, Rest} = ?C:take_utf8_chars(Bin, N),
    split_all(Rest, N, [Chunk | Acc]).

red_encode_decode_roundtrip_test() ->
    Hist = [{1000, <<"Bo">>}, {1300, <<"nj">>}],
    Red = ?C:encode_red(98, 1600, <<"our">>, Hist),
    ?assertEqual(
        {ok, [
            {98, 600, <<"Bo">>},
            {98, 300, <<"nj">>},
            {98, 0, <<"our">>}
        ]},
        ?C:decode_red(Red)
    ).

red_omits_expired_14bit_offset_test() ->
    %% Generation 20 s old exceeds RFC 2198 14-bit limit (16383 ms)
    Hist = [{1000, <<"old">>}, {20700, <<"fresh">>}],
    Red = ?C:encode_red(98, 21000, <<"now">>, Hist),
    ?assertEqual(
        {ok, [{98, 300, <<"fresh">>}, {98, 0, <<"now">>}]},
        ?C:decode_red(Red)
    ).

rx_lossless_single_and_double_drop_recovery_test() ->
    Ssrc = 16#11223344,
    Rx0 = ?C:rx_new(#{t140_pt => 98, red_pt => 100}),
    %% Seq 10: BOM + "114 "
    P10 = red_pkt(
        true, 100, 10, 1000, Ssrc, 98, <<(?C:bom())/binary, "114 ">>, []
    ),
    %% Seq 11: "Urg" (DROPPED)
    %% Seq 12: "enc" (DROPPED)
    %% Seq 13: "e!" carrying R2="Urg", R1="enc", P="e!"
    Hist13 = [{1300, <<"Urg">>}, {1600, <<"enc">>}],
    P13 = red_pkt(false, 100, 13, 1900, Ssrc, 98, <<"e!">>, Hist13),
    {Ev1, Rx1} = ?C:rx_packet(P10, Rx0),
    ?assertEqual([{text, <<"114 ">>}], Ev1),
    %% Both dropped packets recovered with ZERO loss marker
    {Ev2, Rx2} = ?C:rx_packet(P13, Rx1),
    ?assertEqual([{text, <<"Urgence!">>}], Ev2),
    %% Duplicate / stale packet 12 ignored cleanly
    P12 = red_pkt(false, 100, 12, 1600, Ssrc, 98, <<"enc">>, [{1300, <<"Urg">>}]),
    ?assertEqual({[], Rx2}, ?C:rx_packet(P12, Rx2)).

rx_unrecoverable_loss_emits_fffd_and_loss_event_test() ->
    Ssrc = 16#55667788,
    Rx0 = ?C:rx_new(#{t140_pt => 98, red_pt => 100}),
    P1 = red_pkt(true, 100, 1, 1000, Ssrc, 98, <<"A">>, []),
    %% Drop seq 2, 3, 4 (3 packets lost > R=2 redundancy)
    %% Seq 5 carries R2="C", R1="D", P="E" (seq 2 "B" is permanently lost)
    P5 = red_pkt(false, 100, 5, 2200, Ssrc, 98, <<"E">>, [
        {1600, <<"C">>}, {1900, <<"D">>}
    ]),
    {[{text, <<"A">>}], Rx1} = ?C:rx_packet(P1, Rx0),
    {Ev2, _Rx2} = ?C:rx_packet(P5, Rx1),
    ?assertEqual(
        [{loss, 1}, {text, <<(?C:missing_text())/binary, "CDE">>}], Ev2
    ).

rx_seq_wraparound_16bit_test() ->
    Ssrc = 16#AABBCCDD,
    Rx0 = ?C:rx_new(#{t140_pt => 98, red_pt => 100}),
    P65535 = red_pkt(true, 100, 65535, 1000, Ssrc, 98, <<"X">>, []),
    %% Drop seq 0 ("Y"), arrive at seq 1 ("Z") with R1="Y"
    P1 = red_pkt(false, 100, 1, 1600, Ssrc, 98, <<"Z">>, [{1300, <<"Y">>}]),
    {[{text, <<"X">>}], Rx1} = ?C:rx_packet(P65535, Rx0),
    {Ev2, _Rx2} = ?C:rx_packet(P1, Rx1),
    ?assertEqual([{text, <<"YZ">>}], Ev2).

rx_plain_t140_without_red_test() ->
    Ssrc = 42,
    Rx0 = ?C:rx_new(#{t140_pt => 98, red_pt => undefined}),
    P1 = ?C:pack_rtp(true, 98, 10, 1000, {Ssrc, <<"Hi">>}),
    P3 = ?C:pack_rtp(false, 98, 12, 1600, {Ssrc, <<"!">>}),
    {[{text, <<"Hi">>}], Rx1} = ?C:rx_packet(P1, Rx0),
    {Ev2, _Rx2} = ?C:rx_packet(P3, Rx1),
    ?assertEqual(
        [{loss, 1}, {text, <<(?C:missing_text())/binary, "!">>}], Ev2
    ).

loopback_udp_rtt_session_and_trailing_redundancy_test() ->
    {ok, _} = application:ensure_all_started(chappe_audio),
    Self = self(),
    {ok, B} = chappe_audio:rtt(#{
        owner => Self, tx_interval_ms => 30, redundancy => 2
    }),
    PortB = chappe_audio_rtt:port(B),
    {ok, A} = chappe_audio:rtt(#{
        owner => Self,
        remote => {{127, 0, 0, 1}, PortB},
        tx_interval_ms => 30,
        redundancy => 2
    }),
    PortA = chappe_audio_rtt:port(A),
    ok = chappe_audio_rtt:set_remote(B, #{remote => {{127, 0, 0, 1}, PortA}}),

    MsgA = <<"Bonjour 114, besoin d'aide à Lyon"/utf8>>,
    ok = chappe_audio_rtt:send(A, MsgA),
    ok = chappe_audio_rtt:send_newline(A),
    GotAtB = collect_text(B, byte_size(MsgA) + byte_size(?C:newline()), <<>>),
    ?assertEqual(<<MsgA/binary, (?C:newline())/binary>>, GotAtB),

    %% Wait briefly for trailing empty-primary RED flushes (RFC 4103 5.2)
    timer:sleep(150),
    InfoA = chappe_audio_rtt:info(A),
    ?assert(maps:get(tx_packets, InfoA) >= 3),

    %% Bidirectional reply B -> A
    MsgB = <<"Secours en route"/utf8>>,
    ok = chappe_audio_rtt:send(B, MsgB),
    GotAtA = collect_text(A, byte_size(MsgB), <<>>),
    ?assertEqual(MsgB, GotAtA),

    ok = chappe_audio_rtt:stop(A),
    ok = chappe_audio_rtt:stop(B).

collect_text(_Pid, TargetBytes, Acc) when byte_size(Acc) >= TargetBytes ->
    Acc;
collect_text(Pid, TargetBytes, Acc) ->
    receive
        {chappe_audio_rtt, Pid, {text, Chunk}} ->
            collect_text(Pid, TargetBytes, <<Acc/binary, Chunk/binary>>)
    after 2000 ->
        Acc
    end.

red_pkt(Marker, RedPt, Seq, Ts, Ssrc, T140Pt, Primary, Hist) ->
    Payload = ?C:encode_red(T140Pt, Ts, Primary, Hist),
    ?C:pack_rtp(Marker, RedPt, Seq, Ts, {Ssrc, Payload}).
