%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_tone: built-in ETSI/FR/US/UK profiles, cadences, silence.
-module(chappe_audio_tone_tests).

-include_lib("eunit/include/eunit.hrl").

profiles_valid_test() ->
    Profiles = [
        beep,
        fr_dial,
        fr_ringback,
        fr_busy,
        us_dial,
        us_ringback,
        us_busy,
        uk_busy
    ],
    lists:foreach(
        fun(P) ->
            {ok, Tone} = chappe_audio_tone:new(P, 16000),
            {ok, Frame, _} = chappe_audio_tone:next(320, Tone),
            ?assertEqual(640, byte_size(Frame)),
            [Db] = chappe_audio_pcm:levels(Frame, 1),
            ?assert(is_float(Db) andalso Db > -30.0 andalso Db < 0.0)
        end,
        Profiles
    ),
    ?assertEqual(
        {error, bad_tone}, chappe_audio_tone:new(unknown_profile, 8000)
    ),
    ?assertEqual(
        {error, bad_tone},
        chappe_audio_tone:new(#{freqs => [0], on_ms => 100}, 8000)
    ).

beep_finishes_cleanly_test() ->
    {ok, Tone0} = chappe_audio_tone:new(beep, 8000),
    %% 250 ms at 8000 Hz = 2000 samples = 12.5 frames of 160 samples -> 13 frames
    Frames = drain(160, Tone0, []),
    ?assertEqual(13, length(Frames)),
    lists:foreach(fun(F) -> ?assertEqual(320, byte_size(F)) end, Frames).

fr_busy_cadence_test() ->
    {ok, Tone0} = chappe_audio_tone:new(fr_busy, 8000),
    %% 500 ms on (25 frames of 20 ms), then 500 ms off (25 frames of silence)
    {OnFrames, Tone1} = take(25, 160, Tone0, []),
    {OffFrames, _Tone2} = take(25, 160, Tone1, []),
    [OnDb] = chappe_audio_pcm:levels(hd(OnFrames), 1),
    ?assert(is_float(OnDb) andalso OnDb > -20.0),
    ?assertEqual(['-inf'], chappe_audio_pcm:levels(hd(OffFrames), 1)),
    ?assertEqual(['-inf'], chappe_audio_pcm:levels(lists:last(OffFrames), 1)).

silence_spec_test() ->
    {ok, Sil0} = chappe_audio_tone:new({silence, 60}, 16000),
    Frames = drain(320, Sil0, []),
    ?assertEqual(3, length(Frames)),
    lists:foreach(
        fun(F) -> ?assertEqual(['-inf'], chappe_audio_pcm:levels(F, 1)) end,
        Frames
    ).

drain(Samples, Tone, Acc) ->
    case chappe_audio_tone:next(Samples, Tone) of
        done -> lists:reverse(Acc);
        {ok, F, Tone1} -> drain(Samples, Tone1, [F | Acc])
    end.

take(0, _Samples, Tone, Acc) ->
    {lists:reverse(Acc), Tone};
take(N, Samples, Tone, Acc) ->
    {ok, F, Tone1} = chappe_audio_tone:next(Samples, Tone),
    take(N - 1, Samples, Tone1, [F | Acc]).
