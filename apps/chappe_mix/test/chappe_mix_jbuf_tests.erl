%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_mix_jbuf_tests).

-include_lib("eunit/include/eunit.hrl").

-export([sent/3, stamp/3, later/2, step/2]).

push(J, Seqs) ->
    lists:foldl(
        fun(S, Acc) -> chappe_mix_jbuf:push(1, S, <<S>>, Acc) end, J, Seqs
    ).

pops(J, 0, Acc) ->
    {lists:reverse(Acc), J};
pops(J, N, Acc) ->
    {F, J1} = chappe_mix_jbuf:pop(J),
    pops(J1, N - 1, [F | Acc]).

pops(J, N) -> pops(J, N, []).

empty_test() ->
    {F, _} = chappe_mix_jbuf:pop(chappe_mix_jbuf:new(3)),
    ?assertEqual(silence, F).

in_order_test() ->
    J = push(chappe_mix_jbuf:new(3), [10, 11, 12]),
    ?assertMatch({[<<10>>, <<11>>, <<12>>, silence], _}, pops(J, 4)).

%% Reordering inside the buffer is repaired.
reorder_test() ->
    J = push(chappe_mix_jbuf:new(3), [10, 12, 11]),
    ?assertMatch({[<<10>>, <<11>>, <<12>>], _}, pops(J, 3)).

%% A lost packet plays as one silent frame and the stream carries on.
loss_test() ->
    J = push(chappe_mix_jbuf:new(3), [10, 12, 13]),
    ?assertMatch({[<<10>>, silence, <<12>>, <<13>>], _}, pops(J, 4)).

