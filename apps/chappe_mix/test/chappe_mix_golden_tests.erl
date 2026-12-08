%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% The 8 kHz path, pinned to its bytes. A seeded run through the parts of
%% a tick (the jitter buffer, the sum, the N-1 encode with each
%% listener's gain carried from frame to frame, the room's PCM, a party's
%% PCM, the jitter of the reports) is hashed, and the hash is the one the
%% G.711 mixer gave before the 16 kHz room was added, but for the jitter
%% buffer's handling of loss since (see GOLDEN). A second seeded run
%% drives the tick itself, as chappe_mix_conf does: legs, their packets,
%% chappe_mix_room:mix and the taps, and hashes every packet each leg
%% sends and every tap frame. A change that moves one byte of what an
%% 8 kHz room sends, one tap sample or one jitter estimate, changes a hash.
%% The same tick run with nothing lost keeps the hash of the mixer before
%% concealment: a frame from every leg on every tick, or talk spurts with
%% the pauses between them (quiet, comfort noise, RFC 4733 events) at
%% 8 and 16 kHz.
-module(chappe_mix_golden_tests).

-define(EUNIT_NOAUTO, true).
-include_lib("eunit/include/eunit.hrl").
-include_lib("chappe_mix/src/chappe_mix_leg.hrl").

-export([all/0, run/0, tick_run/0, tick_run/1, digest/1]).

all() ->
    [
        golden_test_(),
        tick_golden_test_(),
        tick_clean_golden_test_(),
        tick_quiet_golden_test_(),
        tick_pauses_golden_test_()
    ].

%% digest(run()). Taken on the G.711-only mixer (the parent of this test)
%% it was 6310f464...; it moved when the jitter buffer began to tell a dry
%% run that was loss from a late packet: the buffer streams of run/0 lose
%% packets, and after such a run the frames that follow now play a tick
%% earlier instead of a frame or more of them being dropped past the
%% depth (5b02f9b2...), and again when a dry run on a frame partly
%% buffered (packets of 10 to 30 ms) began to be told from the packet past
%% it, its lost time skipped. Mix, party and jitter parts are unchanged.
-define(GOLDEN,
    <<"cebc17be073fc5e3462ce5677c8982ebe8746dd7dd01dc9b221d87a4f3acf731">>
).

%% digest(tick_run()). Taken on 374b478, the G.711-only mixer, with the
%% three calls of tick/3 in their form of then (see there), it was
%% b641b11e...; it moved when legs began to conceal the frames this run
%% loses (chappe_mix_plc), when comfort noise stopped counting as lost
%% audio (7ec6f87d...), when a dry run that was loss stopped adding
%% delay and a stream that has lost packets began to conceal the tick it
%% runs dry on (d90900b2...), and when a dry run on a frame partly
%% buffered (this run's 10 and 30 ms packets) began to be told apart and
%% the lost time still ahead of the packet began to count toward the
%% prefill (a grown prefill keeps its lag after a loss); it is now those
%% changes'. GOLDEN_TICK_CLEAN and
%% GOLDEN_TICK_QUIET keep runs with nothing lost on the bytes of before.
-define(GOLDEN_TICK,
    <<"034b5b848a873735d4a4faf3f45acecd63ee88393d9dd0105971abf0772f0b92">>
).

%% digest(tick_run(quiet)) and digest(tick_run(quiet16)), taken on
%% f0f493f, the mixer before concealment
-define(GOLDEN_TICK_QUIET,
    <<"c871ed1ecf9cfc684af15fcc7a12f467519c9621a870525f4b4c5ca275fb2fd7">>
).
-define(GOLDEN_TICK_QUIET16,
    <<"26b45eac11bb547a45d90b7dd3182359ab865fba2039398d4cc24b0c721fac85">>
).

%% digest(tick_run(clean)), taken on f0f493f, the mixer before
%% concealment
-define(GOLDEN_TICK_CLEAN,
    <<"9bbd51b935de282d180b682ce50f191f926e977dd603d2915d68f139a98fc8fa">>
).

golden_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        ?assertEqual(?GOLDEN, digest(run()))
    end}.

