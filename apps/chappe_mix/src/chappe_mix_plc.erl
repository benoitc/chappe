%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Packet loss concealment for one leg, as plain data: what the leg
%% plays on a tick whose frame its jitter buffer (chappe_mix_jbuf) knows
%% is lost, or will come too late to play.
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
%% Only a loss starts it. A tick the buffer has no frame for because it
%% ran dry is a late packet, a pause in the sender's talk (silence
%% suppression, RFC 3551 4.1) or the start of the stream, and the next
%% packet alone tells them apart: right after a frame that tick is
%% silence, as it was before concealment, and it ends concealment, so the
%% frame after it plays as it comes. On a stream whose last dry run was
%% loss the buffer says dry for that tick instead, and it starts a
%% concealment like a loss: a pause right after a loss may get up to
%% three faded ticks. Inside a concealment that a loss started, it is
%% concealed like the loss. A pause ends concealment at
%% once: the buffer says pause when its playout point reaches the slot of
%% a packet the sender sent in place of audio, comfort noise or an RFC
%% 4733 event. The first frame of a talk spurt (the buffer says {start,
%% Frame}: a packet with the marker bit, or audio after a pause it jumped
%% over) plays as it came. pause/1 ends concealment from outside: the leg
%% calls it on every tick the room takes nothing from it.
%%
%% So with nothing lost, every frame plays as it came, byte for byte, and
%% every tick without one is silence, as before. The work is on linear
%% samples: a G.711 frame is decoded through its law's table and the
%% result encoded back (an 8 kHz room), an L16 frame read and written
%% big-endian (16 kHz). A frame shorter than the room's is silence past
%% its end, as in the mix. test/audit/PERF.md ("Packet loss concealment")
%% has the cost.
-module(chappe_mix_plc).

-export([new/2, next/2, pause/1, stats/1]).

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
    %% ticks without a frame since it, counted up to RUN; idle when there
    %% is nothing to conceal: before the first frame, after a pause
    run = idle :: idle | non_neg_integer(),
    %% what the repeats are made of: last's samples, their start blended
    %% from their end; made on the first lost tick
    unit = [] :: [integer()],
    concealed = 0 :: non_neg_integer()
}).

-opaque plc() :: #plc{}.

%% The concealment of a leg of Codec in a room of Frame samples a frame
%% (chappe_mix_fmt:frame/1).
-spec new(chappe_mix_fmt:codec(), pos_integer()) -> plc().
new(Codec, Frame) ->
    #plc{codec = Codec, frame = Frame, blend = max(1, Frame div 8)}.

%% What the leg plays this tick, given what its jitter buffer popped
%% (chappe_mix_jbuf:pop_why/1).
-spec next(binary() | {start, binary()} | lost | pause | wait | dry, plc()) ->
    {binary() | silence, plc()}.
next(lost, P) ->
    lost(P);
next(wait, P) ->
    wait(P);
next(dry, #plc{run = 0} = P) ->
    %% right after a frame, on a stream that has lost packets
    lost(P);
next(dry, P) ->
    wait(P);
next(pause, P) ->
    {silence, pause(P)};
next({start, Payload}, P) ->
    %% the first frame of a talk spurt: after a pause, not a loss
    {Payload, P#plc{last = Payload, run = 0, unit = []}};
next(Payload, #plc{run = Run} = P) when Run =:= idle; Run =:= 0 ->
    {Payload, P#plc{last = Payload, run = 0}};
next(Payload, P) ->
    {resume(Payload, P), P#plc{last = Payload, run = 0, unit = []}}.

%% Nothing to conceal from: nothing is concealed until a frame plays,
%% and that frame plays as it comes.
-spec pause(plc()) -> plc().
pause(P) ->
    P#plc{run = idle, unit = []}.

%% concealed: the ticks played as concealment.
-spec stats(plc()) -> #{concealed := non_neg_integer()}.
stats(#plc{concealed = N}) ->
    #{concealed => N}.

%% ---- concealing ----

lost(#plc{run = idle} = P) ->
    {silence, P};
lost(#plc{run = Run} = P) when Run >= ?RUN ->
    {silence, P};
lost(#plc{run = 0} = P) ->
    conceal(P#plc{unit = unit(P)});
lost(P) ->
    conceal(P).

wait(#plc{run = Run} = P) when Run =:= idle; Run =:= 0; Run >= ?RUN ->
    {silence, pause(P)};
wait(P) ->
    conceal(P).

%% Tick Run + 1 without a frame: the repeat at its point of the fade, the
%% gain falling by the same step at every sample, from 1 to 0 over the
%% three frames.
conceal(#plc{run = Run} = P) ->
    {repeat(Run, P), P#plc{run = Run + 1, concealed = P#plc.concealed + 1}}.

repeat(Run, #plc{codec = Codec, unit = Unit}) ->
    chappe_mix_dsp:fade(Codec, Unit, 1 - Run / ?RUN, 1 - (Run + 1) / ?RUN).

%% The last frame's samples, the first Blend of them going from the end
%% of the frame played backwards (its last sample first) to the frame's
%% own start.
unit(#plc{last = Last, frame = F, blend = B} = P) ->
    Xs = samples(P#plc.codec, F, Last),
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

%% The frame after a concealment: its first Blend samples cross-faded
%% from where the concealment would have gone on, the rest as it came.
resume(Payload, #plc{codec = Codec, blend = B} = P) ->
    W = chappe_mix_fmt:width(Codec),
    N = min(B, byte_size(Payload) div W),
    <<Head:(N * W)/binary, Rest/binary>> = Payload,
    Xs = mix(going_on(P, N), samples(Codec, N, Head), 1, B + 1, []),
    <<(chappe_mix_dsp:fade(Codec, Xs, 1.0, 1.0))/binary, Rest/binary>>.

%% The next N samples of the concealment: the start of the repeat it
%% would have played next, nothing once the fade is done.
going_on(#plc{run = Run}, N) when Run >= ?RUN ->
    lists:duplicate(N, 0);
going_on(#plc{run = Run, frame = F, codec = Codec} = P, N) ->
    lists:sublist(samples(Codec, F, repeat(Run, P)), N).

%% The first Frame linear samples of a payload, silence past its end.
samples(Codec, Frame, Payload) ->
    Pcm = chappe_mix_fmt:pcm(Codec, Frame, Payload),
    [X || <<X:16/little-signed>> <= binary:part(Pcm, 0, 2 * Frame)].
