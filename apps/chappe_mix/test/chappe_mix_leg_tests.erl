%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% A leg's tick when its jitter buffer has no frame for it: what the leg
%% pops (chappe_mix_leg:pop/1) and counts. Packets go in through
%% chappe_mix_leg:take/3 one tick at a time, as chappe_mix_conf feeds
%% them, at 8 kHz on both G.711 laws and at 16 kHz on L16.
%%
%% A lost frame is concealed; nothing else is. Streams with no frame lost
%% (pauses with and without comfort noise, RFC 4733 events in place of
%% audio, 10 ms packets, a new SSRC, jitter) play the bytes they played
%% before concealment existed, pinned to a digest taken on f0f493f. A
%% seeded loss pattern then runs through the room's tick
%% (chappe_mix_room:mix/4) to the bytes a listener gets.
-module(chappe_mix_leg_tests).

-include_lib("eunit/include/eunit.hrl").

-export([schedules_run/1, digest/1]).

-define(LO, {127, 0, 0, 1}).

%% digest(schedules_run(Quiet)) of the schedules without a stand-in,
%% without the concealed counts, taken on f0f493f, the mixer before
%% concealment
-define(SCHEDULES,
    <<"3cf49496949863a209969cbee166c27699ed2911b1ff4eba3cab124e8815172d">>
).

fmts() -> [{ulaw, 8000}, {alaw, 8000}, {l16, 16000}].

leg(Id, Codec, Rate) ->
    leg(Id, Codec, Rate, #{}).

leg(Id, Codec, Rate, Extra) ->
    Opts =
        case Codec of
            l16 -> Extra;
            Law -> Extra#{law => Law}
        end,
    {ok, L} = chappe_mix_leg:open(Id, Opts, #{
        ip => ?LO, rate => Rate, law => ulaw, depth => 3, ssrc => 16#1000 + Id
    }),
    L.

pt(l16) -> 96;
pt(Law) -> chappe_mix_fmt:pt(Law).

%% Audio packet Seq of a 20 ms tone stream, its timestamp Seq frames in.
pkt(Codec, Rate, Seq) ->
    pkt(Codec, Rate, Seq, Seq).

pkt(Codec, Rate, Seq, At) ->
    #{
        pt => pt(Codec),
        ssrc => 16#A,
        seq => Seq band 16#FFFF,
        ts => At * (Rate div 50),
        csrcs => [],
        marker => false,
        payload => chappe_mix_plc_tests:tone(Codec, Rate, At)
    }.

take(Pkt, L) ->
    chappe_mix_leg:take(Pkt, {?LO, 5000}, L).

%% One tick per item: the packets that arrive before it, then the pop. A
%% packet is an audio sequence number (its timestamp the same number of
%% frames in), or a packet map.
ticks(Codec, Rate, L0, Plan) ->
    lists:mapfoldl(
        fun(Pkts, L) ->
            L1 = lists:foldl(
                fun
                    (S, Acc) when is_integer(S) ->
                        take(pkt(Codec, Rate, S), Acc);
                    (Pkt, Acc) ->
                        take(Pkt, Acc)
                end,
                L,
                Pkts
            ),
            {L2, Out} = chappe_mix_leg:pop(L1),
            {Out, L2}
        end,
        L0,
        Plan
    ).

info(L) -> chappe_mix_leg:info(L).

%% N ticks of a sender one packet ahead of the mixer, as once the prefill
%% has grown (packet T + 1 arrives before tick T), with the packets of
%% Lost never sent.
ahead(N, Lost) ->
    [
        [S || S <- first(T) ++ [T + 1], not lists:member(S, Lost)]
     || T <- lists:seq(1, N)
    ].

first(1) -> [1];
first(_T) -> [].

%% ---- a lost frame ----

