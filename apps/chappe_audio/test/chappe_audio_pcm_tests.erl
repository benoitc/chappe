%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_pcm: G.711 decode/encode, L16 endianness, mono/stereo, resample.
-module(chappe_audio_pcm_tests).

-include_lib("eunit/include/eunit.hrl").

%% G.711 as an RTP receiver decodes it (chappe_audio_rtp): the reference
%% values of ITU-T G.711, 16-bit little-endian
g711_decode_test() ->
    D = fun(Law, B) ->
        <<S:16/little-signed>> = chappe_audio_pcm:decode(Law, <<B>>),
        S
    end,
    ?assertEqual(0, D(ulaw, 16#FF)),
    ?assertEqual(-32124, D(ulaw, 16#00)),
    ?assertEqual(32124, D(ulaw, 16#80)),
    ?assertEqual(8, D(alaw, 16#D5)),
    ?assertEqual(-8, D(alaw, 16#55)),
    ?assertEqual(32256, D(alaw, 16#AA)),
    ?assertEqual(
        320, byte_size(chappe_audio_pcm:decode(ulaw, binary:copy(<<0>>, 160)))
    ).

g711_encode_roundtrip_test() ->
    Samples = [0, 100, -100, 1000, -1000, 8000, -8000, 24000, -24000],
    Pcm = <<<<S:16/little-signed>> || S <- Samples>>,
    lists:foreach(
        fun(Law) ->
            Encoded = chappe_audio_pcm:encode(Law, Pcm),
            ?assertEqual(length(Samples), byte_size(Encoded)),
            Decoded = chappe_audio_pcm:decode(Law, Encoded),
            Out = [S || <<S:16/little-signed>> <= Decoded],
            lists:foreach(
                fun({In, Got}) ->
                    Tol = max(32, abs(In) div 16),
                    ?assert(abs(In - Got) =< Tol)
                end,
                lists:zip(Samples, Out)
            )
        end,
        [ulaw, alaw]
    ).

l16_endianness_test() ->
    Pcm = <<1000:16/little-signed, -2500:16/little-signed>>,
    Net = chappe_audio_pcm:l16_to_net(Pcm),
    ?assertEqual(<<1000:16/big-signed, -2500:16/big-signed>>, Net),
    ?assertEqual(Pcm, chappe_audio_pcm:l16_from_net(Net)).

mono_and_stereo_test() ->
    L = <<100:16/little-signed, 200:16/little-signed>>,
    R = <<300:16/little-signed>>,
    Stereo = chappe_audio_pcm:stereo_interleave(L, R),
    ?assertEqual(
        <<100:16/little-signed, 300:16/little-signed, 200:16/little-signed,
            0:16/little-signed>>,
        Stereo
    ),
    ?assertEqual(
        <<200:16/little-signed, 100:16/little-signed>>,
        chappe_audio_pcm:to_mono(2, Stereo)
    ),
    ?assertEqual(L, chappe_audio_pcm:to_mono(1, L)).

resample_test() ->
    Pcm8 = <<<<1000:16/little-signed>> || _ <- lists:seq(1, 160)>>,
    ?assertEqual(Pcm8, chappe_audio_pcm:resample(8000, 8000, Pcm8)),
    Pcm16 = chappe_audio_pcm:resample(8000, 16000, Pcm8),
    ?assertEqual(640, byte_size(Pcm16)),
    ?assertEqual([1000], lists:usort([S || <<S:16/little-signed>> <= Pcm16])),
    Pcm48 = chappe_audio_pcm:resample(16000, 48000, Pcm16),
    ?assertEqual(1920, byte_size(Pcm48)),
    Pcm24 = <<<<-500:16/little-signed>> || _ <- lists:seq(1, 480)>>,
    ?assertEqual(
        640, byte_size(chappe_audio_pcm:resample(24000, 16000, Pcm24))
    ).
