%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc A fixed-depth jitter buffer for one incoming RTP stream, as plain data.
%%
%% Packets are kept by RTP timestamp, that is by the offset of their first
%% sample, so a sender may use any packet size: 10, 20, 30 ms, up to the
%% 200 ms RFC 3551 4.2 asks a receiver to take. The mixer pops one 20 ms
%% frame (160 samples) per tick, whatever the packets were. Timestamps and
%% sequence numbers are extended past their wrap, so reordering inside the
%% buffer is repaired and a wrap is not a gap. Everything is counted in
%% samples: a 20 ms frame is 160 of them at 8 kHz and 320 at 16 kHz, and
%% a sample is one octet of G.711 or two of L16 (new/4). The rules, in the
%% order pop/1 applies them:
%%
%%   - the samples of the next frame are there: play them and move on;
%%   - part of them is missing and later samples are there: the missing
%%     part is lost, play the format's silence for it and move on;
%%   - the buffer runs out inside the frame, or is empty: an underrun.
%%     Play silence and wait, so a packet that is only late (jitter) is
%%     still played instead of dropped, and a frame is never played half
%%     silent because the rest of it has not arrived yet.
%%
%% A gap in timestamps is told from loss by the sequence numbers: when
%% the packet after a gap has the next sequence number, the gap is a pause
%% of a sender that suppresses silence (RFC 3551 4.1), and the playout
%% point jumps over it instead of playing it out; when packets are
%% missing, only their time is played as silence. A packet of the stream
%% that is not audio (comfort noise, an RFC 4733 event: stand_in/3) is not
%% missing audio: its sequence number is skipped like the pause it is.
%%
%% When the buffer runs dry while playing, the first packet past what it
%% held then tells what the dry ticks were (told/2). Audio packets
%% missing before it, whose time starts where the held audio ends or
%% before, make them loss: the time waited dry pays for as much of the
%% missing audio, which is skipped instead of played, the rest plays as
%% lost and counts toward the prefill, so the stream keeps its delay; the
%% burst counts as lost. This holds whether the timestamps keep the lost
%% packets' time (a G.711 leg rtpengine passes through) or leave it out
%% (what rtpengine sends when it transcodes: QUALITY.md, "What loss does
%% to a 16 kHz room"). Otherwise the dry ticks were a late packet or a
%% pause, and so is a sequence number that jumped by more than the run's
%% time and the depth. Once a dry run was loss, the first tick of the
%% next one says dry (pop_why/1), until a pause comes.
%%
%% Playout starts once `prefill' frames' worth of samples are buffered,
%% and again after an underrun. The prefill starts at one frame and grows
%% by one at each underrun, up to depth - 1, but not for a dry run that
%% was loss and lasted no longer than it. Without that, a sender whose
%% 20 ms clock is in phase with the mixer's races the tick on every packet
%% and half its frames play as silence: holding the playout point alone
%% gives no slack, because the late frame is consumed by the very next
%% tick.
%%
%% When the buffer is made asking for it (new/3, new/4), it gives back a
%% frame of delay once that frame went unused for 10 s: in a window of
%% 500 frames played without an underrun, every packet placed while
%% playing started a frame or more past the playout point (its lead).
%% The next frame is then skipped, when a whole one is buffered, and a
%% prefill that grew shrinks by one; so a frame held at a prefill of 1,
%% by a stream that came a frame earlier, goes too. One packet with less
%% lead in the window keeps the frame. Either way the next window
%% starts. A packet placed while the buffer is dry does not count: the
%% packet after a burst comes at the playout point whatever the slack. A
%% dry run that was loss keeps the window, as it keeps the prefill; an
%% underrun that was not, and a new stream, start it over. A stream late
%% less often than once a window gives the frame back and takes it again
%% each time: a tick without a frame, then a skipped one.
%%
%% push/5 drops a packet that ends before the playout point (late) and,
%% past the depth (in frames' worth of samples, plus what a packet longer
%% than a frame holds over one), drops the oldest packets so a sender
%% running faster than the tick cannot grow the latency without bound. A new
%% SSRC, or a jump too large to be loss, restarts the buffer on the new
%% stream.
-module(chappe_mix_jbuf).

-export([new/1, new/2, new/3, new/4, push/4, push/5, stand_in/3, spurt/3]).
-export([pop/1, pop_why/1, stats/1]).

-export_type([jbuf/0]).

%% the frame of an 8 kHz room, what new/1..3 take
-define(FRAME8, 160).
%% a jump of more than this many frames restarts the buffer: 60 s
-define(RESYNC, 3000).
%% frames played without an underrun in a window, after which a frame of
%% delay that went unused is given back: 10 s
-define(SHRINK, 500).
%% a shrink window that starts: no frame played, no packet placed
-define(WINDOW, {0, infinity}).
%% stand-ins kept at most: 5 s of events
-define(STOOD, 256).

-record(jbuf, {
    depth :: pos_integer(),
    %% samples in a frame, octets in a sample
    frame = ?FRAME8 :: pos_integer(),
    width = 1 :: pos_integer(),
    %% the format's silence octet, played for lost samples
    fill :: byte(),
    ssrc :: non_neg_integer() | undefined,
    %% extended timestamp of the next sample to play; undefined before the
    %% first packet
    next :: integer() | undefined,
    %% highest extended timestamp and sequence number seen, the anchors
    %% for extending the next ones
    last_ts :: integer() | undefined,
    last_seq :: integer() | undefined,
    %% by extended timestamp: {extended seq, payload, samples}
    chunks = #{} :: #{integer() => {integer(), binary(), non_neg_integer()}},
    %% the packet last played from, {extended seq, samples}
    prev :: {integer(), non_neg_integer()} | undefined,
    %% frames to hold before playout starts or resumes after an underrun
    prefill = 1 :: pos_integer(),
    playing = false :: boolean(),
    %% a frame of this stream has played
    started = false :: boolean(),
    received = 0 :: non_neg_integer(),
    lost = 0 :: non_neg_integer(),
    late = 0 :: non_neg_integer(),
    dropped = 0 :: non_neg_integer(),
    underruns = 0 :: non_neg_integer(),
    %% the window after which a frame of delay that went unused is given
    %% back (steady/1), and the frames given back so far
    window = ?WINDOW :: window(),
    shrunk = 0 :: non_neg_integer(),
    %% whether a frame of delay that went unused is given back
    shrink = false :: boolean(),
    %% extended sequence numbers of the stream's packets that were not
    %% audio (stand_in/3), and of those that start a talk spurt
    %% (spurt/3), past the last one played
    stood = [] :: [integer()],
    starts = [] :: [integer()],
    %% the buffer ran dry while playing: {ticks without a frame since,
    %% the prefill and the shrink window before, the edge: what was
    %% buffered then}, until a packet past the edge tells what the run
    %% was (told/2)
    dry = none ::
        none
        | {pos_integer(), pos_integer(), window(), edge()},
    %% the last dry run that was loss, none before one and since a pause:
    %% {Seq, Samples}, the lost time before packet Seq it paid for,
    %% skipped instead of played (frame/9). While it is set, the stream
    %% says dry on the first tick it runs dry on.
    loss = none :: none | {integer(), non_neg_integer()}
}).

%% The end of the audio buffered when a dry run began, and the extended
%% sequence number and samples of the packet it ends with.
-type edge() :: {integer(), integer(), non_neg_integer()}.

%% The window after which a frame that went unused is given back: the
%% frames played in it, and the least lead of a packet placed while
%% playing in it, in samples: how far past the playout point the packet
%% starts (place/6); infinity before one.
-type window() :: {non_neg_integer(), integer() | infinity}.

-opaque jbuf() :: #jbuf{}.

%% A buffer of Depth frames for mu-law (silence 0xFF) at 8 kHz.
-spec new(pos_integer()) -> jbuf().
new(Depth) ->
    new(Depth, 16#FF).

%% A buffer of Depth frames that plays Fill for lost samples, at 8 kHz.
-spec new(pos_integer(), byte()) -> jbuf().
new(Depth, Fill) ->
    new(Depth, Fill, false).

%% Shrink: whether a frame of delay is given back once it went unused for
%% 10 s (steady/1).
-spec new(pos_integer(), byte(), boolean()) -> jbuf().
new(Depth, Fill, Shrink) ->
    new(Depth, Fill, Shrink, #{frame => ?FRAME8, width => 1}).

%% A buffer of frames of Frame samples (chappe_mix_fmt:frame/1) of Width
%% octets each (chappe_mix_fmt:width/1): Fill, the format's silence octet,
%% is played Width times for a lost sample.
-spec new(pos_integer(), byte(), boolean(), #{
    frame := pos_integer(), width := pos_integer()
}) -> jbuf().
new(Depth, Fill, Shrink, #{frame := Frame, width := Width}) when
    is_integer(Depth), Depth > 0
->
    #jbuf{
        depth = Depth,
        fill = Fill,
        shrink = Shrink,
        frame = Frame,
        width = Width
    }.

%% A packet of one 20 ms frame, placed by its sequence number alone (its
%% timestamp taken as Seq x the frame).
-spec push(non_neg_integer(), 0..65535, binary(), jbuf()) -> jbuf().
push(Ssrc, Seq, Payload, #jbuf{ssrc = Ssrc, next = Next, frame = F} = J) when
    Next =/= undefined
->
    Ext = chappe_mix_rtp:extend_seq(Seq, J#jbuf.last_seq),
    {Whole, _} = whole(Payload, J),
    place(Ssrc, Ext, Ext * F, Whole, F, J);
push(Ssrc, Seq, Payload, #jbuf{frame = F} = J) ->
    {Whole, _} = whole(Payload, J),
    restart(Ssrc, Seq, Seq * F, Whole, F, J).

%% A packet of the stream that is not audio, on sequence number Seq:
%% comfort noise, an RFC 4733 event, any other payload type. The audio
%% missing for it is a pause in the sender's talk, not a loss: what the
%% buffer plays does not change, pop_why/1 says pause instead of lost for
%% that time.
-spec stand_in(non_neg_integer(), 0..65535, jbuf()) -> jbuf().
stand_in(Ssrc, Seq, #jbuf{ssrc = Ssrc, next = Next} = J) when
    Next =/= undefined
->
    J#jbuf{stood = note(Seq, J#jbuf.stood, J)};
stand_in(_Ssrc, _Seq, J) ->
    J.

%% The audio packet Seq, already pushed, has the marker bit: the first of
%% a talk spurt (RFC 3551 4.1). pop_why/1 says {start, Frame} for the
%% frame that plays it.
-spec spurt(non_neg_integer(), 0..65535, jbuf()) -> jbuf().
spurt(Ssrc, Seq, #jbuf{ssrc = Ssrc, next = Next} = J) when
    Next =/= undefined
->
    J#jbuf{starts = note(Seq, J#jbuf.starts, J)};
spurt(_Ssrc, _Seq, J) ->
    J.

%% Seq, extended, added to Seqs, those already played dropped.
note(Seq, Seqs, J) ->
    Ext = chappe_mix_rtp:extend_seq(Seq, J#jbuf.last_seq),
    Kept = [S || S <- Seqs, not played_seq(S, J)],
    lists:sublist([Ext | Kept], ?STOOD).

played_seq(S, #jbuf{prev = {Played, _}}) -> S =< Played;
played_seq(_S, #jbuf{prev = undefined}) -> false.

%% A packet of samples (one octet each for G.711, two for L16), placed by
%% timestamp. A trailing part of a sample is not a sample.
-spec push(non_neg_integer(), 0..65535, 0..16#FFFFFFFF, binary(), jbuf()) ->
    jbuf().
push(_Ssrc, _Seq, _Ts, <<>>, J) ->
    %% 0 ms: taken, nothing to play
    J#jbuf{received = J#jbuf.received + 1};
push(Ssrc, Seq, Ts, Payload0, #jbuf{ssrc = Ssrc, next = Next} = J) when
    Next =/= undefined
->
    ExtSeq = chappe_mix_rtp:extend_seq(Seq, J#jbuf.last_seq),
    ExtTs = extend_ts(Ts, J#jbuf.last_ts),
    {Payload, Dur} = whole(Payload0, J),
    place(Ssrc, ExtSeq, ExtTs, Payload, Dur, J);
push(Ssrc, Seq, Ts, Payload0, J) ->
    {Payload, Dur} = whole(Payload0, J),
    restart(Ssrc, Seq, Ts, Payload, Dur, J).

%% The whole samples of a payload, and how many.
whole(Payload, #jbuf{width = 1}) ->
    {Payload, byte_size(Payload)};
whole(Payload, #jbuf{width = W}) ->
    N = byte_size(Payload) div W,
    {binary:part(Payload, 0, N * W), N}.

-spec pop(jbuf()) -> {binary() | silence, jbuf()}.
pop(J0) ->
    case pop_why(J0) of
        {lost, J} -> {silence, J};
        {pause, J} -> {silence, J};
        {wait, J} -> {silence, J};
        {dry, J} -> {silence, J};
        {{start, Frame}, J} -> {Frame, J};
        Played -> Played
    end.

%% pop/1, saying why a tick has no frame, and which frame starts a talk
%% spurt; what plays is the same.
%%
%%   - lost: the stream's audio for the tick is missing while later audio
%%     is there: the packet was lost, or will come too late to play;
%%   - pause: no frame, and the playout point has passed the slot of a
%%     packet the sender sent in place of audio (stand_in/3: comfort
%%     noise, an RFC 4733 event) since the last frame played; audio due
%%     on the tick and missing still counts as lost;
%%   - wait: the buffer ran dry or holds its prefill, which a late
%%     packet, a pause in the sender's talk and the start of the stream
%%     all look like until the next packet tells them apart;
%%   - dry: the first tick the buffer runs dry on, on a stream whose
%%     last dry run turned out to be loss (told/2): a loss more likely
%%     than not, which only the next packet confirms; later ticks of the
%%     run wait;
%%   - {start, Frame}: the first frame of a talk spurt: audio after a
%%     pause the buffer jumped over, or a packet with the marker bit
%%     (spurt/3).
-spec pop_why(jbuf()) ->
    {binary() | {start, binary()} | lost | pause | wait | dry, jbuf()}.
pop_why(#jbuf{next = undefined} = J) ->
    {wait, J};
pop_why(#jbuf{playing = false, dry = {_, _, _, {_, ESeq, _}}} = J) ->
    {Ahead, J1} = told(past(ESeq, J), J),
    gate(Ahead, J1);
pop_why(#jbuf{playing = false} = J) ->
    gate(0, J);
pop_why(J) ->
    steady(play(J)).

%% Playout starts, or resumes, once the prefill is buffered, Ahead being
%% lost time known to play before the buffered packets (lost_run/3); a
%% tick short of it waits, and counts toward a dry run.
gate(Ahead, #jbuf{prefill = Prefill, frame = F} = J) ->
    case buffered(J) + Ahead < Prefill * F of
        true -> {waits(J), dry_tick(underrun_tick(J))};
        false -> steady(play(J#jbuf{dry = none}))
    end.

%% prefill_shrunk counts the frames of delay given back (steady/1),
%% whether the prefill shrank with them or was 1 already.
-spec stats(jbuf()) -> #{atom() => non_neg_integer()}.
stats(#jbuf{} = J) ->
    #{
        received => J#jbuf.received,
        lost => J#jbuf.lost,
        late => J#jbuf.late,
        dropped => J#jbuf.dropped,
        underruns => J#jbuf.underruns,
        prefill_shrunk => J#jbuf.shrunk,
        buffered => map_size(J#jbuf.chunks),
        prefill => J#jbuf.prefill
    }.

%% ---- playing ----

%% A tick that played (not an underrun) counts toward the window after
%% which a frame of delay that went unused is given back. When the window
%% holds 500 frames (10 s) and every packet placed while playing in it
%% came a frame or more ahead, the frame went unused and is given back
%% (give_back/1), so a burst long gone, or the 20 ms rtpengine shifts a
%% stream by after a loss, stops costing a frame of latency for the rest
%% of the call. A packet with less lead used the frame, which stays.
%% Either way a new window starts.
steady({_, #jbuf{playing = false}} = Underrun) ->
    Underrun;
steady({Frame, #jbuf{window = {N, Lead}, frame = F, shrink = true} = J}) when
    N + 1 >= ?SHRINK, Lead >= F
->
    {Frame, give_back(J#jbuf{window = ?WINDOW})};
steady({Frame, #jbuf{window = {N, _}, shrink = true} = J}) when
    N + 1 >= ?SHRINK
->
    {Frame, J#jbuf{window = ?WINDOW}};
steady({Frame, #jbuf{window = {N, Lead}} = J}) ->
    {Frame, J#jbuf{window = {N + 1, Lead}}}.

%% A frame of delay given back: the next frame's worth of samples
%% dropped, when a whole one is buffered, and a prefill that grew taken
%% back by one. At a prefill of 1 with no whole frame to drop, nothing is
%% given back.
give_back(#jbuf{frame = F} = J) ->
    given_back(buffered(J) >= F andalso next_frame(J), J).

given_back({done, _, Pos, Prev1, _, _, _}, #jbuf{prefill = P} = J) ->
    (played(Pos, Prev1, J#jbuf.chunks, J))#jbuf{
        prefill = max(1, P - 1), shrunk = J#jbuf.shrunk + 1
    };
given_back(_Short, #jbuf{prefill = P} = J) when P > 1 ->
    J#jbuf{prefill = P - 1, shrunk = J#jbuf.shrunk + 1};
given_back(_Short, J) ->
    J.

%% A 20 ms packet right at the playout point is the frame as it came.
play(#jbuf{next = Next, chunks = Chunks, frame = F} = J) ->
    case maps:find(Next, Chunks) of
        {ok, {Seq, Payload, F}} ->
            {
                start(lists:member(Seq, J#jbuf.starts), Payload),
                played(
                    Next + F, {Seq, F}, maps:remove(Next, Chunks), J
                )
            };
        _ ->
            assemble(J)
    end.

%% The next frame's samples from the playout point (see frame/9).
next_frame(#jbuf{next = Next, chunks = Chunks, prev = Prev} = J) ->
    Sorted = lists:keysort(1, maps:to_list(Chunks)),
    frame(Sorted, Next, J#jbuf.frame, Prev, fmt(J), [], false, false, false).

%% {fill octet, octets per sample, stand-ins, loss}, what frame/9 fills
%% and skips with.
fmt(J) ->
    {J#jbuf.fill, J#jbuf.width, J#jbuf.stood, J#jbuf.loss}.

assemble(#jbuf{chunks = Chunks} = J) ->
    case next_frame(J) of
        {done, _Acc, Pos, Prev1, false, true, _} ->
            %% nothing of the stream in this frame: lost, played as a
            %% pause when the sender stopped sending audio before it
            {why_lost(J), (played(Pos, Prev1, Chunks, J))#jbuf{
                lost = J#jbuf.lost + 1
            }};
        {done, Acc, Pos, Prev1, Taken, Filled, Jumped} when Taken ->
            Lost =
                case Filled of
                    true -> J#jbuf.lost + 1;
                    false -> J#jbuf.lost
                end,
            Frame = iolist_to_binary(lists:reverse(Acc)),
            Start = Jumped orelse starts(Pos, J),
            {start(Start, Frame), (played(Pos, Prev1, Chunks, J))#jbuf{
                lost = Lost
            }};
        short ->
            {first_dry(waits(J), J), underrun(J)}
    end.

%% The tick the buffer runs dry on waits, as on a pause or a late packet,
%% unless the stream's last dry run was loss: then it says dry.
first_dry(wait, #jbuf{loss = {_, _}}) -> dry;
first_dry(Why, _J) -> Why.

%% A lost frame plays as a pause when a packet that was not audio comes
%% after the last one played and before the missing audio this frame
%% stands for: the playout point passed the stand-in's slot first.
why_lost(#jbuf{stood = []}) ->
    lost;
why_lost(#jbuf{prev = undefined}) ->
    lost;
why_lost(J) ->
    passed(due(J), lost, J).

%% A tick without a frame that the buffer waits on is a pause once a
%% packet that was not audio came after the last one played, before any
%% audio there.
waits(#jbuf{stood = []}) ->
    wait;
waits(J) ->
    passed(next_seq(J), wait, J).

%% pause when a stand-in's sequence number lies between the last packet
%% played and Upto, else Kind.
passed(Upto, Kind, #jbuf{prev = {PSeq, _}, stood = Stood}) ->
    case stood(PSeq, Upto, Stood) of
        [] -> Kind;
        _ -> pause
    end;
passed(_Upto, Kind, _J) ->
    Kind.

%% The stand-ins (stand_in/3) after sequence number PSeq, before Upto.
stood(PSeq, Upto, Stood) ->
    [S || S <- Stood, S > PSeq, S < Upto].

%% The sequence number of the missing audio a lost frame stands for: the
%% audio packets missing between the last one played and the next one
%% there take the gap's time in order, stand-ins none (resume_at/4).
due(#jbuf{prev = {PSeq, PDur}, stood = Stood, next = Next} = J) ->
    {Ts, Seq} = next_chunk(J),
    Missing = [
        S
     || S <- lists:seq(PSeq + 1, Seq - 1), not lists:member(S, Stood)
    ],
    Start = Ts - length(Missing) * PDur,
    lists:nth(min(length(Missing), 1 + max(0, Next - Start) div PDur), Missing).

%% The sequence number of the first packet past the playout point.
next_seq(J) ->
    element(2, next_chunk(J)).

%% The timestamp and sequence number of the first packet past the
%% playout point, {infinity, infinity} when there is none.
next_chunk(#jbuf{next = Next, chunks = Chunks}) ->
    maps:fold(
        fun
            (Ts, {Seq, _, Dur}, Min) when Ts + Dur > Next ->
                min({Ts, Seq}, Min);
            (_Ts, _Chunk, Min) ->
                Min
        end,
        {infinity, infinity},
        Chunks
    ).

%% Whether a packet played from the playout point to Pos starts a talk
%% spurt.
starts(_Pos, #jbuf{starts = []}) ->
    false;
starts(Pos, #jbuf{next = Next, chunks = Chunks, starts = Starts}) ->
    maps:fold(
        fun(Ts, {Seq, _, Dur}, Acc) ->
            Acc orelse
                (Ts < Pos andalso Ts + Dur > Next andalso
                    lists:member(Seq, Starts))
        end,
        false,
        Chunks
    ).

start(true, Frame) -> {start, Frame};
start(false, Frame) -> Frame.

%% Fill Need samples from Pos on. Returns {done, Acc, NextPos, Prev,
%% Taken, Filled, Jumped}, Jumped when it skipped a pause in the sender's
%% talk, or short when the stream runs out first.
frame(_Chunks, Pos, 0, Prev, _Fill, Acc, Taken, Filled, Jumped) ->
    {done, Acc, Pos, Prev, Taken, Filled, Jumped};
frame([], _Pos, _Need, _Prev, _Fill, _Acc, _Taken, _Filled, _Jumped) ->
    short;
frame(
    [{Ts, {_, _, Dur}} | Rest], Pos, Need, Prev, Fill, Acc, Taken, Filled, Jm
) when
    Ts + Dur =< Pos
->
    frame(Rest, Pos, Need, Prev, Fill, Acc, Taken, Filled, Jm);
frame(
    [{Ts, {Seq, Bin, Dur}} | _] = Chunks, Pos, Need, _Prev, Fill, Acc, _, F, Jm
) when
    Ts =< Pos
->
    N = min(Need, Ts + Dur - Pos),
    Part = samples(Bin, Pos - Ts, N, Fill),
    frame(
        Chunks, Pos + N, Need - N, {Seq, Dur}, Fill, [Part | Acc], true, F, Jm
    );
frame(
    [{Ts, {Seq, _, _}} | _] = Chunks, Pos0, Need, Prev, Fill, Acc, Taken, F, Jm
) ->
    %% a gap: a pause in the sender's talk is skipped, lost packets are
    %% filled for their own time only, less what a dry run paid for
    Resume = resume_at(Ts, Seq, Prev, Fill),
    Pos = max(Pos0, skip_to(Ts, Seq, Resume, Fill)),
    N = min(Need, Ts - Pos),
    Gap = gap(N, Fill),
    frame(
        Chunks,
        Pos + N,
        Need - N,
        Prev,
        Fill,
        [Gap | Acc],
        Taken,
        F orelse N > 0,
        Jm orelse Resume > Pos0
    ).

%% Where the stream picks up again before the packet at Ts: its own
%% start, less the time of the audio packets missing between the last one
%% played and it. A packet that was not audio (stand_in/3) is not missing
%% audio: its time is a pause, skipped like one.
resume_at(Ts, _Seq, undefined, _Fmt) ->
    Ts;
resume_at(Ts, Seq, {PSeq, PDur}, {_Fill, _W, Stood, _Skip}) ->
    Pause = length(stood(PSeq, Seq, Stood)),
    Ts - max(0, Seq - PSeq - 1 - Pause) * PDur.

%% Past the lost time before the packet Seq at Ts that a dry run paid for
%% (lost_run/3), from Resume, where that lost time starts.
skip_to(Ts, Seq, Resume, {_Fill, _W, _Stood, {Seq, Paid}}) ->
    min(Ts, Resume + Paid);
skip_to(_Ts, _Seq, Resume, _Fmt) ->
    Resume.

%% N samples from sample Off of a payload, Fmt being fmt/1's; a payload
%% shorter than its duration (push/4) is silence past its end.
samples(Bin, Off, N, {_Fill, W, _, _}) when (Off + N) * W =< byte_size(Bin) ->
    binary:part(Bin, Off * W, N * W);
samples(Bin, Off, N, {Fill, W, _, _}) when Off * W < byte_size(Bin) ->
    Have = byte_size(Bin) - Off * W,
    <<
        (binary:part(Bin, Off * W, Have))/binary,
        (binary:copy(<<Fill>>, N * W - Have))/binary
    >>;
samples(_Bin, _Off, N, Fmt) ->
    gap(N, Fmt).

%% N samples of silence
gap(N, {Fill, W, _, _}) ->
    binary:copy(<<Fill>>, N * W).

played(Pos, Prev, Chunks, J) ->
    J#jbuf{
        next = Pos,
        prev = Prev,
        chunks = maps:filter(
            fun(Ts, {_, _, Dur}) -> Ts + Dur > Pos end, Chunks
        ),
        playing = true,
        started = true
    }.

%% The buffer ran dry while playing: the prefill grows, and a dry run
%% starts that the first packet past what is buffered tells apart
%% (told/2).
underrun(#jbuf{prefill = Prefill0, window = Window0} = J) ->
    Prefill = min(Prefill0 + 1, max(1, J#jbuf.depth - 1)),
    underrun_tick(J#jbuf{
        playing = false,
        prefill = Prefill,
        window = ?WINDOW,
        dry = dry_run(edge(J), Prefill0, Window0)
    }).

dry_run(none, _Prefill0, _Window0) -> none;
dry_run(Edge, Prefill0, Window0) -> {1, Prefill0, Window0, Edge}.

%% The edge of what is buffered: {end, sequence number, samples} of the
%% packet the buffered audio ends with, the one last played when nothing
%% is (it ends at the playout point); none when there is neither.
edge(#jbuf{next = Next, chunks = Chunks, prev = Prev}) ->
    From =
        case Prev of
            {PSeq, PDur} -> {Next, PSeq, PDur};
            undefined -> none
        end,
    maps:fold(
        fun
            (Ts, {Seq, _, Dur}, Acc) when Ts + Dur > Next ->
                max_edge({Ts + Dur, Seq, Dur}, Acc);
            (_Ts, _Chunk, Acc) ->
                Acc
        end,
        From,
        Chunks
    ).

max_edge(E, none) -> E;
max_edge(E, Acc) -> max(E, Acc).

%% The timestamp and sequence number of the first packet past the edge's,
%% ESeq, {infinity, infinity} when none has come.
past(ESeq, #jbuf{chunks = Chunks}) ->
    maps:fold(
        fun
            (Ts, {Seq, _, _}, Min) when Seq > ESeq -> min({Ts, Seq}, Min);
            (_Ts, _Chunk, Min) -> Min
        end,
        {infinity, infinity},
        Chunks
    ).

%% A tick waited out after the buffer ran dry counts toward the run.
dry_tick(#jbuf{dry = {Ticks, Prefill0, Window0, Edge}} = J) ->
    J#jbuf{dry = {Ticks + 1, Prefill0, Window0, Edge}};
dry_tick(J) ->
    J.

%% ---- telling a dry run apart ----

%% The first packet past the edge of what was buffered when the buffer
%% ran dry (past/2), at Ts with sequence number Seq, tells what the dry
%% ticks were. Owed is the time of the audio packets missing between the
%% edge's packet and it, stand-ins not counted (resume_at/4); Ts - Owed
%% is where its audio would resume had they come. Returns the lost time
%% known to play before it (lost_run/3), 0 when none.
%%
%%   - a pause: a packet that was not audio came after the edge's, the
%%     packet has the marker bit, its timestamp moved on past the edge
%%     with the next sequence number, it moved on by more than Owed,
%%     Owed is more than the run's time and the depth (a sequence number
%%     that jumped, not a burst), or the run lasted longer than the edge
%%     plus Owed and the depth (a quiet pause whose comfort noise never
%%     reached the mixer, or right after a missing packet). The buffer
%%     goes on as before, and the stream no longer says dry;
%%   - late: no audio missing, the packet at the edge or behind it. The
%%     buffer goes on as before;
%%   - loss: audio missing, and its time starts at the edge or before
%%     it (lost_run/3).
told({infinity, _}, J) ->
    {0, J};
told({Ts, Seq}, #jbuf{dry = {_, _, _, {_, ESeq, EDur}}} = J) ->
    Paused =
        stood(ESeq, Seq, J#jbuf.stood) =/= [] orelse
            lists:member(Seq, J#jbuf.starts),
    Owed = Ts - resume_at(Ts, Seq, {ESeq, EDur}, fmt(J)),
    dry_was(Paused, {Ts, Seq}, Owed, J).

dry_was(true, _At, _Owed, J) ->
    {0, J#jbuf{dry = none, loss = none}};
dry_was(
    false, {Ts, _} = At, Owed, #jbuf{dry = {Ticks, _, _, {End, _, _}}} = J
) when
    Owed > 0,
    Ts - Owed =< End,
    Owed =< (Ticks + J#jbuf.depth) * J#jbuf.frame,
    Ticks * J#jbuf.frame =<
        (End - J#jbuf.next) + Owed + J#jbuf.depth * J#jbuf.frame
->
    lost_run(At, Owed, J);
dry_was(false, {Ts, _}, 0, #jbuf{dry = {_, _, _, {End, _, _}}} = J) when
    Ts =< End
->
    {0, J#jbuf{dry = none}};
dry_was(false, _At, _Owed, J) ->
    {0, J#jbuf{dry = none, loss = none}}.

%% A dry run that was loss, Owed of audio missing before the packet Seq
%% at Ts. The ticks waited dry paid for up to Owed of it: that much is
%% skipped instead of played (skip_to/4), so the loss adds no delay; the
%% rest, the Ahead returned, plays as lost before the packet and counts
%% toward the prefill (gate/2), so the stream keeps the lag it had.
%% rtpengine leaves a lost packet's time out of the timestamps: the
%% packet after a burst then starts at the edge, nothing missing before
%% it in time, and Ahead is 0. The missing time that will not play counts
%% as lost, the rest counts as it plays. When the run lasted no longer
%% than the audio it waited on (the edge's packet past the playout point
%% and the missing time, in whole ticks), the prefill and the shrink
%% window go back to what they were: a loss is not lateness. A longer run
%% was lateness too, and keeps the grown prefill.
lost_run({Ts, Seq}, Owed, #jbuf{dry = {Ticks, Prefill0, Window0, Edge}} = J) ->
    #jbuf{next = Next, frame = F} = J,
    {End, _, _} = Edge,
    Paid = Ticks * F,
    Skip = min(Owed, Paid),
    Ahead = max(0, Ts - max(End, Ts - Owed + Skip)),
    J1 = J#jbuf{
        loss = {Seq, Skip},
        lost = J#jbuf.lost + ceil_div(Owed - Ahead, F),
        dry = none
    },
    case Paid =< ceil_div(End - Next + Owed, F) * F of
        true -> {Ahead, J1#jbuf{prefill = Prefill0, window = Window0}};
        false -> {Ahead, J1}
    end.

ceil_div(A, B) ->
    (A + B - 1) div B.

%% An empty tick counts once the stream has played.
underrun_tick(#jbuf{started = true} = J) ->
    J#jbuf{underruns = J#jbuf.underruns + 1};
underrun_tick(J) ->
    J.

%% Samples buffered from the playout point on.
buffered(#jbuf{next = Next, chunks = Chunks}) ->
    maps:fold(
        fun(Ts, {_, _, Dur}, Acc) -> Acc + max(0, Ts + Dur - max(Ts, Next)) end,
        0,
        Chunks
    ).

%% ---- placing ----

place(Ssrc, Seq, Ts, Payload, Dur, #jbuf{next = Next} = J) when
    abs(Ts - Next) > ?RESYNC * J#jbuf.frame
->
    restart(Ssrc, Seq, Ts, Payload, Dur, J);
place(_Ssrc, _Seq, Ts, _Payload, Dur, #jbuf{next = Next} = J) when
    Ts + Dur =< Next
->
    J#jbuf{late = J#jbuf.late + 1};
place(_Ssrc, Seq, Ts, Payload, Dur, J) ->
    trim(Dur, J#jbuf{
        chunks = maps:put(Ts, {Seq, Payload, Dur}, J#jbuf.chunks),
        last_ts = max(Ts, J#jbuf.last_ts),
        last_seq = max(Seq, J#jbuf.last_seq),
        received = J#jbuf.received + 1,
        window = lead(Ts, J)
    }).

%% A packet placed while playing counts its lead toward the shrink window:
%% how far past the playout point it starts. One placed while the buffer
%% is dry, or before playout starts, does not: the packet after a burst
%% comes at the playout point whatever the slack.
lead(Ts, #jbuf{playing = true, next = Next, window = {N, Lead}}) ->
    {N, min(Lead, Ts - Next)};
lead(_Ts, #jbuf{window = Window}) ->
    Window.

%% A new stream starts a new window: what the old one played says
%% nothing of the new one's lead.
restart(Ssrc, Seq, Ts, Payload, Dur, J) ->
    J#jbuf{
        ssrc = Ssrc,
        next = Ts,
        last_ts = Ts,
        last_seq = Seq,
        chunks = #{Ts => {Seq, Payload, Dur}},
        prev = undefined,
        playing = false,
        stood = [],
        starts = [],
        dry = none,
        loss = none,
        window = ?WINDOW,
        received = J#jbuf.received + 1
    }.

%% Past the depth, the oldest packets go. A packet longer than a frame
%% (Dur, the one just placed) raises the bound by what it holds over a
%% frame, so a 200 ms sender keeps the packet still playing when the next
%% one comes; for 20 ms packets the bound is the depth.
trim(Dur, #jbuf{depth = Depth, chunks = Chunks, frame = F} = J) ->
    Limit = (Depth - 1) * F + max(F, Dur),
    case map_size(Chunks) > 1 andalso buffered(J) > Limit of
        true ->
            Oldest = lists:min(maps:keys(Chunks)),
            Rest = maps:remove(Oldest, Chunks),
            trim(Dur, J#jbuf{
                chunks = Rest,
                next = lists:min(maps:keys(Rest)),
                prev = undefined,
                dry = none,
                dropped = J#jbuf.dropped + 1
            });
        false ->
            J
    end.

%% Extend a 32-bit timestamp to the cycle closest to the last extended
%% one, as chappe_mix_rtp:extend_seq/2 does for sequence numbers.
extend_ts(Ts, Last) ->
    nearest_ts((Last band (bnot 16#FFFFFFFF)) bor Ts, Last).

nearest_ts(Cand, Last) when Cand - Last > 16#80000000 -> Cand - 16#100000000;
nearest_ts(Cand, Last) when Last - Cand > 16#80000000 -> Cand + 16#100000000;
nearest_ts(Cand, _Last) -> Cand.