tick_golden_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        ?assertEqual(?GOLDEN_TICK, digest(tick_run()))
    end}.

%% No frame missing, no change: a room where every leg has its frame on
%% every tick once it has started sends the bytes it sent before
%% concealment existed.
tick_clean_golden_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        {Out, _} = Run = tick_run(clean),
        %% every leg the room takes from has its frame on every tick from
        %% its start (leg I at tick I) on: no tick is concealed
        Speak = [1, 2, 3, 5, 6, 7, 9],
        [
            ?assertEqual([I || I <- Speak, I =< T], maps:keys(Frames))
         || {T, {_, Frames, _}} <- lists:enumerate(Out)
        ],
        ?assertEqual(?GOLDEN_TICK_CLEAN, digest(Run))
    end}.

%% Nothing lost, pauses kept: talk spurts with the quiet pauses of a
%% sender that suppresses silence between them, in an 8 kHz room of both
%% laws and in a 16 kHz room. The jitter buffer has no frame on every tick
%% of a pause, yet nothing is concealed: the room sends the bytes it sent
%% before concealment existed.
tick_quiet_golden_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        ?assertEqual(?GOLDEN_TICK_QUIET, digest(tick_run(quiet))),
        ?assertEqual(?GOLDEN_TICK_QUIET16, digest(tick_run(quiet16)))
    end}.

%% The same spurts and pauses, but some pauses start with comfort noise
%% and others are RFC 4733 events in place of audio: the room sends the
%% bytes of the quiet run, a pause being a pause whatever the sender
%% filled it with. On f0f493f this run differed (07d21ce2... and
%% 052223e7...): the buffer took each comfort noise or event packet for
%% lost audio, played its time again as silence after the pause and then
%% dropped the first audio packet of the next talk spurt.
tick_pauses_golden_test_() ->
    {timeout, 120, fun() ->
        chappe_mix_g711:init(),
        ?assertEqual(?GOLDEN_TICK_QUIET, digest(tick_run(pauses))),
        ?assertEqual(?GOLDEN_TICK_QUIET16, digest(tick_run(pauses16)))
    end}.

%% Deterministic: the keys of a map are encoded in sorted order, not in
%% the order of the atom table, which depends on what ran before.
digest(Term) ->
    string:lowercase(
        binary:encode_hex(
            crypto:hash(sha256, term_to_binary(Term, [deterministic]))
        )
    ).

run() ->
    rand:seed(exsss, {2026, 11, 24}),
    [
        {mix, [room(K) || K <- lists:seq(1, 12)]},
        {jbuf, [stream(K) || K <- lists:seq(1, 8)]},
        {party, [party() || _ <- lists:seq(1, 20)]},
        {jitter, [jitter(K) || K <- lists:seq(1, 4)]}
    ].

%% A room of 1 to 40 legs over 30 frames: mixed laws, muted legs, legs
%% with nothing to play, short frames, loud frames that clip, listeners
%% kept from hearing others. Each frame: every leg's payload, its gain,
%% and the room's PCM.
room(_K) ->
    N = rand:uniform(40),
    Legs = [{law(), rand:uniform(6) =:= 1} || _ <- lists:seq(1, N)],
    Loud = rand:uniform(3) =:= 1,
    {Out, _} = lists:mapfoldl(
        fun(_T, Gains) -> frame(Legs, Loud, Gains) end,
        [1.0 || _ <- Legs],
        lists:seq(1, 30)
    ),
    Out.