%% A packet older than the playout point is late: dropped and counted.
late_test() ->
    {_, J0} = pops(push(chappe_mix_jbuf:new(3), [10, 11]), 2),
    J1 = push(J0, [10, 12]),
    ?assertMatch({[<<12>>], _}, pops(J1, 1)),
    ?assertMatch(#{late := 1}, chappe_mix_jbuf:stats(J1)).

%% The frame just behind the playout point is late too, and it must not
%% sit in the buffer where it would never be played but would count
%% against the depth.
late_by_one_test() ->
    {_, J0} = pops(push(chappe_mix_jbuf:new(3), [10, 11]), 2),
    J1 = push(J0, [11]),
    ?assertMatch(#{late := 1, buffered := 0}, chappe_mix_jbuf:stats(J1)).

%% An empty tick is an underrun, not a loss: the playout point waits, so a
%% packet that is only late (jitter) is still played, and nothing counts
%% as lost or late.
underrun_waits_test() ->
    J0 = push(chappe_mix_jbuf:new(3), [10]),
    {[<<10>>, silence], J1} = pops(J0, 2),
    J2 = push(J1, [11, 12]),
    ?assertMatch({[<<11>>, <<12>>], _}, pops(J2, 2)),
    ?assertMatch(#{lost := 0, late := 0}, chappe_mix_jbuf:stats(J2)).

%% After an underrun the buffer waits for one more frame than before it
%% resumes, so a sender whose clock is in phase with the mixer's gets one
%% frame of slack instead of racing the tick forever. The prefill never
%% reaches the depth, where trimming would fight it.
underrun_adds_slack_test() ->
    J0 = push(chappe_mix_jbuf:new(3), [10]),
    ?assertMatch(#{prefill := 1}, chappe_mix_jbuf:stats(J0)),
    {[<<10>>, silence], J1} = pops(J0, 2),
    ?assertMatch(#{prefill := 2}, chappe_mix_jbuf:stats(J1)),
    J2 = push(J1, [11]),
    {[silence], J3} = pops(J2, 1),
    J4 = push(J3, [12]),
    {[<<11>>, <<12>>, silence], J5} = pops(J4, 3),
    ?assertMatch(#{prefill := 2}, chappe_mix_jbuf:stats(J5)).

%% A sender running faster than the tick fills the buffer; past its depth
%% the oldest frames are dropped so latency stays bounded.
overflow_test() ->
    J = push(chappe_mix_jbuf:new(3), [10, 11, 12, 13, 14, 15]),
    {[F | _], J1} = pops(J, 1),
    ?assertEqual(<<13>>, F),
    ?assertMatch(#{dropped := 3}, chappe_mix_jbuf:stats(J1)).

%% A new SSRC is a new stream: the buffer restarts on it.
ssrc_change_test() ->
    J0 = push(chappe_mix_jbuf:new(3), [10, 11]),
    J1 = chappe_mix_jbuf:push(2, 5000, <<"n">>, J0),
    ?assertMatch({[<<"n">>, silence], _}, pops(J1, 2)).

%% Sequence numbers wrap at 16 bits without a gap.
wrap_test() ->
    J = push(chappe_mix_jbuf:new(4), [65534, 65535, 0, 1]),
    {Fs, _} = pops(J, 4),
    ?assertEqual([<<254>>, <<255>>, <<0>>, <<1>>], Fs).

%% ---- packets keyed by timestamp (push/5) ----

%% Count packets of N samples each, numbered from Seq0, timestamps from
%% Ts0 (wrapping at 32 bits); sample I of the stream is byte I rem 256.
pkts(J, Seq0, Ts0, N, Count) ->
    lists:foldl(
        fun(K, Acc) ->
            Ts = (Ts0 + K * N) band 16#FFFFFFFF,
            chappe_mix_jbuf:push(1, Seq0 + K, Ts, bytes(K * N, N), Acc)
        end,
        J,
        lists:seq(0, Count - 1)
    ).

bytes(From, N) -> <<<<(I rem 256)>> || I <- lists:seq(From, From + N - 1)>>.

%% 30 ms packets play out as 20 ms frames, every sample once, in order.
thirty_ms_test() ->
    J = pkts(chappe_mix_jbuf:new(4, 16#FF), 100, 5000, 240, 2),
    {Fs, _} = pops(J, 3),
    ?assertEqual([bytes(0, 160), bytes(160, 160), bytes(320, 160)], Fs).

%% Two 10 ms packets make a frame.
ten_ms_test() ->
    J = pkts(chappe_mix_jbuf:new(3, 16#FF), 7, 0, 80, 4),
    {Fs, J1} = pops(J, 2),
    ?assertEqual([bytes(0, 160), bytes(160, 160)], Fs),
    ?assertMatch(#{dropped := 0, lost := 0}, chappe_mix_jbuf:stats(J1)).

%% A lost 10 ms packet is filled with the silence byte; the frame around
%% it still plays.
ten_ms_loss_test() ->
    J = lists:foldl(
        fun(K, Acc) ->
            chappe_mix_jbuf:push(1, K, K * 80, bytes(K * 80, 80), Acc)
        end,
        chappe_mix_jbuf:new(3, 16#FF),
        [0, 2, 3]
    ),
    {[F1, F2], J1} = pops(J, 2),
    Silence = binary:copy(<<16#FF>>, 80),
    ?assertEqual(<<(bytes(0, 80))/binary, Silence/binary>>, F1),
    ?assertEqual(bytes(160, 160), F2),
    ?assertMatch(#{lost := 1}, chappe_mix_jbuf:stats(J1)).

%% A 200 ms packet is larger than the depth; it is kept whole, not
%% trimmed, and plays over ten ticks.
two_hundred_ms_test() ->
    J = pkts(chappe_mix_jbuf:new(3, 16#FF), 1, 0, 1600, 1),
    {Fs, J1} = pops(J, 11),
    ?assertEqual(
        [bytes(I * 160, 160) || I <- lists:seq(0, 9)], lists:sublist(Fs, 10)
    ),
    ?assertEqual(silence, lists:last(Fs)),
    ?assertMatch(#{dropped := 0}, chappe_mix_jbuf:stats(J1)).

%% The next 200 ms packet comes while a frame of the last one is still to
%% play: both are kept, every sample plays once.
two_hundred_ms_back_to_back_test() ->
    J0 = pkts(chappe_mix_jbuf:new(3, 16#FF), 1, 0, 1600, 1),
    {_, J1} = pops(J0, 9),
    J2 = chappe_mix_jbuf:push(1, 2, 1600, bytes(1600, 1600), J1),
    {Fs, J3} = pops(J2, 11),
    ?assertEqual([bytes(I * 160, 160) || I <- lists:seq(9, 19)], Fs),
    ?assertMatch(#{dropped := 0}, chappe_mix_jbuf:stats(J3)).

%% A frame whose second half has not arrived yet is not played half
%% silent: the tick is an underrun and the half waits for the rest.
half_frame_waits_test() ->
    J = pkts(chappe_mix_jbuf:new(4, 16#FF), 1, 0, 240, 1),
    {[F1, silence], J1} = pops(J, 2),
    ?assertEqual(bytes(0, 160), F1),
    ?assertMatch(#{underruns := 1}, chappe_mix_jbuf:stats(J1)),
    J2 = chappe_mix_jbuf:push(1, 2, 240, bytes(240, 240), J1),
    {[F2, F3], _} = pops(J2, 2),
    ?assertEqual([bytes(160, 160), bytes(320, 160)], [F2, F3]).

%% Silence suppression: the packet after a pause has the next sequence
%% number and a timestamp that moved on with the clock. Nothing is lost,
%% and the pause is not played out once the talker is back: the playout
%% point jumps to it.
suppression_test() ->
    J0 = pkts(chappe_mix_jbuf:new(3, 16#FF), 1, 0, 160, 2),
    {_, J1} = pops(J0, 3),
    J2 = chappe_mix_jbuf:push(1, 3, 160 * 52, bytes(7, 160), J1),
    J3 = chappe_mix_jbuf:push(1, 4, 160 * 53, bytes(0, 160), J2),
    {[F | _], J4} = pops(J3, 1),
    ?assertEqual(bytes(7, 160), F),
    ?assertMatch(#{lost := 0}, chappe_mix_jbuf:stats(J4)).

%% Loss across a pause: the first packet of the talkspurt is lost. Only
%% that packet's time plays as silence, not the whole pause.
loss_after_pause_test() ->
    J0 = pkts(chappe_mix_jbuf:new(3, 16#FF), 1, 0, 160, 2),
    {_, J1} = pops(J0, 3),
    %% seq 3 at 160 * 52 is lost
    J2 = chappe_mix_jbuf:push(1, 4, 160 * 53, bytes(0, 160), J1),
    J3 = chappe_mix_jbuf:push(1, 5, 160 * 54, bytes(160, 160), J2),
    {Fs, J4} = pops(J3, 3),
    ?assertEqual([silence, bytes(0, 160), bytes(160, 160)], Fs),
    ?assertMatch(#{lost := 1}, chappe_mix_jbuf:stats(J4)).

%% The 32-bit timestamp wraps without a gap.
ts_wrap_test() ->
    J = pkts(chappe_mix_jbuf:new(4, 16#FF), 10, 16#FFFFFFFF - 239, 160, 4),
    {Fs, _} = pops(J, 4),
    ?assertEqual([bytes(K * 160, 160) || K <- [0, 1, 2, 3]], Fs).

%% Waiting for the first frame of a stream is not an underrun.
no_underrun_before_start_test() ->
    J = chappe_mix_jbuf:push(
        1, 1, 0, bytes(0, 80), chappe_mix_jbuf:new(3, 16#FF)
    ),
    {[silence, silence], J1} = pops(J, 2),
    ?assertMatch(#{underruns := 0}, chappe_mix_jbuf:stats(J1)).

%% After 10 s (500 frames) without an underrun, a prefill that grew is
%% taken back by one, and the frame of slack it was holding is skipped,
%% so a burst long gone stops costing a frame of latency.
prefill_shrinks_test() ->
    P = fun(J, N) -> chappe_mix_jbuf:push(1, N, <<N:16>>, J) end,
    %% an underrun: the prefill grows to 2
    J0 = P(chappe_mix_jbuf:new(3, 16#FF, true), 1),
    {[<<1:16>>, silence], J1} = pops(J0, 2),
    ?assertMatch(#{prefill := 2}, chappe_mix_jbuf:stats(J1)),
    %% a steady sender two frames ahead: one in, one out, 500 times
    J2 = P(P(J1, 2), 3),
    {J3, Out} = lists:foldl(
        fun(N, {J, Acc}) ->
            {F, J4} = chappe_mix_jbuf:pop(P(J, N)),
            {J4, [F | Acc]}
        end,
        {J2, []},
        lists:seq(4, 503)
    ),
    Played = lists:reverse(Out),
    ?assertMatch(#{prefill := 1, underruns := 1}, chappe_mix_jbuf:stats(J3)),
    %% every frame once, in order, two behind the sender; the 500th tick
    %% shrinks the prefill and skips the next frame, 502
    ?assertEqual([<<N:16>> || N <- lists:seq(2, 501)], Played),
    %% one frame less behind: the next tick plays 503, not 502
    {F, _} = chappe_mix_jbuf:pop(P(J3, 504)),
    ?assertEqual(<<503:16>>, F).

%% Unless asked for, a grown prefill stays.
prefill_stays_by_default_test() ->
    P = fun(J, N) -> chappe_mix_jbuf:push(1, N, <<N:16>>, J) end,
    {[<<1:16>>, silence], J1} = pops(P(chappe_mix_jbuf:new(3), 1), 2),
    J2 = lists:foldl(
        fun(N, J) -> element(2, chappe_mix_jbuf:pop(P(J, N))) end,
        P(P(J1, 2), 3),
        lists:seq(4, 603)
    ),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0}, chappe_mix_jbuf:stats(J2)
    ).

%% A prefill of 1 does not shrink, and a stream that comes just in time
%% has no frame to give back: nothing is skipped, whether the buffer asks
%% for the shrink or not.
prefill_floor_test() ->
    [
        begin
            {J, Out} = lists:foldl(
                fun(N, {J0, Acc}) ->
                    {F, J1} = chappe_mix_jbuf:pop(
                        chappe_mix_jbuf:push(1, N, <<N:16>>, J0)
                    ),
                    {J1, [F | Acc]}
                end,
                {chappe_mix_jbuf:new(3, 16#FF, Shrink), []},
                lists:seq(1, 600)
            ),
            ?assertEqual(
                [<<N:16>> || N <- lists:seq(1, 600)], lists:reverse(Out)
            ),
            ?assertMatch(
                #{prefill := 1, prefill_shrunk := 0}, chappe_mix_jbuf:stats(J)
            )
        end
     || Shrink <- [false, true]
    ].

%% Empty ticks once playout has started are counted as underruns.
underrun_count_test() ->
    J = push(chappe_mix_jbuf:new(3), [10]),
    {_, J1} = pops(J, 3),
    ?assertMatch(#{underruns := 2}, chappe_mix_jbuf:stats(J1)).

%% ---- a dry spell that was loss ----

%% A sender in phase with the tick (packet T before tick T) loses a burst
%% of packets, and the buffer runs dry on their ticks. The packet after
%% the burst shows the loss by its sequence number, and the time waited
%% dry is the lost packets' time: it plays on its own tick, the burst
%% counts as lost and the prefill does not grow. Both timestamp shapes:
%% rtpengine's, which leaves the lost packets' time out of the timestamps
%% (the packet after a burst is one frame on), and the consistent one,
%% where the timestamp jumps with the sequence number. On both laws'
%% silence at 8 kHz and on L16 at 16 kHz.

dry_fmts() -> [{16#FF, 160, 1}, {16#D5, 160, 1}, {0, 320, 2}].

shapes() -> [rtpengine, consistent].

dry_new({Fill, F, W}) ->
    chappe_mix_jbuf:new(3, Fill, false, #{frame => F, width => W}).

%% Packet Seq's frame: every sample Seq.
frame_of({_, F, 1}, Seq) -> binary:copy(<<Seq>>, F);
frame_of({_, F, 2}, Seq) -> binary:copy(<<Seq:16>>, F).

%% Packets 1 to N as {Seq, At}, packet T sent before tick T but for those
%% of Lost, never sent; At, the frame its timestamp is on: T
%% (consistent), or T less the packets lost before it (rtpengine).
-spec sent(pos_integer(), [pos_integer()], rtpengine | consistent) ->
    [[{pos_integer(), pos_integer()}]].
sent(N, Lost, Shape) ->
    [
        [{T, stamp(T, Lost, Shape)} || not lists:member(T, Lost)]
     || T <- lists:seq(1, N)
    ].

stamp(T, _Lost, consistent) -> T;
stamp(T, Lost, rtpengine) -> T - length([L || L <- Lost, L < T]).

%% Plan with the packets of tick T sent before tick T + 1 instead.
later(T, Plan) ->
    {Before, [Late, Next | After]} = lists:split(T - 1, Plan),
    Before ++ [[], Late ++ Next | After].

%% pop_why/1 on each tick of Plan, its packets {Seq, At} pushed before it.
dry_run(Fmt, Plan) ->
    {Ticks, J} = ticks(Fmt, dry_new(Fmt), Plan),
    {[Out || {Out, _} <- Ticks], J}.

%% pop_why/1 on each tick of Plan from J0, its packets {Seq, At} pushed
%% before it, with the stats after each tick.
ticks(Fmt, J0, Plan) ->
    run(frames(Fmt, 1), J0, Plan).

%% Pushes packet {Seq, At} of stream Ssrc: a frame at At frames.
frames({_, F, _} = Fmt, Ssrc) ->
    fun({Seq, At}, J) ->
        chappe_mix_jbuf:push(Ssrc, Seq, At * F, frame_of(Fmt, Seq), J)
    end.

%% pop_why/1 on each tick of Plan from J0, its packets pushed before it
%% by Push, with the stats after each tick.
run(Push, J0, Plan) ->
    lists:mapfoldl(
        fun(Pkts, J) ->
            {Out, J1} = chappe_mix_jbuf:pop_why(lists:foldl(Push, J, Pkts)),
            {{Out, chappe_mix_jbuf:stats(J1)}, J1}
        end,
        J0,
        Plan
    ).

%% A burst of 1 to 5: the packet after it plays on its own tick, nothing
%% is played again or dropped, the burst counts lost, the prefill stays
%% 1. The call's first loss: the dry ticks are waits.
dry_burst_test() ->
    [
        begin
            Lost = lists:seq(11, 10 + K),
            {Outs, J} = dry_run(Fmt, sent(20, Lost, Shape)),
            Want =
                [frame_of(Fmt, T) || T <- lists:seq(1, 10)] ++
                    lists:duplicate(K, wait) ++
                    [frame_of(Fmt, T) || T <- lists:seq(11 + K, 20)],
            ?assertEqual(Want, Outs, {Fmt, Shape, K}),
            ?assertMatch(
                #{lost := K, prefill := 1, dropped := 0, late := 0},
                chappe_mix_jbuf:stats(J),
                {Fmt, Shape, K}
            )
        end
     || Fmt <- dry_fmts(), Shape <- shapes(), K <- lists:seq(1, 5)
    ].

%% The same burst with the packet after it a tick late, sent with the
%% next one: the tick more it waited was lateness, and the prefill grows
%% as for any late packet. Every frame still plays once, in order.
dry_burst_then_late_test() ->
    [
        begin
            Lost = lists:seq(11, 10 + K),
            {Outs, J} = dry_run(Fmt, later(11 + K, sent(24, Lost, Shape))),
            ?assertEqual(
                [frame_of(Fmt, T) || T <- lists:seq(1, 10)] ++
                    [frame_of(Fmt, T) || T <- lists:seq(11 + K, 23)],
                [O || O <- Outs, is_binary(O)],
                {Fmt, Shape, K}
            ),
            ?assertEqual(
                frame_of(Fmt, 11 + K), lists:nth(12 + K, Outs), {Fmt, Shape, K}
            ),
            ?assertMatch(
                #{lost := K, prefill := 2, dropped := 0},
                chappe_mix_jbuf:stats(J),
                {Fmt, Shape, K}
            )
        end
     || Fmt <- dry_fmts(), Shape <- shapes(), K <- lists:seq(1, 5)
    ].

%% Once a stream has lost packets, the first tick it runs dry on says
%% dry, the later ones wait: the concealment takes dry as a loss.
dry_answer_test() ->
    [
        begin
            Lost = [5 | lists:seq(11, 10 + K)],
            {Outs, J} = dry_run(Fmt, sent(20, Lost, Shape)),
            ?assertEqual(wait, lists:nth(5, Outs)),
            ?assertEqual(
                [dry | lists:duplicate(K - 1, wait)],
                lists:sublist(Outs, 11, K),
                {Fmt, Shape, K}
            ),
            ?assertEqual(frame_of(Fmt, 11 + K), lists:nth(11 + K, Outs)),
            N = 1 + K,
            ?assertMatch(#{lost := N, prefill := 1}, chappe_mix_jbuf:stats(J)),
            %% what pop/1 plays for it: silence
            {_, J10} = dry_run(Fmt, lists:sublist(sent(20, Lost, Shape), 10)),
            ?assertMatch({silence, _}, chappe_mix_jbuf:pop(J10))
        end
     || Fmt <- dry_fmts(), Shape <- shapes(), K <- lists:seq(1, 5)
    ].

%% A late packet on a stream that has lost packets: the tick it missed
%% says dry, it plays on the next with the one after it, the prefill
%% grows and nothing more counts as lost.
dry_then_late_test() ->
    [
        begin
            {Outs, J} = dry_run(Fmt, later(11, sent(20, [5], Shape))),
            At = fun(T) -> frame_of(Fmt, T) end,
            ?assertEqual([dry, At(11), At(12)], lists:sublist(Outs, 11, 3)),
            ?assertMatch(
                #{lost := 1, prefill := 2, late := 0}, chappe_mix_jbuf:stats(J)
            )
        end
     || Fmt <- dry_fmts(), Shape <- shapes()
    ].

%% A pause after a loss: the sender stops after packet 20 and comes back
%% ten ticks later with packet 21, its timestamp moved on with the clock.
%% The pause's first tick says dry (a loss, until 21 shows otherwise),
%% and after it the stream is no longer taken for one that loses: the
%% next dry tick waits.
dry_pause_test() ->
    [
        begin
            Talk = sent(20, [5], Shape),
            Off = stamp(21, [5], Shape) - 21,
            Back = [[{S, S + 10 + Off}] || S <- lists:seq(21, 30)],
            {Outs, _} = dry_run(
                Fmt, Talk ++ lists:duplicate(10, []) ++ Back ++ [[], []]
            ),
            ?assertEqual(
                [dry | lists:duplicate(9, wait)], lists:sublist(Outs, 21, 10)
            ),
            %% the pause grew the prefill: 30 plays a tick late, then the
            %% buffer runs dry again
            ?assertEqual(wait, lists:nth(42, Outs))
        end
     || Fmt <- dry_fmts(), Shape <- shapes()
    ].

%% A sender a frame ahead of the playout (5 comes with 6, so the prefill
%% grows to 2 and every packet plays a tick after it comes) loses 11 to
%% 13, then 31 to 33. Each burst runs the buffer dry for one tick fewer
%% than it lost. In both shapes every packet that came still plays a
%% tick after it came: the bursts add no delay and nothing is dropped,
%% at the depth of 3.
dry_burst_behind_test() ->
    [
        begin
            Lost = [11, 12, 13, 31, 32, 33],
            {Outs, J} = dry_run(Fmt, later(5, sent(45, Lost, Shape))),
            [
                ?assertEqual(
                    frame_of(Fmt, T), lists:nth(T + 1, Outs), {Fmt, Shape, T}
                )
             || T <- lists:seq(5, 44), not lists:member(T, Lost)
            ],
            ?assertMatch(
                #{lost := 6, dropped := 0, prefill := 2, late := 0},
                chappe_mix_jbuf:stats(J),
                {Fmt, Shape}
            )
        end
     || Fmt <- dry_fmts(), Shape <- shapes()
    ].

%% A sequence number that jumps far while the timestamps go on is not a
%% burst: what a dry run counts is bounded by the time it lasted. The
%% sender renumbers its packets by 20000 after a two tick gap: two frames
%% count as lost, as before, and the stream is not taken for one that
%% loses packets: when it runs dry at its end, it waits.
seq_jump_is_not_a_burst_test() ->
    [
        begin
            Jump = [[{S + 20000, S}] || S <- lists:seq(13, 20)],
            Plan =
                sent(10, [], consistent) ++ [[], []] ++ Jump ++
                    lists:duplicate(5, []),
            {Outs, J} = dry_run(Fmt, Plan),
            ?assertMatch(#{lost := 2}, chappe_mix_jbuf:stats(J), Fmt),
            ?assertEqual(wait, lists:last(Outs), Fmt),
            ?assertNot(lists:member(dry, Outs), Fmt)
        end
     || Fmt <- dry_fmts()
    ].

%% ---- giving back a frame that went unused ----

%% A grown prefill gives a frame back once the frame went unused for a
%% window of 500 frames: every packet placed while playing came a frame
%% or more before the playout point reached it. A 16 kHz leg, as a
%% 16 kHz room's legs are, which ask for the shrink.

shrink_fmt() -> {0, 320, 2}.

shrink_new() ->
    chappe_mix_jbuf:new(3, 0, true, #{frame => 320, width => 2}).

%% Plan with the packets of every tick from T on sent a tick later.
shifted(T, Plan) ->
    {Before, After} = lists:split(T - 1, Plan),
    Before ++ [[] | After].

%% The step rtpengine takes after a single lost packet (QUALITY.md, "Why
%% the delay stays"), on a sender in phase with the tick: packet 10 is
%% lost, 11 is a frame after 9 in time and comes a tick late, and so does
%% every packet after it; N packets.
rtpengine_step(N) ->
    shifted(11, sent(N, [10], rtpengine)).

%% The buffer J0 of format Fmt after rtpengine's step and 520 packets.
-spec step({byte(), pos_integer(), pos_integer()}, chappe_mix_jbuf:jbuf()) ->
    chappe_mix_jbuf:jbuf().
step(Fmt, J0) ->
    element(2, ticks(Fmt, J0, rtpengine_step(520))).

%% At a prefill of 1 the late packet grows the prefill to 2, and every
%% packet then comes a frame before it plays. At the 500th frame after
%% it (tick 512, which plays 510) the frame went unused: the prefill is
%% 1 again, the frame of slack (511) is skipped, and 512 plays on the
%% tick it came, a tick closer.
unused_frame_step_test() ->
    Fmt = shrink_fmt(),
    At = fun(T) -> frame_of(Fmt, T) end,
    {Ticks, J} = ticks(Fmt, shrink_new(), rtpengine_step(520)),
    ?assertEqual(
        [At(T) || T <- lists:seq(1, 9)] ++ [wait, wait, wait] ++
            [At(T) || T <- lists:seq(11, 510)] ++
            [At(T) || T <- lists:seq(512, 520)],
        [Out || {Out, _} <- Ticks]
    ),
    ?assertEqual(
        lists:duplicate(9, 1) ++ lists:duplicate(502, 2) ++
            lists:duplicate(10, 1),
        [P || {_, #{prefill := P}} <- Ticks]
    ),
    ?assertMatch(
        #{prefill_shrunk := 1, lost := 1, dropped := 0, late := 0},
        chappe_mix_jbuf:stats(J)
    ).

%% A sender a frame ahead of the playout from packet 5 on, N ticks
%% (behind/2).
ahead(N, Used) ->
    behind(sent(N, [], consistent), Used).

%% Plan with packet 5 sent with 6: the prefill grows to 2 and every
%% packet then plays a tick after it comes. The packets of Used come a
%% tick late too, with the next one, at the playout point: the spare
%% frame is what plays them on their tick.
behind(Plan, Used) ->
    lists:foldl(fun later/2, Plan, [5 | Used]).

%% A stream that uses its spare frame keeps it: one packet in 50 comes a
%% tick late and still plays on its tick. After 600 frames the prefill
%% is still 2, nothing was skipped and no tick ran dry but the first.
unused_frame_spare_used_test() ->
    Fmt = shrink_fmt(),
    At = fun(T) -> frame_of(Fmt, T) end,
    {Ticks, J} = ticks(Fmt, shrink_new(), ahead(606, lists:seq(50, 600, 50))),
    ?assertEqual(
        [At(T) || T <- lists:seq(1, 4)] ++ [wait] ++
            [At(T) || T <- lists:seq(5, 605)],
        [Out || {Out, _} <- Ticks]
    ),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0, underruns := 1},
        chappe_mix_jbuf:stats(J)
    ).

%% A window whose frame was used starts over: the same stream for one
%% window (ticks 6 to 505, its last tick bringing a late packet too),
%% then every packet a frame ahead. The prefill shrinks at the end of
%% the second window, its 500th frame (tick 1005, which plays 1004 and
%% skips 1005), and not before.
unused_frame_new_window_test() ->
    Fmt = shrink_fmt(),
    At = fun(T) -> frame_of(Fmt, T) end,
    Used = lists:seq(50, 500, 50) ++ [504],
    {Ticks, J} = ticks(Fmt, shrink_new(), ahead(1010, Used)),
    ?assertEqual(
        lists:duplicate(4, 1) ++ lists:duplicate(1000, 2) ++
            lists:duplicate(6, 1),
        [P || {_, #{prefill := P}} <- Ticks]
    ),
    ?assertEqual(
        [At(T) || T <- lists:seq(1, 4)] ++ [wait] ++
            [At(T) || T <- lists:seq(5, 1004)] ++
            [At(T) || T <- lists:seq(1006, 1010)],
        [Out || {Out, _} <- Ticks]
    ),
    ?assertMatch(
        #{prefill_shrunk := 1, underruns := 1}, chappe_mix_jbuf:stats(J)
    ).

%% Bursts of 1, 2 and 3 in rtpengine's shape (the packet after a burst a
%% frame on in time) inside the first window: after the single loss the
%% stream comes a tick late from then on, rtpengine's step; the bursts of
%% 2 and 3 come on time. Each runs the buffer dry and is loss.
bursts() -> [100, 200, 201, 300, 301, 302].

lossy_ahead(N, Used) ->
    shifted(101, behind(sent(N, bursts(), rtpengine), Used)).

%% The ticks of a run up to the one that plays packet Seq, and that one.
upto(Fmt, Seq, Ticks) ->
    {Before, [At | _]} = lists:splitwith(
        fun({Out, _}) -> Out =/= frame_of(Fmt, Seq) end, Ticks
    ),
    {Before, At}.

%% Packets after a burst come while the buffer is dry, at the playout
%% point, and do not count; the loss does not end the window. The
%% prefill shrinks at the window's 500th frame, packet 510 (packets 5 to
%% 510 less the 6 lost), and skips 511.
unused_frame_loss_test() ->
    Fmt = shrink_fmt(),
    {Ticks, J} = ticks(Fmt, shrink_new(), lossy_ahead(520, [])),
    ?assertEqual(
        [frame_of(Fmt, T) || T <- lists:seq(1, 520) -- [511 | bursts()]],
        [Out || {Out, _} <- Ticks, is_binary(Out)]
    ),
    {Before, {_, AtShrink}} = upto(Fmt, 510, Ticks),
    {_, Last} = lists:last(Before),
    ?assertMatch(#{prefill := 2, prefill_shrunk := 0, lost := 6}, Last),
    ?assertMatch(#{prefill := 1, prefill_shrunk := 1}, AtShrink),
    ?assertMatch(
        #{prefill_shrunk := 1, dropped := 0, late := 0},
        chappe_mix_jbuf:stats(J)
    ).

%% The window a loss goes on with keeps what it saw before: packet 50
%% comes a tick late and plays on its tick only because the buffer held
%% a frame, then come the bursts. The frame was used: no shrink at the
%% window's 500th frame.
unused_frame_loss_keeps_lead_test() ->
    Fmt = shrink_fmt(),
    {Ticks, J} = ticks(Fmt, shrink_new(), lossy_ahead(520, [50])),
    ?assertEqual(
        [frame_of(Fmt, T) || T <- lists:seq(1, 519) -- bursts()],
        [Out || {Out, _} <- Ticks, is_binary(Out)]
    ),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0, lost := 6},
        chappe_mix_jbuf:stats(J)
    ).

%% A new stream starts a new window: what the old one played says
%% nothing of the new one's lead. Packet 100 of the old stream comes with
%% no lead, so the first window keeps its frame; at its 499th frame a new
%% SSRC comes, a frame ahead too. Its frames play in order and nothing
%% is given back before it has played a window of its own.
unused_frame_new_stream_test() ->
    Fmt = shrink_fmt(),
    {_, J1} = ticks(Fmt, shrink_new(), ahead(504, [100])),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0}, chappe_mix_jbuf:stats(J1)
    ),
    New = [[{1000 + K, 2000 + K}] || K <- lists:seq(0, 519)],
    {Ticks, J} = run(frames(Fmt, 2), J1, New),
    ?assertEqual(
        [wait] ++ [frame_of(Fmt, 1000 + K) || K <- lists:seq(0, 499)] ++
            [frame_of(Fmt, 1000 + K) || K <- lists:seq(501, 519)],
        [Out || {Out, _} <- Ticks]
    ),
    ?assertMatch(
        #{prefill := 1, prefill_shrunk := 1}, chappe_mix_jbuf:stats(J)
    ),
    %% the shrink on the new stream's 500th frame, not before
    {_, Before} = lists:nth(500, Ticks),
    {_, At} = lists:nth(501, Ticks),
    ?assertMatch(#{prefill_shrunk := 0}, Before),
    ?assertMatch(#{prefill_shrunk := 1}, At).

%% A stream that comes a frame early at a prefill of 1 holds a frame it
%% does not need, as when rtpengine takes back its 20 ms or a stream two
%% frames ahead shrinks once. In phase with the tick (packet T before
%% tick T) until 11 comes with 10, a tick early, and so does every packet
%% after it. The first window saw packets come just in time; at the end
%% of the second, every one a frame early, the frame is given back: 1001
%% is skipped and 1002 plays on the tick it came. The prefill stays 1.
unused_frame_at_prefill_one_test() ->
    Fmt = shrink_fmt(),
    At = fun(T) -> frame_of(Fmt, T) end,
    {Ticks, J} = ticks(
        Fmt, shrink_new(), earlier(11, sent(1010, [], consistent))
    ),
    ?assertEqual(
        [At(T) || T <- lists:seq(1, 1000)] ++
            [At(T) || T <- lists:seq(1002, 1010)],
        [Out || {Out, _} <- Ticks]
    ),
    ?assertEqual(lists:duplicate(1009, 1), [P || {_, #{prefill := P}} <- Ticks]),
    ?assertMatch(
        #{prefill_shrunk := 1, underruns := 0}, chappe_mix_jbuf:stats(J)
    ).

%% Plan with the packets of every tick from T on sent a tick earlier.
earlier(T, Plan) ->
    {Before, [Prev, Pkts | After]} = lists:split(T - 2, Plan),
    Before ++ [Prev ++ Pkts | After].

%% ---- packets of 10 and 30 ms ----

%% Packets 1 to N of Dur samples, packet I at timestamp (I - 1) x Dur,
%% each pushed before the tick whose frame first needs it, so the buffer
%% is one frame deep, then four ticks without one; those of Lost never
%% sent. Every sample of packet I is I. pop_why/1 on each tick, the
%% buffer at the tick the last packet came, and at the end.
in_phase_run({_, F, _} = Fmt, N, Dur, Lost) ->
    Last = (N - 1) * Dur div F,
    Plan = [
        [
            I
         || I <- lists:seq(1, N),
            not lists:member(I, Lost),
            (I - 1) * Dur div F =:= K
        ]
     || K <- lists:seq(0, Last + 4)
    ],
    {Ticks, J} = lists:mapfoldl(
        fun(Seqs, J0) ->
            {Out, J1} = chappe_mix_jbuf:pop_why(
                lists:foldl(
                    fun(I, Acc) ->
                        chappe_mix_jbuf:push(
                            1, I, (I - 1) * Dur, samples_of(Fmt, I, Dur), Acc
                        )
                    end,
                    J0,
                    Seqs
                )
            ),
            {{Out, J1}, J1}
        end,
        dry_new(Fmt),
        Plan
    ),
    {[Out || {Out, _} <- Ticks], element(2, lists:nth(Last + 1, Ticks)), J}.

samples_of({_, _, 1}, I, Dur) -> binary:copy(<<I>>, Dur);
samples_of({_, _, 2}, I, Dur) -> binary:copy(<<I:16>>, Dur).

%% The samples a run played, frame after frame, as packet numbers, a
%% sample of fill as fill; ticks without a frame left out.
played_samples(Fmt, Outs) ->
    lists:append([labels(Fmt, P) || O <- Outs, P <- frame_bytes(O)]).

frame_bytes({start, P}) -> [P];
frame_bytes(P) when is_binary(P) -> [P];
frame_bytes(_Why) -> [].

labels({Fill, _, 1}, P) -> [label(Fill, S) || <<S>> <= P];
labels({Fill, _, 2}, P) -> [label(Fill, S) || <<S:16>> <= P].

label(Fill, Fill) -> fill;
label(_Fill, S) -> S.

%% A sender of 10 or 30 ms packets, one frame deep, loses one: the
%% second half of a frame (10 ms), or one that starts inside a frame or
%% on its edge (30 ms). The buffer runs dry on a frame it has part of, or
%% none of, and the packet after the loss tells it, as with 20 ms
%% packets: the prefill does not grow, the lost time is not all played,
%% every sample of every packet that came plays once and in order, and
%% the stream says dry when it runs dry at its end. The real part of the
%% frame it ran dry on still plays: it is late by that much, under a
%% frame, and the buffer holds it from then on, so the stream ends
%% inside a frame.
dry_partial_frame_test() ->
    [
        begin
            {_, F, _} = Fmt,
            Dur = Halves * F div 2,
            Case = {Fmt, Dur, Lost},
            {_, CleanAtLast, _} = in_phase_run(Fmt, N, Dur, []),
            {Outs, AtLast, J} = in_phase_run(Fmt, N, Dur, Lost),
            Sent = lists:append([
                lists:duplicate(Dur, I)
             || I <- lists:seq(1, N), not lists:member(I, Lost)
            ]),
            Played = played_samples(Fmt, Outs),
            Real = [S || S <- Played, S =/= fill],
            %% the stream ends inside a frame, which never plays half
            %% silent: less than a frame stays in the buffer
            ?assert(lists:prefix(Real, Sent), Case),
            ?assert(length(Sent) - length(Real) < F, Case),
            ?assert(length([x || fill <- Played]) < Dur, Case),
            ?assertMatch(
                #{prefill := 1}, chappe_mix_jbuf:stats(CleanAtLast), Case
            ),
            ?assertMatch(
                #{prefill := 1}, chappe_mix_jbuf:stats(AtLast), Case
            ),
            ?assertMatch(
                #{dropped := 0, late := 0}, chappe_mix_jbuf:stats(J), Case
            ),
            #{lost := Gone} = chappe_mix_jbuf:stats(J),
            ?assert(Gone >= 1 andalso Gone =< 2, {Case, Gone}),
            ?assert(lists:member(dry, Outs), Case)
        end
     || Fmt <- dry_fmts(),
        %% packets of Halves half frames
        {N, Halves, Lost} <- [{60, 1, [42]}, {30, 3, [22]}, {30, 3, [21]}]
    ].

%% ---- the frame of lead, with packets of 10 and 30 ms ----

%% A regular sender of packets of Dur samples, packet I (from 0) at
%% timestamp I x Dur, each sent a quarter of a frame before its time:
%% packet I comes before the first tick at or after I x Dur - F / 4.
%% Half of its packets then start between two frames of the playout.
regular(F, N, Dur) ->
    At = fun(I) -> tick_at(I * Dur - F div 4, F) end,
    ByTick = lists:foldl(
        fun(I, M) ->
            maps:update_with(At(I), fun(L) -> L ++ [I] end, [I], M)
        end,
        #{},
        lists:seq(0, N - 1)
    ),
    [maps:get(K, ByTick, []) || K <- lists:seq(1, At(N - 1))].

%% The first tick at or after time X, in samples from the first tick.
tick_at(X, _F) when X =< 0 -> 1;
tick_at(X, F) -> (X + F - 1) div F + 1.

%% Pushes packet I of regular/3: Dur samples, every one I + 1.
of_dur(Fmt, Dur) ->
    fun(I, J) ->
        chappe_mix_jbuf:push(1, I + 1, I * Dur, samples_of(Fmt, I + 1, Dur), J)
    end.

%% Every sample of the N packets that came played once, in order, none
%% as fill, and no tick ran dry after the start (tick 10); what is left
%% is still buffered.
played_in_order(Fmt, Dur, N, Ticks) ->
    Played = played_samples(Fmt, [Out || {Out, _} <- Ticks]),
    Sent = lists:append([lists:duplicate(Dur, I) || I <- lists:seq(1, N)]),
    ?assert(lists:prefix(Played, Sent)),
    ?assert(length(Sent) - length(Played) =< 4 * 320),
    {_, #{underruns := U}} = lists:nth(10, Ticks),
    {_, Last} = lists:last(Ticks),
    ?assertMatch(#{underruns := U, dropped := 0, late := 0}, Last).

%% 30 ms packets: the first runs the buffer dry, the prefill grows to 2,
%% and from then on half the packets come a frame early, the other half
%% half a frame early. That half frame is the slack the stream uses: a
%% frame less would play them late. After 600 frames nothing was given
%% back.
unused_frame_thirty_ms_test() ->
    Fmt = shrink_fmt(),
    {Ticks, J} = run(of_dur(Fmt, 480), shrink_new(), regular(320, 420, 480)),
    played_in_order(Fmt, 480, 420, Ticks),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0}, chappe_mix_jbuf:stats(J)
    ).

%% 10 ms packets, the first two together: the stream runs dry on its
%% second tick and the prefill grows to 2, with a frame and a half of
%% lead. At tick 50 rtpengine's step sends every packet a tick later:
%% half come a frame early, half half a frame early, as above. The
%% window ends at its 500th frame with half a frame of lead: nothing is
%% given back.
unused_frame_ten_ms_test() ->
    Fmt = shrink_fmt(),
    [[0], [1, 2] | Rest] = regular(320, 1120, 160),
    Plan = shifted(50, [[0, 1], [2] | Rest]),
    {Ticks, J} = run(of_dur(Fmt, 160), shrink_new(), Plan),
    played_in_order(Fmt, 160, 1120, Ticks),
    ?assertMatch(
        #{prefill := 2, prefill_shrunk := 0}, chappe_mix_jbuf:stats(J)
    ).

%% In rtpengine's shape, a quiet pause whose comfort noise never reached
%% the mixer (or a quiet pause right after a single missing packet) brings
%% the next audio with a sequence number on by two and a timestamp one
%% frame on, after many dry ticks. A dry run that lasted longer than the
%% missing time plus the buffer depth is a pause, not a loss burst: it
%% counts no lost packet and clears the lossy state.
quiet_pause_swallowed_cn_test() ->
    [
        begin
            %% 10 clean frames, 10-tick quiet pause with seq 11 swallowed,
            %% then seq 12..20 at Ts 11..19, then two dry ticks.
            Talk = sent(10, [], rtpengine),
            Back = [[{S, S - 1}] || S <- lists:seq(12, 20)],
            {Outs, J} = dry_run(
                Fmt, Talk ++ lists:duplicate(10, []) ++ Back ++ [[], []]
            ),
            ?assertMatch(#{lost := 0}, chappe_mix_jbuf:stats(J), Fmt),
            ?assertEqual(wait, lists:last(Outs), Fmt),
            ?assertNot(lists:member(dry, Outs), Fmt),
            %% Same pause right after a real loss (packet 5): the pause
            %% clears lossy so the dry tick at the end waits.
            Talk2 = sent(10, [5], rtpengine),
            Back2 = [[{S, S - 2}] || S <- lists:seq(12, 20)],
            {Outs2, J2} = dry_run(
                Fmt, Talk2 ++ lists:duplicate(10, []) ++ Back2 ++ [[], []]
            ),
            ?assertMatch(#{lost := 1}, chappe_mix_jbuf:stats(J2), Fmt),
            ?assertEqual(wait, lists:last(Outs2), Fmt)
        end
     || Fmt <- dry_fmts()
    ].

l16_test_() ->
    chappe_mix_jbuf_l16_tests:all().
