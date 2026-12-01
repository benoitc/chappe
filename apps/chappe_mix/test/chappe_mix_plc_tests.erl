%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% Packet loss concealment (chappe_mix_plc), on its own: a tick without a
%% frame plays the last frame faded down, three ticks at most, then
%% silence; the frame that comes back is cross-faded in; and a stream
%% with no tick missing goes through byte for byte. Every case runs on
%% both G.711 laws at 8 kHz and on L16 at 16 kHz.
-module(chappe_mix_plc_tests).

-include_lib("eunit/include/eunit.hrl").

-export([tone/3, samples/4, rms/2, conceal/2]).

-define(AMP, 8000).
%% not a whole number of periods in 20 ms at either rate: a plain repeat
%% of a frame would jump at every frame edge
-define(FREQ, 437).

fmts() -> [{ulaw, 8000}, {alaw, 8000}, {l16, 16000}].

frame(Rate) -> Rate div 50.

%% the 2.5 ms of the blends, in samples
blend(Rate) -> frame(Rate) div 8.

%% Frame K (from 0) of a steady tone, encoded.
tone(Codec, Rate, K) ->
    samples(Codec, Rate, K * frame(Rate), frame(Rate)).

%% Len samples of the tone from sample From on, encoded.
samples(Codec, Rate, From, Len) ->
    chappe_mix_test_tone:encode(Codec, [
        round(?AMP * math:sin(2 * math:pi() * ?FREQ * I / Rate))
     || I <- lists:seq(From, From + Len - 1)
    ]).

tones(Codec, Rate, Ks) -> [tone(Codec, Rate, K) || K <- Ks].

%% The RMS level of a payload.
rms(Codec, P) ->
    Xs = chappe_mix_test_tone:decode(Codec, P),
    math:sqrt(lists:sum([X * X || X <- Xs]) / length(Xs)).

%% What chappe_mix_plc plays for each of Ins (payloads, or silence for a
%% tick without a frame), and its state at the end.
conceal(Codec, Ins) ->
    Rate =
        case Codec of
            l16 -> 16000;
            _ -> 8000
        end,
    lists:mapfoldl(
        fun chappe_mix_plc:next/2, chappe_mix_plc:new(Codec, frame(Rate)), Ins
    ).

concealed(P) -> maps:get(concealed, chappe_mix_plc:stats(P)).

%% No tick without a frame: every frame plays as it came, short ones too,
%% and nothing is concealed. Ticks before the first frame stay silent.
no_loss_is_unchanged_test() ->
    [
        begin
            Ins =
                [silence, silence] ++ tones(C, R, lists:seq(0, 49)) ++
                    [binary:part(tone(C, R, 50), 0, 10)] ++
                    tones(C, R, lists:seq(51, 60)),
            {Outs, P} = conceal(C, Ins),
            ?assertEqual(Ins, Outs),
            ?assertEqual(0, concealed(P))
        end
     || {C, R} <- fmts()
    ].

nothing_before_the_first_frame_test() ->
    [
        begin
            {Outs, P} = conceal(C, lists:duplicate(5, silence)),
            ?assertEqual(lists:duplicate(5, silence), Outs),
            ?assertEqual(0, concealed(P))
        end
     || {C, _R} <- fmts()
    ].

%% A tick without a frame plays a frame of the format, at about the level
%% of the last one (the fade over it averages 5/6).
lost_frame_is_concealed_test() ->
    [
        begin
            Last = tone(C, R, 9),
            {Outs, P} = conceal(C, tones(C, R, lists:seq(0, 9)) ++ [silence]),
            Out = lists:last(Outs),
            ?assert(is_binary(Out), {C, Out}),
            ?assertEqual(byte_size(Last), byte_size(Out)),
            Ratio = rms(C, Out) / rms(C, Last),
            ?assert(Ratio > 0.7 andalso Ratio < 0.95, {C, Ratio}),
            ?assertEqual(1, concealed(P))
        end
     || {C, R} <- fmts()
    ].

