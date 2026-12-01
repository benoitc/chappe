%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% A leg's tick when its jitter buffer has nothing to play: what the leg
%% pops (chappe_mix_leg:pop/1) and counts. Packets go in through
%% chappe_mix_leg:take/3 one tick at a time, as chappe_mix_conf feeds
%% them, at 8 kHz on both G.711 laws and at 16 kHz on L16. A seeded loss
%% pattern then runs through the room's tick (chappe_mix_room:mix/4) to
%% the bytes a listener gets: no tick is silent while the concealment
%% covers it.
-module(chappe_mix_leg_tests).

-include_lib("eunit/include/eunit.hrl").

-define(LO, {127, 0, 0, 1}).

fmts() -> [{ulaw, 8000}, {alaw, 8000}, {l16, 16000}].

leg(Id, Codec, Rate) ->
    leg(Id, Codec, Rate, undefined).

leg(Id, Codec, Rate, Remote) ->
    Opts =
        case Codec of
            l16 -> #{};
            Law -> #{law => Law}
        end,
    {ok, L} = chappe_mix_leg:open(Id, Opts#{remote => Remote}, #{
        ip => ?LO, rate => Rate, law => ulaw, depth => 3, ssrc => 16#1000 + Id
    }),
    L.

pt(l16) -> 96;
pt(Law) -> chappe_mix_fmt:pt(Law).

%% Packet Seq of a 20 ms tone stream.
pkt(Codec, Rate, Seq) ->
    #{
        pt => pt(Codec),
        ssrc => 16#A,
        seq => Seq,
        ts => Seq * (Rate div 50),
        csrcs => [],
        payload => chappe_mix_plc_tests:tone(Codec, Rate, Seq)
    }.

take(Pkt, L) ->
    chappe_mix_leg:take(Pkt, {?LO, 5000}, L).

%% One tick per item: the packets that arrive before it, then the pop.
ticks(Codec, Rate, L0, Plan) ->
    lists:mapfoldl(
        fun(Seqs, L) ->
            L1 = lists:foldl(
                fun(S, Acc) -> take(pkt(Codec, Rate, S), Acc) end, L, Seqs
            ),
            {L2, Out} = chappe_mix_leg:pop(L1),
            {Out, L2}
        end,
        L0,
        Plan
    ).

info(L) -> chappe_mix_leg:info(L).