frame(Legs, Loud, Gains) ->
    Frames = [{Law, codes(Loud), Muted} || {Law, Muted} <- Legs],
    Sum = lists:foldl(
        fun
            ({Law, Codes, false}, Acc) when Codes =/= none ->
                chappe_mix_dsp:add(Acc, Law, Codes);
            (_, Acc) ->
                Acc
        end,
        chappe_mix_dsp:new(),
        Frames
    ),
    %% the same sum through add_level/3, as with talker events
    {Level, Energies} = lists:foldl(
        fun
            ({Law, Codes, false}, {Acc, Es}) when Codes =/= none ->
                {Acc1, E} = chappe_mix_dsp:add_level(Acc, Law, Codes),
                {Acc1, [E | Es]};
            (_, Acc) ->
                Acc
        end,
        {chappe_mix_dsp:new(), []},
        Frames
    ),
    Mixed = chappe_mix_dsp:mixed(Sum),
    Mixed = chappe_mix_dsp:mixed(Level),
    Indexed = lists:enumerate(Frames),
    {Payloads, Gains1} = lists:unzip([
        chappe_mix_dsp:encode(Mixed, Law, out(I, Indexed), G)
     || {{I, {Law, _, _}}, G} <- lists:zip(Indexed, Gains)
    ]),
    {{Payloads, Gains1, Energies, chappe_mix_dsp:pcm(Mixed)}, Gains1}.

%% What leg I does not hear: its own frame and, one time in four, the
%% next leg's too.
out(I, Indexed) ->
    Own = [{Law, C} || {J, {Law, C, false}} <- Indexed, J =:= I, C =/= none],
    Next = [
        {Law, C}
     || rand:uniform(4) =:= 1,
        {J, {Law, C, false}} <- Indexed,
        J =:= I + 1,
        C =/= none
    ],
    case Own ++ Next of
        [] -> none;
        [F] -> F;
        Fs -> Fs
    end.

law() -> lists:nth(rand:uniform(2), [ulaw, alaw]).

