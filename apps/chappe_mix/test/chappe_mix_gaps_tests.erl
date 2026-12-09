%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% The gap check of chappe_mix_test_tone: wav_gaps/3 finds each run of
%% silence over a threshold in a span that should carry audio, at 8 and
%% 16 kHz. A 60 ms hole must be found where it is, whether it holds zeros
%% (missing samples) or a codec's idle noise; clean audio, a quiet but
%% present tone and a hole under the threshold must pass.
-module(chappe_mix_gaps_tests).

-define(EUNIT_NOAUTO, true).
-include_lib("eunit/include/eunit.hrl").

-export([all/0]).

all() ->
    [
        {"gaps: clean_audio_passes", fun clean_audio_passes_test/0},
        {"gaps: hole_of_zeros_is_found", fun hole_of_zeros_is_found_test/0},
        {"gaps: hole_of_noise_is_found", fun hole_of_noise_is_found_test/0},
        {"gaps: quiet_tone_passes", fun quiet_tone_passes_test/0},
        {"gaps: threshold_and_order", fun threshold_and_order_test/0},
        {"gaps: silent_ends_are_gaps", fun silent_ends_are_gaps_test/0}
    ].

-define(MAX_MS, 40).

%% the probe at 16 kHz and its narrow band tones at 8 kHz, 2 s each
signal(16000) ->
    chappe_mix_test_tone:band_probe(2000);
signal(8000) ->
    [T1, T2] = [chappe_mix_test_tone:tone(F, 5000, 16000) || F <- [1000, 2500]],
    lists:zipwith(fun erlang:'+'/2, T1, T2).

%% Samples with Len ms from At ms replaced by Fill(N), N samples
hole(Samples, Rate, At, Len, Fill) ->
    {Before, Rest} = lists:split(At * Rate div 1000, Samples),
    N = Len * Rate div 1000,
    Before ++ Fill(N) ++ lists:nthtail(N, Rest).

zeros(N) -> lists:duplicate(N, 0).

%% a codec's idle noise: under 20 of amplitude (-64 dBFS at most)
noise(N) -> [(I * 7919) rem 41 - 20 || I <- lists:seq(1, N)].

clean_audio_passes_test() ->
    [
        ?assertEqual([], chappe_mix_test_tone:wav_gaps(signal(R), R, ?MAX_MS))
     || R <- [8000, 16000]
    ].

%% A 60 ms hole of zeros 1 s in: one gap, at most 5 ms from where it is,
%% 50 to 60 ms long (whole 5 ms frames inside it)
hole_of_zeros_is_found_test() ->
    [
        begin
            S = hole(signal(R), R, 1003, 60, fun zeros/1),
            ?assertMatch(
                [{_, _}], chappe_mix_test_tone:wav_gaps(S, R, ?MAX_MS)
            ),
            [{At, Ms}] = chappe_mix_test_tone:wav_gaps(S, R, ?MAX_MS),
            ?assert(abs(At - 1003) =< 5, {at, R, At}),
            ?assert(Ms >= 50 andalso Ms =< 60, {ms, R, Ms})
        end
     || R <- [8000, 16000]
    ].

%% The same hole filled with low noise, as a decoder plays with no
%% packet: found too.
hole_of_noise_is_found_test() ->
    [
        ?assertMatch(
            [{_, _}],
            chappe_mix_test_tone:wav_gaps(
                hole(signal(R), R, 1000, 60, fun noise/1), R, ?MAX_MS
            )
        )
     || R <- [8000, 16000]
    ].

%% A tone of 300 amplitude (-40.8 dBFS, its RMS -43.8 dBFS) is quiet
%% audio, not a gap.
quiet_tone_passes_test() ->
    [
        ?assertEqual(
            [],
            chappe_mix_test_tone:wav_gaps(
                chappe_mix_test_tone:tone(1000, 300, 2 * R, R), R, ?MAX_MS
            )
        )
     || R <- [8000, 16000]
    ].

%% A 30 ms hole is under the threshold; two 60 ms holes are two gaps,
%% in order.
threshold_and_order_test() ->
    S = signal(16000),
    ?assertEqual(
        [],
        chappe_mix_test_tone:wav_gaps(
            hole(S, 16000, 500, 30, fun zeros/1), 16000, ?MAX_MS
        )
    ),
    Two = hole(
        hole(S, 16000, 400, 60, fun zeros/1), 16000, 1400, 60, fun zeros/1
    ),
    ?assertMatch(
        [{A, _}, {B, _}] when A < 500 andalso B > 1300,
        chappe_mix_test_tone:wav_gaps(Two, 16000, ?MAX_MS)
    ).

%% Silence at either end of the span is a gap too: the span is what
%% should carry audio.
silent_ends_are_gaps_test() ->
    S = zeros(800) ++ signal(16000) ++ zeros(1600),
    ?assertMatch(
        [{0, 50}, {_, 100}], chappe_mix_test_tone:wav_gaps(S, 16000, ?MAX_MS)
    ).