%% A packet that never comes: the leg plays a frame on each tick it would
%% have been silent for, and counts it. The first loss in a call costs
%% three ticks (the underrun, the wait for the grown prefill, the lost
%% frame's own time), all three concealed; then the stream plays on.
lost_packet_is_concealed_test() ->
    [
        begin
            L0 = leg(1, C, R),
            Plan = [[S] || S <- lists:seq(1, 10)] ++ [[], [12], [13], [14]],
            {Outs, L} = ticks(C, R, L0, Plan),
            [C1, C2, C3, P12] = lists:nthtail(10, Outs),
            [?assert(is_binary(X), {C, X}) || X <- [C1, C2, C3]],
            ?assertNotEqual(chappe_mix_plc_tests:tone(C, R, 12), P12),
            ?assertMatch(#{lost := 1, concealed := 3}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% A sender that stops: three ticks concealed, then silence (none).
silence_after_three_test() ->
    [
        begin
            L0 = leg(1, C, R),
            Plan = [[S] || S <- lists:seq(1, 10)] ++ lists:duplicate(6, []),
            {Outs, L} = ticks(C, R, L0, Plan),
            [C1, C2, C3 | Rest] = lists:nthtail(10, Outs),
            [?assert(is_binary(X)) || X <- [C1, C2, C3]],
            ?assertEqual([none, none, none], Rest),
            ?assertMatch(#{concealed := 3}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% The frame the stream comes back with is cross-faded in over its first
%% 2.5 ms; past them it is the packet as it came.
resume_crossfade_test() ->
    [
        begin
            L0 = leg(1, C, R),
            Plan = [[S] || S <- lists:seq(1, 10)] ++ [[], [12], [13], [14]],
            {Outs, L} = ticks(C, R, L0, Plan),
            Back = lists:last(Outs),
            Came = chappe_mix_plc_tests:tone(C, R, 12),
            Skip = (R div 400) * chappe_mix_fmt:width(C),
            ?assertNotEqual(
                binary:part(Came, 0, Skip), binary:part(Back, 0, Skip)
            ),
            ?assertEqual(
                binary:part(Came, Skip, byte_size(Came) - Skip),
                binary:part(Back, Skip, byte_size(Back) - Skip)
            ),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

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

%% Each member's counts are in its info: frames lost, ticks concealed,
%% packets that came too late to play.
counts_test() ->
    [
        begin
            L0 = leg(1, C, R),
            Plan = [[S] || S <- lists:seq(1, 10)] ++ [[], [12], [13], [14, 11]],
            {_, L} = ticks(C, R, L0, Plan),
            ?assertMatch(#{lost := 1, concealed := 3, late := 1}, info(L)),
            chappe_mix_leg:close(L)
        end
     || {C, R} <- fmts()
    ].

%% ---- a seeded loss through the room ----

%% Leg A sends a steady tone through seeded burst loss, leg B hears A
%% alone. A jitter buffer
%% fed what A gets says which ticks had no frame of A's; on each of those
%% B's packet carries A's concealment while the run is 3 ticks or less,
%% and silence past them. On every other tick B hears A.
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
    B = leg(2, C, R, {?LO, Port}),
    Ref0 = chappe_mix_jbuf:new(3, chappe_mix_fmt:fill(C), false, #{
        frame => F, width => W
    }),
    Lost = bursts(500),
    {Empty, {Legs, _}} = lists:mapfoldl(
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
            {Out, J2} = chappe_mix_jbuf:pop(J1),
            {Out =:= silence, {Legs2, J2}}
        end,
        {#{1 => A, 2 => B}, Ref0},
        lists:enumerate(Lost)
    ),
    Heard = [
        P
     || {ok, #{payload := P}} <- [chappe_mix_rtp:parse(X) || X <- drain(Rx)]
    ],
    ?assertEqual(length(Lost), length(Heard)),
    Want = expect(Empty),
    Got = [rms(C, P) > 100 || P <- Heard],
    ?assertEqual(Want, Got),
    %% the pattern exercises both: concealed ticks, and runs that outlast
    %% the concealment
    Concealed = maps:get(concealed, info(maps:get(1, Legs))),
    Silent = length([x || {true, false} <- lists:zip(Empty, Want)]),
    ?assert(Concealed > 10, Concealed),
    ?assert(Silent > 0, Silent),
    [chappe_mix_leg:close(L) || L <- maps:values(Legs)],
    gen_udp:close(Rx).

%% Whether each tick is heard: not before A's first frame, and on a tick
%% without a frame only while the run is at most 3 ticks long.
expect(Empty) ->
    expect(Empty, false, 0, []).

expect([], _Started, _Run, Acc) ->
    lists:reverse(Acc);
expect([true | T], false, _Run, Acc) ->
    expect(T, false, 0, [false | Acc]);
expect([true | T], true, Run, Acc) ->
    expect(T, true, Run + 1, [Run + 1 =< 3 | Acc]);
expect([false | T], _Started, _Run, Acc) ->
    expect(T, true, 0, [true | Acc]).

rms(C, P) -> chappe_mix_plc_tests:rms(C, P).

%% The loss: after 20 clean ticks, so the stream has started, a burst of
%% 2 to 5 packets begins on 1% of the ticks (about 3% of the packets
%% lost), as the impairment of the quality runs does.
bursts(N) ->
    bursts(N - 20, lists:duplicate(20, false)).

bursts(N, Acc) when N =< 0 ->
    lists:sublist(Acc, length(Acc) + N);
bursts(N, Acc) ->
    case rand:uniform(100) of
        1 ->
            Len = 1 + rand:uniform(4),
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
