%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_ep: bidirectional plain RTP endpoint (8/16/48 kHz, PCMA/PCMU/L16,
%% WAV/tone/stream playback, RFC 4733 DTMF RX/TX + barge-in, mono/stereo store
%% recording with silence termination, echo, mute, tap, detectors, owner cleanup).
-module(chappe_audio_ep_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    option_validation/1,
    play_wav_16k_and_pcma_8k/1,
    play_48k_splits_10ms_packets/1,
    play_playlist_and_dtmf_barge_in/1,
    stream_pcm_tts_injection/1,
    send_dtmf_rfc4733/1,
    record_mono_silence_stop/1,
    record_stereo_max_ms/1,
    echo_mute_tap_and_detector/1,
    stops_with_owner_and_closes_recording/1
]).

-define(LO, {127, 0, 0, 1}).

all() ->
    [
        option_validation,
        play_wav_16k_and_pcma_8k,
        play_48k_splits_10ms_packets,
        play_playlist_and_dtmf_barge_in,
        stream_pcm_tts_injection,
        send_dtmf_rfc4733,
        record_mono_silence_stop,
        record_stereo_max_ms,
        echo_mute_tap_and_detector,
        stops_with_owner_and_closes_recording
    ].

init_per_suite(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "ep_recordings"),
    application:set_env(chappe_audio, storage, #{backend => file, dir => Dir}),
    {ok, _} = application:ensure_all_started(chappe_audio),
    [{rec_dir, Dir} | Config].

end_per_suite(_Config) ->
    ok = application:stop(chappe_audio).

option_validation(_Config) ->
    ?assertEqual(
        {error, {bad_option, rate}}, chappe_audio:endpoint(#{rate => 24000})
    ),
    ?assertEqual(
        {error, {bad_option, codec}},
        chappe_audio:endpoint(#{rate => 16000, codec => pcma})
    ),
    ?assertEqual(
        {error, {bad_option, codec}},
        chappe_audio:endpoint(#{rate => 48000, codec => pcmu})
    ),
    ?assertEqual(
        {error, {bad_option, dtmf_pt}},
        chappe_audio:endpoint(#{
            rate => 8000, codec => pcma, pt => 8, dtmf_pt => 8
        })
    ),
    ?assertEqual(
        {error, {bad_option, ports}},
        chappe_audio:endpoint(#{ports => {5000, 4000}})
    ),
    ?assertEqual({error, badarg}, chappe_audio:endpoint(not_a_map)).

play_wav_16k_and_pcma_8k(_Config) ->
    %% 16 kHz L16 endpoint playing an 8 kHz WAV (resampled)
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    Wav8 = make_wav(8000, 1, tone_pcm(8000, 80)),
    {ok, Ref} = chappe_audio_ep:play(Ep, {wav, Wav8}),
    receive
        {chappe_audio_ep, Ep, {play_done, Ref, eof}} -> ok
    after 2000 -> ct:fail(no_play_done_16k)
    end,
    Pkts16 = collect_udp(PeerSock, 4),
    ?assert(length(Pkts16) >= 4),
    ?assert(
        lists:any(
            fun(<<2:2, _:6, _:1, 96:7, _Seq:16, _Ts:32, _Ssrc:32, Pay/binary>>) ->
                byte_size(Pay) =:= 640 andalso
                    is_float(
                        hd(
                            chappe_audio_pcm:levels(
                                chappe_audio_pcm:l16_from_net(Pay), 1
                            )
                        )
                    )
            end,
            Pkts16
        )
    ),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock),

    %% 8 kHz PCMA (European A-law) endpoint playing a 16 kHz WAV
    {PeerSock2, PeerPort2} = open_peer(),
    {ok, Ep8} = chappe_audio:endpoint(#{
        rate => 8000, codec => pcma, remote => {?LO, PeerPort2}
    }),
    Wav16 = make_wav(16000, 1, tone_pcm(16000, 60)),
    {ok, Ref2} = chappe_audio_ep:play(Ep8, {wav, Wav16}),
    receive
        {chappe_audio_ep, Ep8, {play_done, Ref2, eof}} -> ok
    after 2000 -> ct:fail(no_play_done_pcma)
    end,
    Pkts8 = collect_udp(PeerSock2, 3),
    ?assert(
        lists:any(
            fun(<<2:2, _:6, _:1, 8:7, _Seq:16, _Ts:32, _Ssrc:32, Pay/binary>>) ->
                byte_size(Pay) =:= 160 andalso
                    is_float(
                        hd(
                            chappe_audio_pcm:levels(
                                chappe_audio_pcm:decode(alaw, Pay), 1
                            )
                        )
                    )
            end,
            Pkts8
        )
    ),
    ok = chappe_audio_ep:stop(Ep8),
    gen_udp:close(PeerSock2).

play_48k_splits_10ms_packets(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 48000, remote => {?LO, PeerPort}
    }),
    Wav16 = make_wav(16000, 1, tone_pcm(16000, 60)),
    {ok, Ref} = chappe_audio_ep:play(Ep, {wav, Wav16}),
    receive
        {chappe_audio_ep, Ep, {play_done, Ref, eof}} -> ok
    after 2000 -> ct:fail(no_play_done_48k)
    end,
    Pkts = collect_udp(PeerSock, 6),
    %% At least 3 ticks = 6 packets of 960 bytes (10 ms each), Ts step 480
    ?assert(length(Pkts) >= 6),
    Parsed = [
        {Seq, Ts, byte_size(Pay)}
     || <<2:2, _:6, _:1, 96:7, Seq:16, Ts:32, _Ssrc:32, Pay/binary>> <- Pkts
    ],
    lists:foreach(
        fun({_Seq, _Ts, Size}) -> ?assertEqual(960, Size) end,
        Parsed
    ),
    [{S1, T1, _}, {S2, T2, _} | _] = Parsed,
    ?assertEqual((S1 + 1) band 16#FFFF, S2),
    ?assertEqual((T1 + 480) band 16#FFFFFFFF, T2),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

play_playlist_and_dtmf_barge_in(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    EpPort = chappe_audio_ep:port(Ep),
    {ok, Ref} = chappe_audio_ep:play(
        Ep,
        [{tone, beep}, {silence, 40}, {tone, fr_busy}],
        #{barge_in => true}
    ),
    %% Send RFC 4733 digit '5' with continuation + 3 redundant E=1 packets
    Ts = 5000,
    lists:foreach(
        fun({Seq, Pay}) ->
            Pkt = <<2:2, 0:6, 0:1, 101:7, Seq:16, Ts:32, 99:32, Pay/binary>>,
            ok = gen_udp:send(PeerSock, ?LO, EpPort, Pkt)
        end,
        [
            {1, <<5, 0:1, 0:1, 10:6, 320:16>>},
            {2, <<5, 0:1, 0:1, 10:6, 640:16>>},
            {3, <<5, 1:1, 0:1, 10:6, 960:16>>},
            {4, <<5, 1:1, 0:1, 10:6, 960:16>>},
            {5, <<5, 1:1, 0:1, 10:6, 960:16>>}
        ]
    ),
    receive
        {chappe_audio_ep, Ep, {dtmf, <<"5">>}} -> ok
    after 1000 -> ct:fail(no_dtmf)
    end,
    receive
        {chappe_audio_ep, Ep, {play_done, Ref, barge_in}} -> ok
    after 1000 -> ct:fail(no_barge_in)
    end,
    %% No duplicate digit delivered
    receive
        {chappe_audio_ep, Ep, {dtmf, Dup}} -> ct:fail({duplicate_dtmf, Dup})
    after 100 -> ok
    end,
    ?assertMatch(#{playing := false}, chappe_audio_ep:info(Ep)),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

stream_pcm_tts_injection(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    %% Simulate streaming 24 kHz TTS (like enki_vox Voxtral/OpenAI)
    {ok, Ref} = chappe_audio_ep:stream_start(Ep, #{rate => 24000}),
    Chunk = tone_pcm(24000, 40),
    ok = chappe_audio_ep:push_pcm(Ep, Ref, Chunk),
    ok = chappe_audio_ep:push_pcm(Ep, Ref, Chunk),
    ok = chappe_audio_ep:stream_end(Ep, Ref),
    receive
        {chappe_audio_ep, Ep, {play_done, Ref, eof}} -> ok
    after 2000 -> ct:fail(no_stream_done)
    end,
    Pkts = drain_udp(PeerSock, []),
    ?assert(
        lists:any(
            fun(<<2:2, _:6, _:1, 96:7, _Seq:16, _Ts:32, _Ssrc:32, Pay/binary>>) ->
                [Db] = chappe_audio_pcm:levels(
                    chappe_audio_pcm:l16_from_net(Pay), 1
                ),
                is_float(Db) andalso Db > -30.0
            end,
            Pkts
        )
    ),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

send_dtmf_rfc4733(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    ok = chappe_audio_ep:send_dtmf(Ep, <<"42#">>, #{
        duration_ms => 40, gap_ms => 20
    }),
    timer:sleep(600),
    Pkts = drain_udp(PeerSock, []),
    {Digits, _} = lists:foldl(
        fun
            (
                <<2:2, _:6, _:1, 101:7, _Seq:16, Ts:32, _Ssrc:32, Pay/binary>>,
                {Acc, Rx}
            ) ->
                case chappe_audio_dtmf:rx_packet(Ts, Pay, Rx) of
                    {none, Rx1} -> {Acc, Rx1};
                    {{digit, D}, Rx1} -> {[D | Acc], Rx1}
                end;
            (_, State) ->
                State
        end,
        {[], chappe_audio_dtmf:rx_new()},
        Pkts
    ),
    ?assertEqual([<<"4">>, <<"2">>, <<"#">>], lists:reverse(Digits)),
    %% Overflow and bad option enforcement on live endpoint.
    ?assertEqual(
        {error, {bad_option, dtmf_max_queue}},
        chappe_audio:endpoint(#{rate => 8000, dtmf_max_queue => 0})
    ),
    {ok, Ep2} = chappe_audio:endpoint(#{
        rate => 8000, remote => {?LO, PeerPort}, dtmf_max_queue => 4
    }),
    ok = chappe_audio_ep:set_mute(Ep2, write, true),
    ok = chappe_audio_ep:send_dtmf(Ep2, <<"1234">>),
    ?assertEqual(
        {error, buffer_full}, chappe_audio_ep:send_dtmf(Ep2, <<"5">>)
    ),
    #{dtmf_queue_len := QLen} = chappe_audio_ep:info(Ep2),
    ?assert(QLen =< 4),
    {message_queue_len, MqLen} = process_info(Ep2, message_queue_len),
    ?assert(MqLen < 10),
    ok = chappe_audio_ep:stop(Ep2),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

record_mono_silence_stop(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    EpPort = chappe_audio_ep:port(Ep),
    CallRef = <<"rec-mono-1">>,
    {ok, Ref} = chappe_audio_ep:record_start(Ep, #{
        call_ref => CallRef,
        channels => mono,
        silence_db => -40,
        silence_ms => 120,
        wait_for_speech => true
    }),
    %% Feed 4 loud 20 ms frames so speech is heard, then stop sending (silence)
    Loud = chappe_audio_pcm:l16_to_net(tone_pcm(16000, 20)),
    lists:foreach(
        fun(I) ->
            Pkt =
                <<2:2, 0:6, 0:1, 96:7, I:16, (I * 320):32, 77:32, Loud/binary>>,
            ok = gen_udp:send(PeerSock, ?LO, EpPort, Pkt),
            timer:sleep(20)
        end,
        lists:seq(1, 4)
    ),
    receive
        {chappe_audio_ep, Ep,
            {record_done, Ref, #{id := Id, reason := silence}}} ->
            {ok, #{path := Path}} = chappe_audio_store:get(Id),
            {ok, Bin} = file:read_file(Path),
            ?assertMatch(
                {ok, #{rate := 16000, channels := 1}},
                chappe_audio_wav:info(Bin)
            )
    after 2000 -> ct:fail(no_silence_record_done)
    end,
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

record_stereo_max_ms(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 8000, codec => pcma, remote => {?LO, PeerPort}
    }),
    {ok, _} = chappe_audio_ep:play(Ep, {tone, fr_dial}),
    {ok, Ref} = chappe_audio_ep:record_start(Ep, #{
        call_ref => <<"rec-stereo-1">>,
        channels => stereo,
        max_ms => 120
    }),
    receive
        {chappe_audio_ep, Ep,
            {record_done, Ref, #{
                id := Id, reason := max_ms, duration_ms := Dur
            }}} ->
            ?assert(Dur >= 120),
            {ok, #{path := Path}} = chappe_audio_store:get(Id),
            {ok, Bin} = file:read_file(Path),
            ?assertMatch(
                {ok, #{rate := 8000, channels := 2}}, chappe_audio_wav:info(Bin)
            )
    after 2000 -> ct:fail(no_stereo_record_done)
    end,
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

echo_mute_tap_and_detector(_Config) ->
    {PeerSock, PeerPort} = open_peer(),
    {ok, Ep} = chappe_audio:endpoint(#{
        rate => 16000, remote => {?LO, PeerPort}
    }),
    EpPort = chappe_audio_ep:port(Ep),
    ok = chappe_audio_ep:set_echo(Ep, true),
    ok = chappe_audio_ep:tap(Ep, #{pid => self(), dir => read}),
    Detector = fun(Pcm, Hit) ->
        case {Hit, chappe_audio_pcm:levels(Pcm, 1)} of
            {false, [Db]} when is_float(Db), Db > -25.0 -> {[loud], true};
            _ -> {[], Hit}
        end
    end,
    ok = chappe_audio_ep:add_detector(Ep, energy, {Detector, false}),
    Loud = chappe_audio_pcm:l16_to_net(tone_pcm(16000, 20)),
    ok = gen_udp:send(
        PeerSock,
        ?LO,
        EpPort,
        <<2:2, 0:6, 0:1, 96:7, 1:16, 320:32, 55:32, Loud/binary>>
    ),
    receive
        {chappe_audio_ep, Ep, {detector, energy, loud}} -> ok
    after 1000 -> ct:fail(no_detector_event)
    end,
    receive
        {chappe_audio_ep, Ep, {audio, read, TapPcm}} ->
            ?assertEqual(640, byte_size(TapPcm))
    after 1000 -> ct:fail(no_tap_audio)
    end,
    timer:sleep(80),
    Pkts = drain_udp(PeerSock, []),
    ?assert(
        lists:any(
            fun(<<2:2, _:6, _:1, 96:7, _Seq:16, _Ts:32, _Ssrc:32, Pay/binary>>) ->
                [Db] = chappe_audio_pcm:levels(
                    chappe_audio_pcm:l16_from_net(Pay), 1
                ),
                is_float(Db) andalso Db > -25.0
            end,
            Pkts
        )
    ),
    ok = chappe_audio_ep:set_mute(Ep, write, true),
    timer:sleep(40),
    _ = drain_udp(PeerSock, []),
    timer:sleep(60),
    ?assertEqual([], drain_udp(PeerSock, [])),
    ok = chappe_audio_ep:untap(Ep, self()),
    ok = chappe_audio_ep:remove_detector(Ep, energy),
    ok = chappe_audio_ep:stop(Ep),
    gen_udp:close(PeerSock).

stops_with_owner_and_closes_recording(_Config) ->
    Parent = self(),
    CallRef = <<"owner-death-rec">>,
    Owner = spawn(fun() ->
        {ok, Ep} = chappe_audio:endpoint(#{rate => 8000, codec => pcma}),
        {ok, _} = chappe_audio_ep:record_start(Ep, #{call_ref => CallRef}),
        Parent ! {ep, Ep},
        receive
            die -> ok
        end
    end),
    Ep =
        receive
            {ep, E} -> E
        after 1000 -> ct:fail(no_ep)
        end,
    Mon = monitor(process, Ep),
    timer:sleep(60),
    Owner ! die,
    receive
        {'DOWN', Mon, process, Ep, normal} -> ok
    after 1000 -> ct:fail(ep_did_not_stop)
    end,
    ?assertMatch([#{call_ref := CallRef}], chappe_audio_store:find(CallRef)).

%% ---- helpers ----

open_peer() ->
    {ok, Sock} = gen_udp:open(0, [binary, {ip, ?LO}, {active, false}]),
    {ok, Port} = inet:port(Sock),
    {Sock, Port}.

drain_udp(Sock, Acc) ->
    case gen_udp:recv(Sock, 0, 0) of
        {ok, {_Ip, _Port, Bin}} -> drain_udp(Sock, [Bin | Acc]);
        {error, timeout} -> lists:reverse(Acc)
    end.

collect_udp(Sock, Min) ->
    Deadline = erlang:monotonic_time(millisecond) + 500,
    collect_udp(Sock, Min, Deadline, []).

collect_udp(Sock, Min, _Deadline, Acc) when length(Acc) >= Min ->
    drain_udp(Sock, Acc);
collect_udp(Sock, Min, Deadline, Acc) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    case gen_udp:recv(Sock, 0, Left) of
        {ok, {_Ip, _Port, Bin}} ->
            collect_udp(Sock, Min, Deadline, [Bin | Acc]);
        {error, timeout} ->
            lists:reverse(Acc)
    end.

tone_pcm(Rate, Ms) ->
    {ok, T} = chappe_audio_tone:new(
        #{
            freqs => [1000],
            on_ms => Ms,
            off_ms => 0,
            repeat => 1,
            level_db => -10.0
        },
        Rate
    ),
    {ok, Pcm, _} = chappe_audio_tone:next((Rate * Ms) div 1000, T),
    Pcm.

make_wav(Rate, Channels, Pcm) ->
    Hdr = chappe_audio_wav:header(Rate, Channels, byte_size(Pcm)),
    <<Hdr/binary, Pcm/binary>>.