codes(Loud) ->
    case rand:uniform(6) of
        1 ->
            none;
        2 ->
            rand:bytes(lists:nth(rand:uniform(3), [40, 80, 120]));
        _ when Loud ->
            %% the loud end of both laws
            <<
                <<(lists:nth(rand:uniform(4), [16#00, 16#80, 16#2A, 16#AA]))>>
             || _ <- lists:seq(1, 160)
            >>;
        _ ->
            rand:bytes(160)
    end.

%% One stream through a jitter buffer: packets of 10 to 200 ms, lost,
%% reordered, late, a pause, an SSRC change, sequence and timestamp
%% wraps, a burst past the depth. Every pop and the stats at the end.
stream(K) ->
    J0 = chappe_mix_jbuf:new(
        2 + rand:uniform(4),
        lists:nth(rand:uniform(2), [16#FF, 16#D5]),
        K rem 2 =:= 0
    ),
    Seq0 = 16#FFFF - rand:uniform(40),
    Ts0 = 16#FFFFFFFF - rand:uniform(4000),
    {Pops, J, _} = lists:foldl(
        fun(Step, {Acc, J1, St}) ->
            {J2, St1} = step(Step, J1, St),
            {F, J3} = chappe_mix_jbuf:pop(J2),
            {[F | Acc], J3, St1}
        end,
        {[], J0, #{ssrc => 7, seq => Seq0, ts => Ts0, held => []}},
        lists:seq(1, 400)
    ),
    {lists:reverse(Pops), chappe_mix_jbuf:stats(J)}.

step(_Step, J, #{ssrc := Ssrc, seq := Seq, ts := Ts, held := Held} = St) ->
    Dur = lists:nth(rand:uniform(7), [80, 160, 160, 160, 240, 400, 1600]),
    Pkt = {Ssrc, Seq band 16#FFFF, Ts band 16#FFFFFFFF, rand:bytes(Dur)},
    Next = St#{seq := Seq + 1, ts := Ts + Dur},
    case rand:uniform(40) of
        1 ->
            %% lost
            {J, Next#{held := Held}};
        2 ->
            %% held back, sent after the next one
            {J, Next#{held := [Pkt | Held]}};
        3 ->
            %% a pause of a sender that suppresses silence
            {push([Pkt | Held], J), Next#{ts := Ts + Dur + 8000, held := []}};
        4 ->
            %% a new SSRC
            {push([Pkt | Held], J), Next#{ssrc := Ssrc + 1, held := []}};
        5 ->
            %% a burst: three packets at once
            P2 =
                {Ssrc, (Seq + 1) band 16#FFFF, (Ts + Dur) band 16#FFFFFFFF,
                    rand:bytes(Dur)},
            P3 =
                {Ssrc, (Seq + 2) band 16#FFFF, (Ts + 2 * Dur) band 16#FFFFFFFF,
                    rand:bytes(Dur)},
            {push([P3, P2, Pkt | Held], J), Next#{
                seq := Seq + 3, ts := Ts + 3 * Dur, held := []
            }};
        6 ->
            %% a packet from long ago: late
            Old =
                {Ssrc, (Seq - 50) band 16#FFFF,
                    (Ts - 50 * 160) band 16#FFFFFFFF, rand:bytes(160)},
            {push([Old, Pkt | Held], J), Next#{held := []}};
        7 ->
            %% a 20 ms packet placed by its sequence number alone
            {
                chappe_mix_jbuf:push(
                    Ssrc, Seq band 16#FFFF, rand:bytes(160), J
                ),
                Next#{ts := Ts + 160}
            };
        _ ->
            {push([Pkt | Held], J), Next#{held := []}}
    end.

%% Packets in the order given, oldest last.
push(Pkts, J) ->
    lists:foldl(
        fun({Ssrc, Seq, Ts, P}, Acc) ->
            chappe_mix_jbuf:push(Ssrc, Seq, Ts, P, Acc)
        end,
        J,
        lists:reverse(Pkts)
    ).

%% A party's frame as 16-bit little-endian PCM, through the G.711 decode
%% (the tap's own path, chappe_mix_fmt:pcm/3, runs in tick_run/0).
party() ->
    chappe_mix_g711:pcm(
        law(), rand:bytes(lists:nth(rand:uniform(3), [80, 160, 200]))
    ).

%% The interarrival jitter of a source (RFC 3550 A.8) as the receiver
%% report gives it, from packets with a seeded spread of arrival times.
jitter(K) ->
    T0 = 1000000000,
    Us = fun(N) -> erlang:convert_time_unit(N, microsecond, native) end,
    S0 = chappe_mix_session:new(16#1000 + K, T0),
    {S, _} = lists:foldl(
        fun(N, {Acc, Arr}) ->
            Arr1 = Arr + 20000 + rand:uniform(8000) - 4000,
            P = #{
                ssrc => 16#A0 + K,
                seq => N,
                ts => N * 160,
                csrcs => [],
                pt => 0,
                marker => false,
                payload => <<>>
            },
            {ok, Acc1, _} = chappe_mix_session:rtp_in(
                Acc, P, {{127, 0, 0, 1}, 9}, T0 + Us(Arr1)
            ),
            {Acc1, Arr1}
        end,
        {S0, 0},
        lists:seq(1, 200)
    ),
    {Pkt, _} = chappe_mix_session:report(
        S, <<"golden">>, fun(_) -> [] end, [], 5000000
    ),
    {ok, [#{type := rr, blocks := Blocks} | _]} = chappe_mix_rtcp:parse(Pkt),
    Blocks.

%% ---- the tick ----

%% Nine legs of an 8 kHz room, of both laws and every direction, one kept
%% from hearing another, one from hearing two, one carrying injected
%% media, each with a party tap, and a room tap. Over 300 ticks each leg's
%% far end sends 10 to 30 ms packets, a few lost, a few of another payload
%% type, loud and quiet in turns; chappe_mix_leg:take/3 takes them (latch,
%% payload type, jitter buffer), chappe_mix_room:mix runs the tick (pop,
%% sum, N-1 encode with the gain carried, CSRC lists, talker events, the
%% timestamp over skipped ticks) and chappe_mix_tap hands out the PCM.
%% Returned: each tick's talker events, frames in the sum and tap frames,
%% and every packet each far end received.
tick_run() ->
    tick_run(lossy).

%% Feed: lossy (see feed/5); clean, every leg sending 20 ms on every
%% tick from its start on; pauses, the same with talk spurts and pauses
%% of every kind between them (see spurts/3), and quiet, with quiet
%% pauses only, in the 8 kHz room; pauses16 and quiet16 the same in a
%% 16 kHz room, every leg on L16.
tick_run(Feed) ->
    rand:seed(exsss, {2026, 11, 25}),
    Rate = rate(Feed),
    F = Rate div 50,
    Dirs = [
        sendrecv,
        sendrecv,
        sendrecv,
        sendonly,
        recvonly,
        sendrecv,
        sendrecv,
        inactive,
        sendrecv
    ],
    Ids = lists:seq(1, length(Dirs)),
    Rx = #{I => rx() || I <- Ids},
    Laws = #{I => codec(Rate) || I <- Ids},
    Legs0 =
        #{
            I => leg(
                I, maps:get(I, Laws), lists:nth(I, Dirs), maps:get(I, Rx), Feed
            )
         || I <- Ids
        },
    #{2 := L2, 6 := L6} = Legs0,
    Legs = Legs0#{2 := L2#leg{nohear = [3]}, 6 := L6#leg{nohear = [1, 2]}},
    {Taps, Srcs} = lists:foldl(
        fun(Src, {T, Acc}) ->
            {{ok, Id}, T1} = add_tap(Src, T, Legs, Rate),
            {T1, [{Src, Id} | Acc]}
        end,
        {#{}, []},
        [room | Ids]
    ),
    Talk = #{
        threshold => F * math:pow(32768 * math:pow(10, -40 / 20), 2),
        start => 3,
        stop => 15
    },
    Spec = spec(Feed, Ids),
    {Out, _, _} = lists:foldl(
        fun(T, {Acc, Ls, Ts}) ->
            Fed = maps:map(
                fun(I, L) -> feed(Spec, T, I, maps:get(I, Laws), L) end, Ls
            ),
            Missed =
                case rand:uniform(15) of
                    1 -> 1 + rand:uniform(2);
                    _ -> 0
                end,
            {Ls1, Events, Frames, Mixed} = tick(Fed, Missed, Talk, F),
            Ts1 = send_taps(Ts, Frames, Mixed, F),
            Pcm = [{Src, tap_frame(Id)} || {Src, Id} <- lists:reverse(Srcs)],
            {[{Events, Frames, Pcm} | Acc], Ls1, Ts1}
        end,
        {[], Legs, Taps},
        lists:seq(1, 300)
    ),
    Got = [drain(maps:get(I, Rx), []) || I <- Ids],
    [chappe_mix_leg:close(L) || L <- maps:values(Legs)],
    [gen_udp:close(S) || S <- maps:values(Rx)],
    {lists:reverse(Out), Got}.

%% The three calls the 16 kHz room changed. On 374b478 they were
%% chappe_mix_room:mix/3, chappe_mix_tap:send_all/3 and
%% chappe_mix_tap:call/4, the frame being 160 samples: GOLDEN_TICK is
%% this run with those.
tick(Legs, Missed, Talk, Frame) ->
    chappe_mix_room:mix(Legs, Missed, Talk, Frame).

send_taps(Taps, Frames, Mixed, Frame) ->
    chappe_mix_tap:send_all(Taps, Frames, Mixed, Frame).

add_tap(Src, Taps, Legs, Rate) ->
    chappe_mix_tap:call(
        {add, Src, self(), 1000, undefined}, Taps, Legs, undefined, Rate
    ).

rate(pauses16) -> 16000;
rate(quiet16) -> 16000;
rate(_Feed) -> 8000.

codec(8000) -> law();
codec(16000) -> l16.

%% where leg I's mix goes
rx() ->
    {ok, S} = gen_udp:open(0, [
        binary, {active, false}, {ip, {127, 0, 0, 1}}, {recbuf, 1000000}
    ]),
    S.

leg(I, Codec, Dir, Rx, Feed) ->
    {ok, P} = inet:port(Rx),
    Dfl = #{
        ip => {127, 0, 0, 1},
        law => ulaw,
        rate => rate(Feed),
        depth => 3,
        ssrc => 16#1000 + I
    },
    Opts = #{
        remote => {{127, 0, 0, 1}, P},
        direction => Dir,
        injected => I =:= 7
    },
    {ok, L} = chappe_mix_leg:open(I, leg_opts(Feed, Codec, Opts), Dfl),
    L.

%% the pauses runs negotiate telephone-event on 101; a 16 kHz leg has no
%% law
leg_opts(Feed, l16, Opts) when Feed =:= pauses16; Feed =:= quiet16 ->
    Opts#{dtmf_pt => 101};
leg_opts(Feed, Law, Opts) when Feed =:= pauses; Feed =:= quiet ->
    Opts#{law => Law, dtmf_pt => 101};
leg_opts(_Feed, Law, Opts) ->
    Opts#{law => Law}.

%% What each tick of a run feeds: the leg's packets of the pauses runs
%% are drawn here, once, after the legs.
spec(lossy, _Ids) ->
    lossy;
spec(clean, _Ids) ->
    clean;
spec(Feed, Ids) ->
    Kinds = kinds(Feed),
    {pauses, #{I => list_to_tuple(spurts(I, 300, Kinds)) || I <- Ids}}.

%% the pauses a run's senders make
kinds(quiet) -> [quiet];
kinds(quiet16) -> [quiet];
kinds(_Pauses) -> [quiet, cn, event].

%% Leg I's packets, one action a tick over N ticks from tick I on: talk
%% spurts of 15 to 40 ticks, each followed by a pause of 3 to 15 ticks of
%% one of Kinds: the sender goes quiet (silence suppression, RFC 3551
%% 4.1), sends one comfort noise packet first, or sends RFC 4733 events in
%% place of audio, as a phone does. Sequence numbers run on through every
%% pause; the first audio packet after a quiet or comfort noise pause has
%% the marker bit, as RFC 3551 4.1 asks.
spurts(I, N, Kinds) ->
    Before = lists:duplicate(I - 1, none),
    lists:sublist(Before ++ spurts(N, 1, false, Kinds, []), N).

spurts(N, _Seq, _Marker, _Kinds, Acc) when length(Acc) >= N ->
    lists:reverse(Acc);
spurts(N, Seq0, Marker, Kinds, Acc0) ->
    Talk = 14 + rand:uniform(26),
    Audio = [
        {audio, Seq0, Marker}
        | [{audio, S, false} || S <- lists:seq(Seq0 + 1, Seq0 + Talk - 1)]
    ],
    Seq1 = Seq0 + Talk,
    Gap = 2 + rand:uniform(13),
    case lists:nth(rand:uniform(length(Kinds)), Kinds) of
        quiet ->
            Pause = lists:duplicate(Gap, none),
            Acc = lists:reverse(Audio ++ Pause) ++ Acc0,
            spurts(N, Seq1, true, Kinds, Acc);
        cn ->
            Pause = [{cn, Seq1} | lists:duplicate(Gap - 1, none)],
            Acc = lists:reverse(Audio ++ Pause) ++ Acc0,
            spurts(N, Seq1 + 1, true, Kinds, Acc);
        event ->
            Pause = [{event, S} || S <- lists:seq(Seq1, Seq1 + Gap - 1)],
            Acc = lists:reverse(Audio ++ Pause) ++ Acc0,
            spurts(N, Seq1 + Gap, false, Kinds, Acc)
    end.

%% What leg I's far end sends at tick T: nothing one time in ten, comfort
%% noise one time in thirty, else 10 to 30 ms of its law, loud for 20
%% ticks then quiet for 20 (the talker events), out of turn with the
%% legs of the other parity.
feed(lossy, T, I, Law, L) ->
    case rand:uniform(30) of
        N when N =< 3 ->
            L;
        4 ->
            take(13, T, I, <<0>>, L);
        _ ->
            Dur = lists:nth(rand:uniform(4), [80, 160, 160, 240]),
            take(static_pt(Law), T, I, talk(T, I, Law, Dur), L)
    end;
%% leg I starts at tick I, then sends a 20 ms frame on every tick
feed(clean, T, I, _Law, L) when T < I ->
    L;
feed(clean, T, I, Law, L) ->
    take(static_pt(Law), T, I, talk(T, I, Law, 160), L);
feed({pauses, Sched}, T, I, Codec, L) ->
    act(element(T, maps:get(I, Sched)), T, I, Codec, L).

%% One tick of a pauses run: 20 ms of audio on the tick's timestamp,
%% comfort noise, an event (digit 1, its start), or nothing.
act(none, _T, _I, _Codec, L) ->
    L;
act({audio, Seq, Marker}, T, I, Codec, L) ->
    F = chappe_mix_fmt:frame(rate_of(Codec)),
    take(static_pt(Codec), Seq, T * F, Marker, I, talk(T, I, Codec, F), L);
act({cn, Seq}, T, I, Codec, L) ->
    F = chappe_mix_fmt:frame(rate_of(Codec)),
    take(13, Seq, T * F, false, I, <<40>>, L);
act({event, Seq}, T, I, Codec, L) ->
    F = chappe_mix_fmt:frame(rate_of(Codec)),
    take(101, Seq, T * F, false, I, <<1, 10, 0, 160>>, L).

rate_of(l16) -> 16000;
rate_of(_Law) -> 8000.

talk(T, I, Codec, Dur) ->
    W = chappe_mix_fmt:width(Codec),
    case (T div 20) rem 2 =:= I rem 2 of
        true -> rand:bytes(Dur * W);
        false -> binary:copy(<<(silence(Codec))>>, Dur * W)
    end.

take(Pt, Seq, Ts, Marker, I, Payload, L) ->
    Pkt = #{
        pt => Pt,
        ssrc => 16#A0 + I,
        seq => Seq band 16#FFFF,
        ts => Ts,
        csrcs => [],
        marker => Marker,
        payload => Payload
    },
    chappe_mix_leg:take(Pkt, {{127, 0, 0, 1}, 5000 + I}, L).

take(Pt, T, I, Payload, L) ->
    Pkt = #{
        pt => Pt,
        ssrc => 16#A0 + I,
        seq => T,
        ts => T * 160,
        csrcs => [],
        marker => false,
        payload => Payload
    },
    chappe_mix_leg:take(Pkt, {{127, 0, 0, 1}, 5000 + I}, L).

silence(ulaw) -> 16#FF;
silence(alaw) -> 16#D5;
silence(l16) -> 0.

static_pt(ulaw) -> 0;
static_pt(alaw) -> 8;
static_pt(l16) -> 96.

tap_frame(Id) ->
    receive
        {chappe_mix, _, {tap, Id, Pcm}} -> Pcm
    after 0 -> none
    end.

drain(S, Acc) ->
    case gen_udp:recv(S, 0, 200) of
        {ok, {_, _, Pkt}} -> drain(S, [Pkt | Acc]);
        {error, timeout} -> lists:reverse(Acc)
    end.