%% A packet that never comes, while the one after it is there: the leg
%% plays a frame on the tick it was silent on, counts it, and the frame
%% after it is cross-faded in over its first 2.5 ms, the bytes past them
%% as they came.
lost_packet_is_concealed_test() ->
    [
        begin
            {Outs, L} = ticks(C, R, leg(1, C, R), ahead(14, [11])),
            [C11, P12] = lists:sublist(Outs, 11, 2),
            ?assert(is_binary(C11), {C, C11}),
            Came = chappe_mix_plc_tests:tone(C, R, 12),
            Skip = (R div 400) * chappe_mix_fmt:width(C),
            ?assertNotEqual(
                binary:part(Came, 0, Skip), binary:part(P12, 0, Skip)
            ),
            ?assertEqual(
                binary:part(Came, Skip, byte_size(Came) - Skip),
                binary:part(P12, Skip, byte_size(P12) - Skip)
            ),
            ?assertMatch(#{lost := 1, concealed := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% Five packets lost and the next one already there: three ticks
%% concealed, then silence (none) until it plays.
silence_after_three_test() ->
    [
        begin
            Plan =
                [[1, 2] | [[T + 1] || T <- lists:seq(2, 9)]] ++
                    [[16], [], [], [], [], [17], [18]],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [C1, C2, C3, S4, S5, P16] = lists:sublist(Outs, 11, 6),
            [?assert(is_binary(X)) || X <- [C1, C2, C3, P16]],
            ?assertEqual([none, none], [S4, S5]),
            ?assertMatch(#{lost := 5, concealed := 3}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% The first loss of a call: the buffer, one frame deep, runs dry on the
%% lost packet's tick, which a pause or a late packet looks like too, and
%% that tick stays silent, as before concealment. The next packet shows
%% the loss: it plays on its own tick, as it came, so the loss adds no
%% delay.
first_loss_is_silent_test() ->
    [
        begin
            Plan = [[S] || S <- lists:seq(1, 10)] ++ [[], [12], [13], [14]],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            ?assertEqual(
                [none | [tone(C, R, S) || S <- [12, 13, 14]]],
                lists:sublist(Outs, 11, 4)
            ),
            ?assertMatch(#{lost := 1, concealed := 0, prefill := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% Each member's counts are in its info: frames lost, ticks concealed,
%% packets that came too late to play.
counts_test() ->
    [
        begin
            Plan = ahead(14, [11]),
            Late =
                lists:sublist(Plan, 11) ++ [[13, 11]] ++
                    lists:nthtail(12, Plan),
            {_, L} = ticks(C, R, leg(1, C, R), Late),
            ?assertMatch(#{lost := 1, concealed := 1, late := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% ---- a dry spell that was loss ----

shapes() -> [rtpengine, consistent].

tone(C, R, K) -> chappe_mix_plc_tests:tone(C, R, K).

%% chappe_mix_jbuf_tests:sent/3 as packets the leg takes: packet Seq of
%% the tone, its timestamp and its audio At frames in.
sent(C, R, N, Lost, Shape) ->
    [
        [pkt(C, R, Seq, At) || {Seq, At} <- Pkts]
     || Pkts <- chappe_mix_jbuf_tests:sent(N, Lost, Shape)
    ].

%% The frame packet T's timestamp is on.
stamp(T, Lost, Shape) -> chappe_mix_jbuf_tests:stamp(T, Lost, Shape).

%% A burst of three on a sender in phase with the tick: the buffer runs
%% dry on the lost packets' ticks, and the packet after them plays on its
%% own tick, the burst counted lost and the prefill still 1, in
%% rtpengine's timestamp shape (the burst's time left out) and in the
%% consistent one. On the call's first loss the dry ticks stay silent and
%% the packet plays as it came; once packet 5 was lost, they are
%% concealed and the packet is cross-faded in.
burst_plays_on_its_tick_test() ->
    [
        begin
            First = [11, 12, 13],
            {Outs, L} = ticks(C, R, leg(1, C, R), sent(C, R, 20, First, Shape)),
            chappe_mix_leg:close(L),
            ?assertEqual(
                [none, none, none, tone(C, R, stamp(14, First, Shape))],
                lists:sublist(Outs, 11, 4),
                Shape
            ),
            ?assertMatch(
                #{lost := 3, concealed := 0, prefill := 1, dropped := 0},
                info(L),
                Shape
            ),
            Lossy = [5 | First],
            {Outs1, L1} = ticks(
                C, R, leg(1, C, R), sent(C, R, 20, Lossy, Shape)
            ),
            chappe_mix_leg:close(L1),
            [C11, C12, C13, P14] = lists:sublist(Outs1, 11, 4),
            [?assert(is_binary(X), {Shape, X}) || X <- [C11, C12, C13]],
            crossfaded(C, R, stamp(14, Lossy, Shape), P14),
            ?assertMatch(
                #{lost := 4, concealed := 3, prefill := 1, dropped := 0},
                info(L1),
                Shape
            )
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% A burst of five once the stream has lost a packet: three ticks
%% concealed, two silent, and the packet after it on its own tick, as it
%% came, the concealment having run out.
burst_of_five_test() ->
    [
        begin
            Lost = [5 | lists:seq(11, 15)],
            {Outs, L} = ticks(C, R, leg(1, C, R), sent(C, R, 20, Lost, Shape)),
            chappe_mix_leg:close(L),
            [C1, C2, C3, S4, S5, P16] = lists:sublist(Outs, 11, 6),
            [?assert(is_binary(X), {Shape, X}) || X <- [C1, C2, C3]],
            ?assertEqual(
                [none, none, tone(C, R, stamp(16, Lost, Shape))],
                [S4, S5, P16],
                Shape
            ),
            ?assertMatch(
                #{lost := 6, concealed := 3, prefill := 1, dropped := 0},
                info(L),
                Shape
            )
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% A sender a frame ahead of the playout (5 comes with 6, the prefill
%% grows to 2) loses 11 to 13, then 31 to 33. In both shapes every
%% packet that came plays a tick after it came and nothing is dropped.
%% The first burst is silent; the second, on a stream that has lost
%% packets, is concealed for three ticks and 34 is cross-faded in.
burst_behind_test() ->
    [
        begin
            Lost = [11, 12, 13, 31, 32, 33],
            Plan = chappe_mix_jbuf_tests:later(5, sent(C, R, 45, Lost, Shape)),
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            chappe_mix_leg:close(L),
            [
                ?assertEqual(
                    tone(C, R, stamp(T, Lost, Shape)),
                    lists:nth(T + 1, Outs),
                    {Shape, T}
                )
             || T <- lists:seq(5, 44), not lists:member(T, Lost), T =/= 34
            ],
            ?assertEqual([none, none, none], lists:sublist(Outs, 12, 3)),
            [?assert(is_binary(X), Shape) || X <- lists:sublist(Outs, 32, 3)],
            crossfaded(C, R, stamp(34, Lost, Shape), lists:nth(35, Outs)),
            ?assertMatch(
                #{lost := 6, concealed := 3, dropped := 0, prefill := 2},
                info(L),
                Shape
            )
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% A late packet on a stream that lost one before: its tick is concealed,
%% as a loss would be until it comes, it is cross-faded in on the next
%% tick with the one after it, the prefill grows as for any late packet,
%% and nothing more counts as lost.
late_after_a_loss_test() ->
    [
        begin
            Lost = [5],
            Plan = chappe_mix_jbuf_tests:later(11, sent(C, R, 20, Lost, Shape)),
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            chappe_mix_leg:close(L),
            [C11, P11, P12] = lists:sublist(Outs, 11, 3),
            ?assert(is_binary(C11), {Shape, C11}),
            crossfaded(C, R, stamp(11, Lost, Shape), P11),
            ?assertEqual(tone(C, R, stamp(12, Lost, Shape)), P12),
            ?assertMatch(
                #{lost := 1, concealed := 1, prefill := 2}, info(L), Shape
            )
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% Talk spurts after a loss: packet 5 lost, talk to 20, a quiet pause of
%% ten ticks, the next spurt from 21 with the marker bit and its
%% timestamp moved on with the clock, talk to 40, a second pause. The
%% loss adds no delay. The first pause looks like a loss until 21 comes:
%% three ticks of it fade out, the rest is silence, and 21 plays as it
%% came. It showed a pause: the second pause is silent.
pauses_after_a_loss_test() ->
    [
        begin
            Lost = [5],
            At = fun(T) -> stamp(T, Lost, Shape) end,
            Spurt = [
                [(pkt(C, R, S, At(S) + 10))#{marker => S =:= 21}]
             || S <- lists:seq(21, 40)
            ],
            Plan =
                sent(C, R, 20, Lost, Shape) ++ lists:duplicate(10, []) ++
                    Spurt ++ lists:duplicate(10, []),
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            chappe_mix_leg:close(L),
            ?assertEqual(tone(C, R, At(6)), lists:nth(6, Outs), Shape),
            [?assert(is_binary(X), Shape) || X <- lists:sublist(Outs, 21, 3)],
            ?assertEqual(lists:duplicate(8, none), lists:sublist(Outs, 24, 8)),
            %% the pause grew the prefill: 21 plays a tick after it came
            ?assertEqual(tone(C, R, At(21) + 10), lists:nth(32, Outs)),
            ?assertEqual(tone(C, R, At(40) + 10), lists:nth(51, Outs)),
            ?assertEqual(lists:duplicate(9, none), lists:nthtail(51, Outs)),
            ?assertMatch(#{lost := 1, concealed := 3}, info(L), Shape)
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% The same pause with a comfort noise packet in its first slot: the
%% pause shows as one from its first tick, and nothing of it is
%% concealed.
cn_pause_after_a_loss_test() ->
    [
        begin
            Lost = [5],
            At = fun(T) -> stamp(T, Lost, Shape) end,
            Spurt = [
                [(pkt(C, R, S, At(S) + 9))#{marker => S =:= 22}]
             || S <- lists:seq(22, 40)
            ],
            Plan =
                sent(C, R, 20, Lost, Shape) ++
                    [[cn(C, R, 21)] | lists:duplicate(9, [])] ++ Spurt,
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            chappe_mix_leg:close(L),
            ?assertEqual(tone(C, R, At(6)), lists:nth(6, Outs), Shape),
            ?assertEqual(
                lists:duplicate(11, none), lists:sublist(Outs, 21, 11)
            ),
            ?assertEqual(tone(C, R, At(22) + 9), lists:nth(32, Outs)),
            ?assertMatch(#{lost := 1, concealed := 0}, info(L), Shape)
        end
     || {C, R} <- fmts(), Shape <- shapes()
    ].

%% ---- pauses ----

%% The sender put comfort noise or an RFC 4733 event in place of packet
%% 11: its time is a pause, not a loss, skipped as the buffer skips a
%% pause. Nothing counts as lost or is concealed, and 12 plays as it came
%% on 11's tick, 13 after it.
stand_in_is_not_concealed_test() ->
    [
        begin
            Cn = cn(C, R, 11),
            Ev = Cn#{pt => 101, payload => <<1, 10, 0, 160>>},
            [
                begin
                    Plan = stood_in(Before),
                    {Outs, L} = ticks(
                        C, R, leg(1, C, R, #{dtmf_pt => 101}), Plan
                    ),
                    ?assertEqual(
                        [
                            chappe_mix_plc_tests:tone(C, R, 12),
                            chappe_mix_plc_tests:tone(C, R, 13)
                        ],
                        lists:sublist(Outs, 11, 2),
                        Before
                    ),
                    ?assertMatch(#{lost := 0, concealed := 0}, info(L)),
                    chappe_mix_leg:close(L)
                end
             || Before <- [Cn, Ev]
            ]
        end
     || {C, R} <- fmts()
    ].

cn(_C, R, Seq) ->
    #{
        pt => 13,
        ssrc => 16#A,
        seq => Seq,
        ts => Seq * (R div 50),
        payload => <<40>>
    }.

%% ahead/2 with packet 11 replaced by Pkt, taken before tick 10.
stood_in(Pkt) ->
    Plan = ahead(14, [11]),
    lists:sublist(Plan, 9) ++ [[Pkt] | lists:nthtail(10, Plan)].

%% Comfort noise arriving while a loss is concealed ends nothing early:
%% the packet comes up to a prefill ahead of its slot, and concealment
%% stops when the playout point reaches that slot. 11 and 12 lost, 13
%% there before tick 11, comfort noise on 14 before tick 12: ticks 11 and
%% 12 are concealed, 13 is cross-faded in, and 14, the comfort noise's
%% slot, is silence.
stand_in_ends_concealment_at_its_slot_test() ->
    [
        begin
            Plan =
                lists:sublist(ahead(16, [11, 12, 13, 14]), 9) ++
                    [[13], [], [cn(C, R, 14)], [], [], []],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [C11, C12, P13, S14] = lists:sublist(Outs, 11, 4),
            [?assert(is_binary(X), X) || X <- [C11, C12]],
            crossfaded(C, R, 13, P13),
            ?assertEqual(none, S14),
            ?assertMatch(#{concealed := 2, lost := 2}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% A frame that came back after a concealment: its first 2.5 ms are not
%% the bytes that came, the rest are.
crossfaded(C, R, Seq, Out) ->
    Came = chappe_mix_plc_tests:tone(C, R, Seq),
    Skip = (R div 400) * chappe_mix_fmt:width(C),
    ?assertNotEqual(binary:part(Came, 0, Skip), binary:part(Out, 0, Skip)),
    ?assertEqual(
        binary:part(Came, Skip, byte_size(Came) - Skip),
        binary:part(Out, Skip, byte_size(Out) - Skip)
    ).

%% A loss after the sender's pause is not concealed from the audio before
%% it: 10 played, comfort noise on 11, 12 lost, 13 there. The tick of 12
%% is silence, counted lost, and 13 plays as it came.
loss_after_a_stand_in_test() ->
    [
        begin
            Plan =
                lists:sublist(ahead(16, [11, 12, 13]), 9) ++
                    [[cn(C, R, 11), 13], [], [14], [15]],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [S11, P12] = lists:sublist(Outs, 11, 2),
            ?assertEqual(none, S11),
            ?assertEqual(chappe_mix_plc_tests:tone(C, R, 13), P12),
            ?assertMatch(#{lost := 1, concealed := 0}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% The review's cases, audio K at tick K from 0 on, 5 and 6 late, sent
%% with 7, so the prefill has grown and the buffer plays two frames
%% behind: 21 lost, 22 the last audio, comfort noise 23 at tick 23. The
%% tick that finds 21 lost is concealed, 22 is cross-faded in, 23's slot
%% is silence.
cn_right_after_a_loss_test() ->
    [
        begin
            Plan = review(C, R, [21]),
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [C23, P24, S25] = at(Outs, [23, 24, 25]),
            ?assert(is_binary(C23), C23),
            crossfaded(C, R, 22, P24),
            ?assertEqual(none, S25),
            ?assertMatch(#{concealed := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% 20 lost, 21 and 22 the last audio, comfort noise 23 at tick 23: the
%% concealed tick is followed by 21 cross-faded in, not as it came.
cn_two_frames_after_a_loss_test() ->
    [
        begin
            Plan = review(C, R, [20]),
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [C22, P23, P24, S25] = at(Outs, [22, 23, 24, 25]),
            ?assert(is_binary(C22), C22),
            crossfaded(C, R, 21, P23),
            ?assertEqual(chappe_mix_plc_tests:tone(C, R, 22), P24),
            ?assertEqual(none, S25),
            ?assertMatch(#{concealed := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% Ticks 0 to 30: audio K at tick K up to 22 but for Lost, 5 and 6 at
%% tick 7, comfort noise on 23 at tick 23, then nothing. A loss no longer
%% grows the prefill (chappe_mix_jbuf:pop_why/1), lateness does.
review(C, R, Lost) ->
    [
        [S || S <- review_sent(K), S =< 22, not lists:member(S, Lost)] ++
            [cn(C, R, 23) || K =:= 23]
     || K <- lists:seq(0, 30)
    ].

review_sent(K) when K =:= 5; K =:= 6 -> [];
review_sent(7) -> [5, 6, 7];
review_sent(K) -> [K].

%% The plays of ticks Ks, counted from tick 0.
at(Outs, Ks) -> [lists:nth(K + 1, Outs) || K <- Ks].

%% A pause the sender fills with comfort noise or RFC 4733 events, one
%% packet a tick for 10 ticks, nothing lost: no audio counts as lost,
%% none is dropped or concealed, and every frame plays once, in order,
%% the first after the pause as it came.
stand_in_pause_test() ->
    [
        begin
            F = R div 50,
            Stand = fun(Seq) ->
                (cn(C, R, Seq))#{pt => Pt, payload => Payload}
            end,
            Plan =
                [[K] || K <- lists:seq(0, 12)] ++
                    [[Stand(K)] || K <- lists:seq(13, 22)] ++
                    [[K] || K <- lists:seq(23, 40)] ++ lists:duplicate(5, []),
            {Outs, L} = ticks(C, R, leg(1, C, R, #{dtmf_pt => 101}), Plan),
            Sent = [
                chappe_mix_plc_tests:tone(C, R, K)
             || K <- lists:seq(0, 12) ++ lists:seq(23, 40)
            ],
            ?assertEqual(Sent, [O || O <- Outs, O =/= none], {Pt, F}),
            ?assertMatch(
                #{lost := 0, dropped := 0, concealed := 0}, info(L), Pt
            ),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts(),
        {Pt, Payload} <- [{13, <<40>>}, {101, <<1, 10, 0, 160>>}]
    ].

%% A packet with the marker bit starts a talk spurt: a lost packet before
%% it is concealed, and its own frame plays as it came instead of being
%% cross-faded in.
spurt_plays_as_it_came_test() ->
    [
        begin
            Plan = ahead(14, [11, 12]),
            Spurt = (pkt(C, R, 12))#{marker => true},
            Marked =
                lists:sublist(Plan, 10) ++ [[Spurt] | lists:nthtail(11, Plan)],
            {Outs, L} = ticks(C, R, leg(1, C, R), Marked),
            [C11, P12] = lists:sublist(Outs, 11, 2),
            ?assert(is_binary(C11), C11),
            ?assertEqual(chappe_mix_plc_tests:tone(C, R, 12), P12),
            ?assertMatch(#{lost := 1, concealed := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% A leg the room takes nothing from (sendonly, inactive, muted) conceals
%% nothing: it pops what its buffer pops, and counts no concealed tick.
silent_legs_test() ->
    [
        begin
            {Outs, L} = ticks(C, R, leg(1, C, R, Opts), ahead(14, [11])),
            ?assertEqual(none, lists:nth(11, Outs), Opts),
            ?assertEqual(
                chappe_mix_plc_tests:tone(C, R, 12), lists:nth(12, Outs)
            ),
            ?assertMatch(#{lost := 1, concealed := 0}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts(),
        Opts <- [
            #{direction => sendonly}, #{direction => inactive}, #{mute => true}
        ]
    ].

%% ---- no frame lost, no change ----

%% Every schedule of schedules_run/1 without a stand-in, at each rate and
%% law, plays and counts what the leg played and counted before
%% concealment. The two with one (cn, events) play and count what
%% stand_in_pause_test/0 asks: f0f493f played the stand-ins' time again as
%% silence after the pause.
no_loss_schedules_test() ->
    chappe_mix_g711:init(),
    Runs = schedules_run(quiet),
    [?assertMatch({_, _, _, #{concealed := 0}}, Run) || Run <- Runs],
    ?assertEqual(
        ?SCHEDULES,
        digest([
            {C, N, Outs, maps:remove(concealed, I)}
         || {C, N, Outs, I} <- Runs
        ])
    ),
    [
        ?assertMatch({_, _, _, #{lost := 0, dropped := 0, concealed := 0}}, Run)
     || Run <- schedules_run(stood)
    ].

%% What a leg plays (each tick's payload, or none) and counts on each
%% schedule, for both laws at 8 kHz and L16 at 16 kHz, the leg taking
%% telephone-event on 101: the schedules without a stand-in (quiet), or
%% those with one (stood).
schedules_run(Which) ->
    [
        begin
            {Outs, L} = ticks(
                C, R, leg(1, C, R, #{dtmf_pt => 101}), schedule(N, C, R)
            ),
            Info = maps:with(
                [
                    lost,
                    late,
                    underruns,
                    received,
                    dropped,
                    events,
                    other_pt,
                    concealed
                ],
                info(L)
            ),
            chappe_mix_leg:close(L),
            {C, N, Outs, Info}
        end
     || {C, R} <- fmts(), N <- schedules(Which)
    ].

schedules(quiet) -> [quiet, quiet_marker, p10, p10_skew, ssrc, jitter];
schedules(stood) -> [cn, events].

%% quiet: 20 frames, 10 ticks of nothing (silence suppression: the
%% timestamp jumps, the sequence number does not), 20 frames; the same
%% with the marker bit on the first frame after the pause; cn: one comfort
%% noise packet at the start of the pause, on the next sequence number;
%% events: five RFC 4733 packets in place of audio; p10: two 10 ms
%% packets a tick; p10_skew: the second of them a tick late; ssrc: a new
%% source with no gap; jitter: every seventh packet a tick late, with the
%% next one.
schedule(quiet, C, R) ->
    talk(C, R, 1, 1, 20) ++ lists:duplicate(10, []) ++ talk(C, R, 21, 31, 20);
schedule(quiet_marker, C, R) ->
    [First | Rest] = talk(C, R, 21, 31, 20),
    talk(C, R, 1, 1, 20) ++ lists:duplicate(10, []) ++
        [[(P)#{marker => true} || P <- First] | Rest];
schedule(cn, C, R) ->
    F = R div 50,
    Cn = #{pt => 13, ssrc => 16#A, seq => 21, ts => 21 * F, payload => <<40>>},
    talk(C, R, 1, 1, 20) ++ [[Cn] | lists:duplicate(9, [])] ++
        talk(C, R, 22, 31, 20);
schedule(events, C, R) ->
    F = R div 50,
    Ev = [
        #{
            pt => 101,
            ssrc => 16#A,
            seq => S,
            ts => 21 * F,
            payload => <<1, 10, 0, 160>>
        }
     || S <- lists:seq(21, 25)
    ],
    talk(C, R, 1, 1, 20) ++ [[E] || E <- Ev] ++ talk(C, R, 26, 26, 20);
schedule(p10, C, R) ->
    [halves(C, R, T) || T <- lists:seq(1, 40)];
schedule(p10_skew, C, R) ->
    [
        [P || T0 <- [T - 1], T0 > 0, P <- tl(halves(C, R, T0))] ++
            [hd(halves(C, R, T))]
     || T <- lists:seq(1, 40)
    ];
schedule(ssrc, C, R) ->
    talk(C, R, 1, 1, 20) ++
        [[(pkt(C, R, 5000 + T, T))#{ssrc => 16#B}] || T <- lists:seq(21, 40)];
schedule(jitter, C, R) ->
    [
        case T rem 7 of
            0 -> [];
            1 when T > 1 -> [pkt(C, R, T - 1), pkt(C, R, T)];
            _ -> [pkt(C, R, T)]
        end
     || T <- lists:seq(1, 50)
    ].

%% N ticks of a frame each, sequence numbers from Seq, timestamps from
%% frame At.
talk(C, R, Seq, At, N) ->
    [[pkt(C, R, Seq + K, At + K)] || K <- lists:seq(0, N - 1)].

%% Tick T's frame as two 10 ms packets.
halves(C, R, T) ->
    F = R div 50,
    H = F div 2,
    W = chappe_mix_fmt:width(C),
    #{payload := P} = Pkt = pkt(C, R, T),
    <<X:(H * W)/binary, Y/binary>> = P,
    [
        Pkt#{seq => 2 * T, payload => X},
        Pkt#{seq => 2 * T + 1, ts => T * F + H, payload => Y}
    ].

digest(Term) ->
    chappe_mix_golden_tests:digest(Term).

%% With no frame missing, a leg pops what its jitter buffer pops, byte for
%% byte, whatever the packet sizes: the buffer alongside it, fed the
%% same, is what the leg played before concealment.
no_loss_is_unchanged_test() ->
    [
        begin
            F = R div 50,
            Ref0 = chappe_mix_jbuf:new(3, chappe_mix_fmt:fill(C), false, #{
                frame => F, width => chappe_mix_fmt:width(C)
            }),
            {Outs, {L, Ref, _}} = lists:mapfoldl(
                fun(Pkts, {L0, J0, Seq0}) ->
                    {{L1, J1}, Seq} = lists:foldl(
                        fun({Ts, Len}, {{LA, JA}, Seq}) ->
                            P = chappe_mix_plc_tests:samples(C, R, Ts, Len),
                            Pkt = #{
                                pt => pt(C),
                                ssrc => 16#A,
                                seq => Seq,
                                ts => Ts,
                                csrcs => [],
                                payload => P
                            },
                            {
                                {
                                    take(Pkt, LA),
                                    chappe_mix_jbuf:push(16#A, Seq, Ts, P, JA)
                                },
                                Seq + 1
                            }
                        end,
                        {{L0, J0}, Seq0},
                        Pkts
                    ),
                    {L2, Out} = chappe_mix_leg:pop(L1),
                    {Want, J2} = chappe_mix_jbuf:pop(J1),
                    {{Out, Want}, {L2, J2, Seq}}
                end,
                {leg(1, C, R), Ref0, 1},
                plan(F)
            ),
            [?assertEqual(none_for(Want), Out) || {Out, Want} <- Outs],
            %% the stream never ran dry: no tick was concealed
            ?assertEqual([], [x || {_, silence} <- Outs]),
            ?assertMatch(
                #{underruns := 0, lost := 0}, chappe_mix_jbuf:stats(Ref)
            ),
            ?assertMatch(#{concealed := 0}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

none_for(silence) -> none;
none_for(P) -> P.

%% The packets that arrive before each tick, as {Ts, Len} in samples:
%% 20 ms ones for 20 ticks, two 10 ms halves for 20, then two 30 ms ones
%% every third tick, which cover the three ticks from it.
plan(F) ->
    H = F div 2,
    T = 3 * F div 2,
    [[{K * F, F}] || K <- lists:seq(1, 20)] ++
        [[{K * F, H}, {K * F + H, H}] || K <- lists:seq(21, 40)] ++
        lists:append([
            [[{(41 + 3 * J) * F, T}, {(41 + 3 * J) * F + T, T}], [], []]
         || J <- lists:seq(0, 9)
        ]).

%% ---- a seeded loss through the room ----

%% Leg A sends a steady tone through seeded burst loss, in phase with the
%% tick, and leg B hears A alone. A jitter buffer fed what A gets says,
%% tick by tick, whether it had a frame, knew the frame lost, ran dry on
%% a stream that has lost packets (dry) or waited; from that alone the
%% model below says which ticks B hears: a lost or dry tick right after
%% audio starts a concealment of three ticks at most (a wait inside it is
%% concealed too), a wait right after audio is silence and ends it. B's
%% packets carry A on exactly those ticks. Every packet A gets plays on
%% its own tick and each lost one counts once, in both timestamp shapes.
seeded_loss_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        [seeded_loss(C, R, Shape) || {C, R} <- fmts(), Shape <- shapes()]
    end}.

seeded_loss(C, R, Shape) ->
    rand:seed(exsss, {2026, 12, 1}),
    F = R div 50,
    W = chappe_mix_fmt:width(C),
    Rx = rx(),
    {ok, Port} = inet:port(Rx),
    A = leg(1, C, R),
    B = leg(2, C, R, #{remote => {?LO, Port}}),
    Ref0 = chappe_mix_jbuf:new(3, chappe_mix_fmt:fill(C), false, #{
        frame => F, width => W
    }),
    Lost = bursts(1000),
    %% read what B sends on every tick: a thousand packets left queued
    %% overflow the receive buffer a Linux host caps (net.core.rmem_max)
    {Kinds, {Legs, _, Sent, _}} = lists:mapfoldl(
        fun({T, Gone}, {Legs0, J0, Sent0, Gaps}) ->
            {Legs1, J1, Gaps1} =
                case Gone of
                    true ->
                        {Legs0, J0, Gaps + 1};
                    false ->
                        At = seeded_at(Shape, T, Gaps),
                        #{payload := P} = Pkt = pkt(C, R, T, At),
                        {
                            Legs0#{1 := take(Pkt, maps:get(1, Legs0))},
                            chappe_mix_jbuf:push(16#A, T, At * F, P, J0),
                            Gaps
                        }
                end,
            {Legs2, _, _, _} = chappe_mix_room:mix(Legs1, 0, undefined, F),
            {Out, J2} = chappe_mix_jbuf:pop_why(J1),
            {kind(Out), {Legs2, J2, [Sent0, drain(Rx, 0)], Gaps1}}
        end,
        {#{1 => A, 2 => B}, Ref0, [], 0},
        lists:enumerate(Lost)
    ),
    Heard = [
        P
     || {ok, #{payload := P}} <- [
            chappe_mix_rtp:parse(X)
         || X <- lists:flatten([Sent, drain(Rx)])
        ]
    ],
    ?assertEqual(length(Lost), length(Heard)),
    Want = model(Kinds),
    Got = [rms(C, P) > 100 || P <- Heard],
    ?assertEqual(Want, Got),
    %% every packet that came played on its own tick, and every one lost
    %% before the last that came counted once
    ?assertEqual([not G || G <- Lost], [K =:= frame || K <- Kinds], Shape),
    Info = info(maps:get(1, Legs)),
    Gone = length([
        x
     || true <- lists:dropwhile(fun(G) -> G end, lists:reverse(Lost))
    ]),
    ?assertMatch(#{dropped := 0, prefill := 1}, Info, Shape),
    ?assertEqual(Gone, maps:get(lost, Info), Shape),
    %% the pattern exercises both: dry ticks concealed, and dry ticks
    %% left silent (the first burst, and a burst past three)
    Concealed = maps:get(concealed, Info),
    Silent = length([x || {K, false} <- lists:zip(Kinds, Want), K =/= frame]),
    ?assertEqual(
        Concealed,
        length([x || {K, true} <- lists:zip(Kinds, Want), K =/= frame])
    ),
    ?assert(Concealed > 5, {C, Shape, Concealed, Silent}),
    ?assert(Silent > 0, Silent),
    [chappe_mix_leg:close(L) || L <- maps:values(Legs)],
    gen_udp:close(Rx).

%% The frame tick T's packet is on: rtpengine leaves the Gaps packets
%% lost before it out of the timestamps.
seeded_at(consistent, T, _Gaps) -> T;
seeded_at(rtpengine, T, Gaps) -> T - Gaps.

kind(lost) -> lost;
kind(wait) -> wait;
kind(dry) -> dry;
kind(_Frame) -> frame.

%% Whether each tick is heard, from what the buffer said: the state is
%% idle (nothing to conceal) or the ticks since the last frame. dry is a
%% loss right after a frame, a wait anywhere else.
model(Kinds) ->
    model(Kinds, idle, []).

model([], _Run, Acc) ->
    lists:reverse(Acc);
model([frame | T], _Run, Acc) ->
    model(T, 0, [true | Acc]);
model([dry | T], 0, Acc) ->
    model([lost | T], 0, Acc);
model([dry | T], Run, Acc) ->
    model([wait | T], Run, Acc);
model([lost | T], idle, Acc) ->
    model(T, idle, [false | Acc]);
model([lost | T], Run, Acc) when Run >= 3 ->
    model(T, Run, [false | Acc]);
model([lost | T], Run, Acc) ->
    model(T, Run + 1, [true | Acc]);
model([wait | T], Run, Acc) when Run =:= idle; Run =:= 0; Run >= 3 ->
    model(T, idle, [false | Acc]);
model([wait | T], Run, Acc) ->
    model(T, Run + 1, [true | Acc]).

rms(C, P) -> chappe_mix_plc_tests:rms(C, P).

%% The loss: after 20 clean ticks, so the stream has started, a burst of
%% 1 to 5 packets begins on 2% of the ticks (about 6% of the packets
%% lost), as the impairment of the quality runs does.
bursts(N) ->
    bursts(N - 20, lists:duplicate(20, false)).

bursts(N, Acc) when N =< 0 ->
    lists:sublist(Acc, length(Acc) + N);
bursts(N, Acc) ->
    case rand:uniform(50) of
        1 ->
            Len = rand:uniform(5),
            bursts(N - Len - 1, Acc ++ lists:duplicate(Len, true) ++ [false]);
        _ ->
            bursts(N - 1, Acc ++ [false])
    end.

rx() ->
    {ok, S} = gen_udp:open(0, [
        binary, {active, false}, {ip, ?LO}, {recbuf, 1000000}
    ]),
    S.

drain(S) ->
    drain(S, 200).

%% the packets queued on S, waiting Timeout ms for each
drain(S, Timeout) ->
    case gen_udp:recv(S, 0, Timeout) of
        {ok, {_, _, Pkt}} -> [Pkt | drain(S, Timeout)];
        {error, timeout} -> []
    end.

%% A 48 kHz L16 leg splits each 20 ms tick (1920 bytes) into two 10 ms RTP
%% packets (960 bytes each) with consecutive sequence numbers and a 480-sample
%% timestamp step so every UDP packet stays below the 1500-byte Ethernet MTU.
send_48k_splits_into_10ms_packets_test() ->
    Rx = rx(),
    {ok, Port} = inet:port(Rx),
    Dfl = #{ip => ?LO, law => ulaw, rate => 48000, depth => 3, ssrc => 42},
    {ok, L0} = chappe_mix_leg:open(1, #{remote => {?LO, Port}}, Dfl),
    First = binary:copy(<<1, 2>>, 480),
    Second = binary:copy(<<3, 4>>, 480),
    L1 = chappe_mix_leg:send(L0, <<First/binary, Second/binary>>, [99]),
    L2 = chappe_mix_leg:advance(L1, 960),
    _L3 = chappe_mix_leg:send(L2, none, []),
    Pkts = drain(Rx, 100),
    ok = gen_udp:close(Rx),
    chappe_mix_leg:close(L2),
    ?assertEqual(4, length(Pkts)),
    [P1, P2, P3, P4] = [element(2, chappe_mix_rtp:parse(B)) || B <- Pkts],
    ?assertEqual(First, maps:get(payload, P1)),
    ?assertEqual(Second, maps:get(payload, P2)),
    ?assertEqual(960, byte_size(maps:get(payload, P3))),
    ?assertEqual(960, byte_size(maps:get(payload, P4))),
    Seq1 = maps:get(seq, P1),
    Ts1 = maps:get(ts, P1),
    ?assertEqual((Seq1 + 1) band 16#FFFF, maps:get(seq, P2)),
    ?assertEqual((Seq1 + 2) band 16#FFFF, maps:get(seq, P3)),
    ?assertEqual((Seq1 + 3) band 16#FFFF, maps:get(seq, P4)),
    ?assertEqual((Ts1 + 480) band 16#FFFFFFFF, maps:get(ts, P2)),
    ?assertEqual((Ts1 + 960) band 16#FFFFFFFF, maps:get(ts, P3)),
    ?assertEqual((Ts1 + 1440) band 16#FFFFFFFF, maps:get(ts, P4)),
    ?assertEqual([99], maps:get(csrcs, P1)),
    ?assertEqual([99], maps:get(csrcs, P2)).
