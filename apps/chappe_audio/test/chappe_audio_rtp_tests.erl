%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_rtp:remote/2: the receiver learns a moved sender again and
%% drops its old source for a grace window only. The rtpmap option: L16
%% at the rtpmap's rate, network order to little endian, its format told
%% to the sink before its audio.
-module(chappe_audio_rtp_tests).

-include_lib("eunit/include/eunit.hrl").

%% the store seam, for store_one_rate
-export([open/2, write/2, close/2]).

-define(LO, {127, 0, 0, 1}).

l16_test_() ->
    {timeout, 30, [
        fun l16_16000/0,
        fun l16_8000/0,
        fun l16_odd_payload_dropped/0,
        fun rtpmap_replaces_g711/0,
        fun rtpmap_change/0,
        fun g711_tells_no_format/0,
        fun bad_rtpmap/0,
        fun store_one_rate/0
    ]}.

%% L16/16000 on a dynamic payload type: the format first, then the
%% samples in little endian
l16_16000() ->
    with_map(#{96 => {l16, 16000}}, fun(R, Port, A) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 1, be([1, -2, 300, -32768]))),
        ?assertEqual({format, #{rate => 16000, channels => 1}}, next(R)),
        ?assertEqual({audio, le([1, -2, 300, -32768])}, next(R)),
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 2, be([7]))),
        %% the format is told once
        ?assertEqual({audio, le([7])}, next(R))
    end).