%% Three ticks are concealed, each quieter than the one before, the third
%% fading to nothing; the fourth and later are silence, not counted.
silence_after_three_test() ->
    [
        begin
            {Outs, P} = conceal(
                C, tones(C, R, lists:seq(0, 9)) ++ lists:duplicate(5, silence)
            ),
            [C1, C2, C3, S4, S5] = lists:nthtail(10, Outs),
            [L1, L2, L3] = [rms(C, X) || X <- [C1, C2, C3]],
            ?assert(L1 > L2 andalso L2 > L3 andalso L3 > 0, {C, L1, L2, L3}),
            Tail = lists:last(chappe_mix_test_tone:decode(C, C3)),
            ?assert(abs(Tail) =< 16, {C, Tail}),
            ?assertEqual([silence, silence], [S4, S5]),
            ?assertEqual(3, concealed(P))
        end
     || {C, R} <- fmts()
    ].

%% The frame that comes back is cross-faded over its first 2.5 ms only:
%% the rest of it is the bytes that came.
resume_crossfade_test() ->
    [
        begin
            W = chappe_mix_fmt:width(C),
            B = blend(R) * W,
            Back = tone(C, R, 11),
            {Outs, _} = conceal(
                C, tones(C, R, lists:seq(0, 9)) ++ [silence, Back]
            ),
            Out = lists:last(Outs),
            ?assertEqual(byte_size(Back), byte_size(Out)),
            ?assertNotEqual(binary:part(Back, 0, B), binary:part(Out, 0, B)),
            ?assertEqual(
                binary:part(Back, B, byte_size(Back) - B),
                binary:part(Out, B, byte_size(Out) - B)
            )
        end
     || {C, R} <- fmts()
    ].

%% No click anywhere: from the last frame into the repeats, between them,
%% into silence and back, no step from one sample to the next is much
%% larger than the tone's own largest step (a plain repeat of these
%% frames, or a return without the cross-fade, jumps by up to twice the
%% amplitude). Then 1 to 5 ticks are missing.
no_click_test() ->
    [
        begin
            Clean = lists:append([
                chappe_mix_test_tone:decode(C, F)
             || F <- tones(C, R, lists:seq(0, 9))
            ]),
            Max = max_step(Clean),
            [
                begin
                    Ins =
                        tones(C, R, lists:seq(0, 9)) ++
                            lists:duplicate(K, silence) ++
                            tones(C, R, lists:seq(10 + K, 14 + K)),
                    {Outs, _} = conceal(C, Ins),
                    Xs = lists:append([
                        chappe_mix_test_tone:decode(C, silent(C, R, O))
                     || O <- Outs
                    ]),
                    Step = max_step(Xs),
                    ?assert(Step =< 1.5 * Max, {C, K, Step, Max})
                end
             || K <- lists:seq(1, 5)
            ]
        end
     || {C, R} <- fmts()
    ].

silent(C, R, silence) ->
    binary:copy(
        <<(chappe_mix_fmt:fill(C))>>, frame(R) * chappe_mix_fmt:width(C)
    );
silent(_C, _R, P) ->
    P.

max_step([X | Xs]) ->
    {_, M} = lists:foldl(
        fun(Y, {Prev, M0}) -> {Y, max(M0, abs(Y - Prev))} end, {X, 0}, Xs
    ),
    M.

%% A frame lost again right after the return is concealed from the frame
%% that came, not from the cross-faded one: the concealment of a steady
%% frame is always the same.
loss_after_resume_test() ->
    [
        begin
            F = tone(C, R, 0),
            {Outs, _} = conceal(C, [F, silence, F, silence]),
            [_, C1, _, C1b] = Outs,
            ?assertEqual(C1, C1b)
        end
     || {C, R} <- fmts()
    ].
