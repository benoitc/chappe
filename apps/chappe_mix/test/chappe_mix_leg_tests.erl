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

-export([schedules_run/0, digest/1]).

-define(LO, {127, 0, 0, 1}).

%% digest(schedules_run()) without the concealed counts, taken on
%% f0f493f, the mixer before concealment
-define(SCHEDULES,
    <<"9baa31ba0eb1a5323e8ef2917e82f94e3f2dc459da7c15703e3054f9e0fff0b4">>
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

%% The first loss of a call, before the prefill has grown: the buffer
%% runs dry and waits on the lost packet's tick and the next, which a
%% pause would look like too, and only then knows the frame is lost. All
%% three ticks stay silent, as before concealment.
first_loss_is_silent_test() ->
    [
        begin
            Plan = [[S] || S <- lists:seq(1, 10)] ++ [[], [12], [13], [14]],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            ?assertEqual([none, none, none], lists:sublist(Outs, 11, 3)),
            ?assertEqual(chappe_mix_plc_tests:tone(C, R, 12), lists:last(Outs)),
            ?assertMatch(#{lost := 1, concealed := 0}, info(L)),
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

%% ---- pauses ----

%% The sender put comfort noise or an RFC 4733 event in place of the
%% audio: its time is a pause, not a loss. Nothing is concealed, and the
%% frame after plays as it came.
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
                    ?assertEqual(none, lists:nth(11, Outs), Before),
                    ?assertEqual(
                        chappe_mix_plc_tests:tone(C, R, 12), lists:nth(12, Outs)
                    ),
                    ?assertMatch(#{lost := 1, concealed := 0}, info(L)),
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

%% Comfort noise while a loss is being concealed ends the concealment at
%% once: the next lost tick is silence.
stand_in_ends_concealment_test() ->
    [
        begin
            %% 11 and 12 lost, 13 there before tick 11, then comfort noise
            %% on 14 before tick 12: tick 11 is concealed, tick 12 is not
            Plan =
                lists:sublist(ahead(16, [11, 12, 13, 14]), 9) ++
                    [[13], [], [cn(C, R, 14)], [], [15]],
            {Outs, L} = ticks(C, R, leg(1, C, R), Plan),
            [C11, S12, P13] = lists:sublist(Outs, 11, 3),
            ?assert(is_binary(C11), C11),
            ?assertEqual(none, S12),
            ?assertEqual(chappe_mix_plc_tests:tone(C, R, 13), P13),
            ?assertMatch(#{concealed := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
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

%% Every schedule of schedules_run/0, at each rate and law, plays and
%% counts what the leg played and counted before concealment.
no_loss_schedules_test() ->
    chappe_mix_g711:init(),
    Runs = schedules_run(),
    [?assertMatch({_, _, _, #{concealed := 0}}, Run) || Run <- Runs],
    ?assertEqual(
        ?SCHEDULES,
        digest([
            {C, N, Outs, maps:remove(concealed, I)}
         || {C, N, Outs, I} <- Runs
        ])
    ).

%% What a leg plays (each tick's payload, or none) and counts on each
%% schedule, for both laws at 8 kHz and L16 at 16 kHz, the leg taking
%% telephone-event on 101.
schedules_run() ->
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
     || {C, R} <- fmts(),
        N <- [quiet, quiet_marker, cn, events, p10, p10_skew, ssrc, jitter]
    ].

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

%% Leg A sends a steady tone through seeded burst loss, leg B hears A
%% alone. A jitter buffer fed what A gets says, tick by tick, whether it
%% had a frame, knew the frame lost, or waited; from that alone the model
%% below says which ticks B hears: a lost tick right after audio starts a
%% concealment of three ticks at most (a wait inside it is concealed
%% too), a wait right after audio is silence and ends it. B's packets
%% carry A on exactly those ticks.
seeded_loss_test_() ->
    {timeout, 60, fun() ->
        chappe_mix_g711:init(),
        [seeded_loss(C, R) || {C, R} <- fmts()]
    end}.

seeded_loss(C, R) ->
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
    {Kinds, {Legs, _}} = lists:mapfoldl(
        fun({T, Gone}, {Legs0, J0}) ->
            {Legs1, J1} =
                case Gone of
                    true ->
                        {Legs0, J0};
                    false ->
                        #{payload := P} = Pkt = pkt(C, R, T),
                        {
                            Legs0#{1 := take(Pkt, maps:get(1, Legs0))},
                            chappe_mix_jbuf:push(16#A, T, T * F, P, J0)
                        }
                end,
            {Legs2, _, _, _} = chappe_mix_room:mix(Legs1, 0, undefined, F),
            {Out, J2} = chappe_mix_jbuf:pop_why(J1),
            {kind(Out), {Legs2, J2}}
        end,
        {#{1 => A, 2 => B}, Ref0},
        lists:enumerate(Lost)
    ),
    Heard = [
        P
     || {ok, #{payload := P}} <- [chappe_mix_rtp:parse(X) || X <- drain(Rx)]
    ],
    ?assertEqual(length(Lost), length(Heard)),
    Want = model(Kinds),
    Got = [rms(C, P) > 100 || P <- Heard],
    ?assertEqual(Want, Got),
    %% the pattern exercises both: lost ticks concealed, and lost ticks
    %% left silent (a burst that ran the buffer dry first)
    Concealed = maps:get(concealed, info(maps:get(1, Legs))),
    Silent = length([x || {lost, false} <- lists:zip(Kinds, Want)]),
    ?assertEqual(
        Concealed,
        length([x || {K, true} <- lists:zip(Kinds, Want), K =/= frame])
    ),
    ?assert(Concealed > 5, {C, Concealed, Silent}),
    ?assert(Silent > 0, Silent),
    [chappe_mix_leg:close(L) || L <- maps:values(Legs)],
    gen_udp:close(Rx).

kind(lost) -> lost;
kind(wait) -> wait;
kind(_Frame) -> frame.

%% Whether each tick is heard, from what the buffer said: the state is
%% idle (nothing to conceal) or the ticks since the last frame.
model(Kinds) ->
    model(Kinds, idle, []).

model([], _Run, Acc) ->
    lists:reverse(Acc);
model([frame | T], _Run, Acc) ->
    model(T, 0, [true | Acc]);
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
    case gen_udp:recv(S, 0, 200) of
        {ok, {_, _, Pkt}} -> [Pkt | drain(S)];
        {error, timeout} -> []
    end.