l16_8000() ->
    with_map(#{97 => {l16, 8000}}, fun(R, Port, A) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(97, 1, be([-1, 2]))),
        ?assertEqual({format, #{rate => 8000, channels => 1}}, next(R)),
        ?assertEqual({audio, le([-1, 2])}, next(R))
    end).

%% half a sample is no L16 payload: the packet is dropped, uncounted
l16_odd_payload_dropped() ->
    with_map(#{96 => {l16, 16000}}, fun(R, Port, A) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 1, <<1, 2, 3>>)),
        none = next(R, 300),
        ?assertMatch(#{packets := 0}, chappe_audio_rtp:stats(R)),
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 2, be([5]))),
        ?assertEqual({format, #{rate => 16000, channels => 1}}, next(R)),
        ?assertEqual({audio, le([5])}, next(R))
    end).

%% the receiver decodes the payload types of its rtpmap only
rtpmap_replaces_g711() ->
    with_map(#{96 => {l16, 16000}}, fun(R, Port, A) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(0, 1, <<16#FF>>)),
        none = next(R, 300),
        ok = gen_udp:send(A, ?LO, Port, rtp(97, 2, be([5]))),
        none = next(R, 300)
    end).

%% rtpmap/2: another payload type at the same rate goes on with no new
%% format; another rate tells its format before its audio
rtpmap_change() ->
    with_map(#{96 => {l16, 16000}}, fun(R, Port, A) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 1, be([1]))),
        {format, #{rate := 16000}} = next(R),
        {audio, _} = next(R),
        ok = chappe_audio_rtp:rtpmap(R, #{98 => {l16, 16000}}),
        ok = gen_udp:send(A, ?LO, Port, rtp(96, 2, be([2]))),
        none = next(R, 300),
        ok = gen_udp:send(A, ?LO, Port, rtp(98, 3, be([3]))),
        ?assertEqual({audio, le([3])}, next(R)),
        ok = chappe_audio_rtp:rtpmap(R, #{0 => pcmu}),
        ok = gen_udp:send(A, ?LO, Port, rtp(0, 4, <<16#FF>>)),
        ?assertEqual({format, #{rate => 8000, channels => 1}}, next(R)),
        ?assertEqual({audio, <<0:16>>}, next(R)),
        ?assertEqual(
            {error, {bad_option, rtpmap}},
            chappe_audio_rtp:rtpmap(R, #{96 => {l16, 0}})
        )
    end).

%% a receiver started without an rtpmap takes G.711 as it always did,
%% with no format message; given one later, it tells the format before
%% its next audio, at the same rate too
g711_tells_no_format() ->
    with(fun(R, Port, A, _B) ->
        ok = gen_udp:send(A, ?LO, Port, rtp(8, 1, <<16#D5>>)),
        ?assertMatch({audio, <<_:16>>}, next(R)),
        ok = chappe_audio_rtp:rtpmap(R, #{97 => {l16, 8000}}),
        ok = gen_udp:send(A, ?LO, Port, rtp(97, 2, be([4]))),
        ?assertEqual({format, #{rate => 8000, channels => 1}}, next(R)),
        ?assertEqual({audio, le([4])}, next(R))
    end).

bad_rtpmap() ->
    [
        ?assertEqual(
            {error, {bad_option, rtpmap}},
            gen_server:start(chappe_audio_rtp, args(Map), [])
        )
     || Map <- [
            #{96 => {l16, 0}},
            #{128 => pcmu},
            #{96 => g722},
            #{96 => {l16, 16000, 2}},
            not_a_map
        ]
    ].

%% a store recording has one rate: a map of two rates is refused for it,
%% at the start and later, and so is a map of another rate than the one
%% it was opened with
store_one_rate() ->
    Store = fun(Map) ->
        gen_server:start(
            chappe_audio_rtp,
            (args(Map))#{sink => {store, ?MODULE, self()}},
            []
        )
    end,
    ?assertEqual(
        {error, {bad_option, rtpmap}},
        Store(#{0 => pcmu, 96 => {l16, 16000}})
    ),
    {ok, R} = Store(#{96 => {l16, 16000}, 97 => {l16, 16000}}),
    try
        ?assertEqual(
            {error, {bad_option, rtpmap}},
            chappe_audio_rtp:rtpmap(R, #{0 => pcmu, 98 => {l16, 16000}})
        ),
        ?assertEqual(
            {error, {bad_option, rtpmap}},
            chappe_audio_rtp:rtpmap(R, #{0 => pcmu})
        ),
        ?assertEqual(ok, chappe_audio_rtp:rtpmap(R, #{98 => {l16, 16000}}))
    after
        _ = chappe_audio_rtp:stop(R)
    end,
    %% a process takes either
    {ok, P} = gen_server:start(
        chappe_audio_rtp, args(#{0 => pcmu, 96 => {l16, 16000}}), []
    ),
    _ = chappe_audio_rtp:stop(P).

open(Owner, _Opts) -> {ok, Owner}.

write(Owner, Pcm) ->
    Owner ! {stored, Pcm},
    ok.

close(_Owner, _Extra) -> {ok, <<"rec">>}.

with_map(Map, Fun) ->
    {ok, R} = chappe_audio_rtp:start_link((args(Map))#{remote => undefined}),
    {ok, A} = gen_udp:open(0, [binary, {ip, ?LO}]),
    try
        Fun(R, chappe_audio_rtp:port(R), A)
    after
        unlink(R),
        _ = chappe_audio_rtp:stop(R),
        gen_udp:close(A)
    end.

args(Map) ->
    #{
        owner => self(),
        ip => ?LO,
        label => <<"1">>,
        sink => {pid, self()},
        rtpmap => Map
    }.

next(R) ->
    case next(R, 2000) of
        none -> error(nothing_heard);
        Msg -> Msg
    end.

next(R, T) ->
    receive
        {chappe_audio_rtp, R, Msg} -> Msg
    after T -> none
    end.

be(Samples) -> <<<<S:16/big-signed>> || S <- Samples>>.

le(Samples) -> <<<<S:16/little-signed>> || S <- Samples>>.

rtp(PT, Seq, Payload) ->
    <<2:2, 0:1, 0:1, 0:4, 0:1, PT:7, Seq:16, (Seq * 160):32, 16#1234:32,
        Payload/binary>>.

remote_test_() ->
    {timeout, 30, [
        fun moves_to_new_source/0,
        fun old_source_back_after_grace/0,
        fun second_move_keeps_old_blocked/0
    ]}.

%% after a move the old source is dropped, the first one at the new
%% address is taken, and it stays latched
moves_to_new_source() ->
    with(fun(R, Port, A, B) ->
        heard(R, A, Port, 1),
        ok = chappe_audio_rtp:remote(R, {?LO, lport(B)}),
        dropped(R, A, Port, 2),
        heard(R, B, Port, 3),
        dropped(R, A, Port, 4)
    end).

%% a sender that keeps sending from where it was, its SDP port alone
%% changed, is taken again once the grace window is over
old_source_back_after_grace() ->
    with(fun(R, Port, A, _B) ->
        heard(R, A, Port, 1),
        ok = chappe_audio_rtp:remote(R, {?LO, 30010}),
        dropped(R, A, Port, 2),
        timer:sleep(1200),
        heard(R, A, Port, 3)
    end).

%% two moves before any source latches keep the first source blocked
second_move_keeps_old_blocked() ->
    with(fun(R, Port, A, _B) ->
        heard(R, A, Port, 1),
        ok = chappe_audio_rtp:remote(R, {?LO, 30010}),
        ok = chappe_audio_rtp:remote(R, {?LO, 30020}),
        dropped(R, A, Port, 2)
    end).

with(Fun) ->
    {ok, R} = chappe_audio_rtp:start_link(#{
        owner => self(),
        ip => ?LO,
        label => <<"1">>,
        sink => {pid, self()},
        remote => {?LO, 30000}
    }),
    {ok, A} = gen_udp:open(0, [binary, {ip, ?LO}]),
    {ok, B} = gen_udp:open(0, [binary, {ip, ?LO}]),
    try
        Fun(R, chappe_audio_rtp:port(R), A, B)
    after
        unlink(R),
        _ = chappe_audio_rtp:stop(R),
        gen_udp:close(A),
        gen_udp:close(B)
    end.

lport(Sock) ->
    {ok, P} = inet:port(Sock),
    P.

heard(R, Sock, Port, Seq) ->
    ok = gen_udp:send(Sock, ?LO, Port, rtp(Seq)),
    receive
        {chappe_audio_rtp, R, {audio, _}} -> ok
    after 2000 -> error({not_heard, Seq})
    end.

dropped(R, Sock, Port, Seq) ->
    ok = gen_udp:send(Sock, ?LO, Port, rtp(Seq)),
    receive
        {chappe_audio_rtp, R, {audio, _}} -> error({heard, Seq})
    after 300 -> ok
    end.

rtp(Seq) ->
    <<2:2, 0:1, 0:1, 0:4, 0:1, 0:7, Seq:16, (Seq * 160):32, 16#1234:32,
        0:1280>>.
