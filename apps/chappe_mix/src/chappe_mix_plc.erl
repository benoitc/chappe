%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Packet loss concealment for one leg, as plain data: what the leg
%% plays on a tick its jitter buffer (chappe_mix_jbuf) has no frame for,
%% whether the packet was lost or is only late.
%%
%%   - The last frame that played is repeated, faded down from full level
%%     to nothing over three frames (60 ms at either rate). Past them, the
%%     leg is silent until a frame comes.
%%   - Each repeat starts with 2.5 ms blended from the end of the frame
%%     played backwards into its start, so where a repeat begins the
%%     signal goes on from the sample before it instead of jumping: a
%%     plain repeat clicks at every frame edge.
%%   - The first frame that comes after concealment is cross-faded over
%%     its first 2.5 ms from where the concealment would have gone on (from
%%     nothing once it ran out), so the return does not click either.
%%
%% Nothing else is touched: a frame that comes on its tick, after one that
%% did, plays as it came, byte for byte, and a tick before the leg's first
%% frame is silence, as before. The work is on linear samples: a G.711
%% frame is decoded through its law's table and the result encoded back
%% (an 8 kHz room), an L16 frame read and written big-endian (16 kHz). A
%% frame shorter than the room's is silence past its end, as in the mix.
%% test/audit/PERF.md ("Concealment") has the cost.
-module(chappe_mix_plc).

-export([new/2, next/2, stats/1]).

-export_type([plc/0]).

%% ticks concealed in a row at most: 60 ms
-define(RUN, 3).

-record(plc, {
    codec :: chappe_mix_fmt:codec(),
    %% samples in a frame, and in the 2.5 ms blends
    frame :: pos_integer(),
    blend :: pos_integer(),
    %% the last frame that played, as it came; undefined before the first
    last :: binary() | undefined,
    %% ticks in a row without a frame since it, counted up to RUN + 1
    run = 0 :: non_neg_integer(),
    %% what the repeats are made of: last's samples, their start blended
    %% from their end; made on the first tick without a frame
    unit = [] :: [integer()],
    concealed = 0 :: non_neg_integer()
}).

-opaque plc() :: #plc{}.

%% The concealment of a leg of Codec in a room of Frame samples a frame
%% (chappe_mix_fmt:frame/1).
-spec new(chappe_mix_fmt:codec(), pos_integer()) -> plc().
new(Codec, Frame) ->
    #plc{codec = Codec, frame = Frame, blend = max(1, Frame div 8)}.

%% What the leg plays this tick, given what its jitter buffer popped.
-spec next(binary() | silence, plc()) -> {binary() | silence, plc()}.
next(silence, #plc{last = undefined} = P) ->
    {silence, P};
next(silence, #plc{run = Run} = P) when Run >= ?RUN ->
    {silence, P#plc{run = ?RUN + 1}};
next(silence, #plc{run = 0} = P) ->
    conceal(P#plc{unit = unit(P)});
next(silence, P) ->
    conceal(P);
next(Payload, #plc{run = 0} = P) ->
    {Payload, P#plc{last = Payload}};
next(Payload, P) ->
    {resume(Payload, P), P#plc{last = Payload, run = 0, unit = []}}.

%% concealed: the ticks played as concealment.
-spec stats(plc()) -> #{concealed := non_neg_integer()}.
stats(#plc{concealed = N}) ->
    #{concealed => N}.

%% ---- concealing ----

%% Tick Run + 1 of the run: the repeat at the fade's point. Sample I
%% (from 1) of frame K (from 1) takes the gain 1 - ((K - 1) * Frame + I) /
%% (3 * Frame), so the gain falls by the same step at every sample and is
%% 0 on the last sample of the third frame.
conceal(#plc{run = Run, frame = F, unit = Unit} = P) ->
    Out = fade(P#plc.codec, Unit, 3 * F - Run * F - 1, 3 * F),
    {Out, P#plc{run = Run + 1, concealed = P#plc.concealed + 1}}.

fade(l16, Unit, W, D) ->
    fade_l16(Unit, W, D, <<>>);
fade(Law, Unit, W, D) ->
    fade_law(Unit, chappe_mix_g711:encoder(Law), W, D, <<>>).

fade_l16([], _W, _D, Acc) ->
    Acc;
fade_l16([X | Xs], W, D, Acc) ->
    S = X * W div D,
    fade_l16(Xs, W - 1, D, <<Acc/binary, S:16/signed-big>>).

fade_law([], _Enc, _W, _D, Acc) ->
    Acc;
fade_law([X | Xs], Enc, W, D, Acc) ->
    S = X * W div D,
    fade_law(Xs, Enc, W - 1, D, <<Acc/binary, (element(S + 32769, Enc))>>).

%% The last frame's samples, the first Blend of them going from the end
%% of the frame played backwards (its last sample first) to the frame's
%% own start.
unit(#plc{last = Last, frame = F, blend = B} = P) ->
    Xs = samples(P#plc.codec, Last, F),
    T = list_to_tuple(Xs),
    {Head, Rest} = lists:split(B, Xs),
    mix(
        [element(F + 1 - I, T) || I <- lists:seq(1, B)], Head, 1, B + 1, Rest
    ).

%% From A to B over the samples of both, sample I (from 1) taking
%% (A * (D - I) + B * I) / D, then Tail as it is.
mix([A | As], [B | Bs], I, D, Tail) ->
    [(A * (D - I) + B * I) div D | mix(As, Bs, I + 1, D, Tail)];
mix(_As, _Bs, _I, _D, Tail) ->
    Tail.

%% ---- resuming ----

%% The frame after a run: its first Blend samples cross-faded from where
%% the concealment would have gone on, the rest as it came.
resume(Payload, #plc{codec = Codec, blend = B} = P) ->
    W = chappe_mix_fmt:width(Codec),
    N = min(B, byte_size(Payload) div W),
    <<Head:(N * W)/binary, Rest/binary>> = Payload,
    Xs = mix(going_on(P, N), samples(Codec, Head, N), 1, B + 1, []),
    <<(encode(Codec, Xs))/binary, Rest/binary>>.

%% The next N samples of the concealment after the run: the repeat at
%% the fade's point, nothing once the fade is done.
going_on(#plc{run = Run}, N) when Run >= ?RUN ->
    lists:duplicate(N, 0);
going_on(#plc{run = Run, frame = F, unit = Unit}, N) ->
    D = 3 * F,
    W0 = D - Run * F - 1,
    [
        X * (W0 - I) div D
     || {I, X} <- lists:enumerate(0, lists:sublist(Unit, N))
    ].

%% ---- the format ----

%% N linear samples of a payload, silence past its end.
samples(Codec, Payload, N) ->
    Xs = decode(Codec, Payload),
    Xs ++ lists:duplicate(max(0, N - length(Xs)), 0).

decode(l16, Pcm) -> [X || <<X:16/signed-big>> <= Pcm];
decode(Law, Codes) -> chappe_mix_g711:decode_frame(Law, Codes).

encode(l16, Xs) -> <<<<X:16/signed-big>> || X <- Xs>>;
encode(Law, Xs) -> chappe_mix_g711:encode_frame(Law, Xs).
