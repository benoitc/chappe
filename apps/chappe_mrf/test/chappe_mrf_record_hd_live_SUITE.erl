%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% HD recording and media forks against the real lab (make
%% interop-mrf): pjsua phones (apps/chappe_sip/interop/pjsua/hd.sh) on
%% anchored B2BUA calls, on the IVR (connect_caller/3) and in native
%% rooms, recorded through SIPREC to chappe's own recording server
%% (chappe_sip_siprec_srs) in this node, which writes each stream to the
%% recording store; tapped in rtpengine into chappe_audio_rtp receivers;
%% recorded and forked by FreeSWITCH.
%%
%% Each party plays the 16 kHz band probe (its narrow band tones at 8
%% kHz) and a pilot tone of its own, its marker: a stream shows whose
%% audio it holds by its markers, and a 16 kHz stream keeps the band by
%% band_shape (chappe_mix_test_tone). The recording server's store times
%% each write (open/2, write/2 and close/2 here wrap chappe_audio_store),
%% so a stream's audio maps to the clock across a move: in order, and with
%% no gap over 200 ms. Each case ends with rtpengine and FreeSWITCH as it
%% found them and every store recording closed. The setup is
%% chappe_mrf_live_SUITE's, the phones and the calls those of
%% chappe_mrf_hd_live_SUITE, chappe_mrf_call_hd_live_SUITE and
%% chappe_mrf_pin_live_SUITE.
%% Skipped unless MRF=1 (apps/chappe_mrf/test/e2e.sh) and docker runs.
%% MRF_AUDIO_PORT (17085) is the chappe_audio listener the forks reach.
-module(chappe_mrf_record_hd_live_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([siprec_hd_call/1, siprec_opus_call/1, siprec_pcmu_call/1]).
-export([siprec_narrowband_srs/1, siprec_across_move/1]).
-export([siprec_hd_room/1, siprec_8k_room/1]).
-export([tap_wideband_and_narrowband/1, play_into_hd_call/1]).
-export([fs_record_session_stereo_hd/1, fs_fork_hd/1]).
%% the store the recording server writes to: chappe_audio_store, each
%% write timed for the case
-export([open/2, write/2, close/2]).
%% the phones and the judges of a stream, which
%% chappe_mrf_services_hd_live_SUITE shares; the recording server and
%% the checks of a recording across changes, which
%% chappe_mrf_continuous_live_SUITE shares
-export([phone/5, mark/1, marks/4, mark_level/3, stored_band/2]).
-export([want_rate/2, settled_wav/1, told/1, ivr_endpoint/0, yes/1]).
-export([probe/1, now_ms/0]).
-export([with_srs/2, start_siprec/2, recording/0, one_session/1, streams/1]).
-export([closed/1, silence/3, lost/3, lost/4, lost_ms/4, ok_of/1]).

-define(HD, chappe_mrf_hd_live_SUITE).
-define(PIN, chappe_mrf_pin_live_SUITE).
-define(CALL, chappe_mrf_call_hd_live_SUITE).
-define(RATE, 16000).
%% what the endpoint plays: the probe with the endpoint's marker, and the
%% marker alone
-define(EP_PROMPT, <<"/media/rec-hd-prompt.wav">>).
-define(EP_TONE, <<"/media/rec-hd-tone.wav">>).
%% the 16 kHz probe, played into a call by rtpengine
-define(PROBE, <<"/media/rec-hd-probe.wav">>).
%% the endpoint's marker; a phone's is mark/1's
-define(EP_MARK, 1700).
-define(MARK_AMP, 3000).
%% a marker is heard above PRESENT dBFS, and absent below ABSENT
-define(PRESENT, -35.0).
-define(ABSENT, -45.0).
%% the longest gap a stream may have at a move, in ms
-define(GAP_MS, 200).

all() ->
    [
        siprec_hd_call,
        siprec_opus_call,
        siprec_pcmu_call,
        siprec_narrowband_srs,
        siprec_across_move,
        siprec_hd_room,
        siprec_8k_room,
        tap_wideband_and_narrowband,
        play_into_hd_call,
        fs_record_session_stereo_hd,
        fs_fork_hd
    ].

init_per_suite(Config) ->
    case ?CALL:init_per_suite(Config) of
        {skip, _} = Skip ->
            Skip;
        Config1 ->
            Media = ?config(media, Config1),
            Prompt = add(probe(5), tone(?EP_MARK, 5, ?RATE)),
            _ = ?HD:wav(Media, "rec-hd-prompt.wav", Prompt, ?RATE),
            _ = ?HD:wav(
                Media, "rec-hd-tone.wav", tone(?EP_MARK, 5, ?RATE), ?RATE
            ),
            _ = ?HD:wav(Media, "rec-hd-probe.wav", probe(4), ?RATE),
            ok = loopback_udp(?config(sip_port, Config1)),
            Config1
    end.

%% The recording server is this node, and the recording sessions it
%% sends itself are larger than sofia's default UDP limit (1300 bytes,
%% RFC 3261 18.1.1): they would go over a TCP connection to its own SIP
%% port, which stopping the stack closes from that port's side, leaving
%% it in TIME_WAIT (30 s on macOS, 60 s on Linux). sofia listens without
%% SO_REUSEADDR, so the stack of a suite run next in this node could not
%% start there. The stack runs again with a UDP limit that loopback
%% carries whole (macOS takes 9216-byte datagrams), and holds no TCP
%% connection.
loopback_udp(Port) ->
    ok = chappe_sip:stop(),
    chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(Port))/binary>>,
        udp_mtu => 8192
    }).

end_per_suite(Config) ->
    ?CALL:end_per_suite(Config).

%% the store's writes come to the case's process; fs_fork_hd's listener
%% is the case's, stopped when it ends
init_per_testcase(fs_fork_hd = Case, Config) ->
    Port = audio_port(),
    {ok, L} = chappe_audio:listen(#{
        ip => {0, 0, 0, 0},
        port => Port,
        url =>
            <<"ws://host.docker.internal:", (integer_to_binary(Port))/binary>>
    }),
    [{listener, L} | init_per_testcase({watch, Case}, Config)];
init_per_testcase({watch, Case}, Config) ->
    Config1 = ?CALL:init_per_testcase(Case, Config),
    persistent_term:put({?MODULE, watcher}, self()),
    Config1;
init_per_testcase(Case, Config) ->
    init_per_testcase({watch, Case}, Config).

end_per_testcase(Case, Config) ->
    _ = persistent_term:erase({?MODULE, watcher}),
    _ = [chappe_audio:stop_listener(L) || {listener, L} <- Config],
    ?CALL:end_per_testcase(Case, Config).

%% ---- SIPREC of a call ----

%% An anchored G.722 call is recorded to chappe's SRS as two 16 kHz
%% files: the client offers L16 for a wideband party and the server takes
%% it. Stream 1 holds only A's marker, stream 2 only B's, and each keeps
%% the band.
siprec_hd_call(Config) ->
    siprec_call(Config, "G722", #{}, hd).

%% The same for Opus.
siprec_opus_call(Config) ->
    siprec_call(Config, "opus", #{}, hd).

%% A PCMU call is recorded as two 8 kHz files with the right markers, and
%% the client offers no L16 for it.
siprec_pcmu_call(Config) ->
    siprec_call(Config, "PCMU", #{}, nb).

%% A recording server that takes PCMU only (codecs => [pcmu]) records an
%% HD call at 8 kHz, both markers present.
siprec_narrowband_srs(Config) ->
    siprec_call(Config, "G722", #{codecs => [pcmu]}, nb_srs).

%% A calls B through the B2B with both phones on Codec, recorded once the
%% call is up until A hangs up; Want: hd (two 16 kHz streams, L16 offered
%% and answered), nb (a PCMU call: 8 kHz, no L16 offered) or nb_srs (an HD
%% call to a G.711-only server: 8 kHz).
siprec_call(Config, Codec, SrsExtra, Want) ->
    Rate =
        case Codec of
            "PCMU" -> 8000;
            _ -> ?RATE
        end,
    A = phone(Config, a, Codec, Rate),
    B = phone(Config, b, Codec, Rate),
    R = ?CALL:run(
        Config,
        ?CALL:two(A, B),
        with_srs(?CALL:b2b(?CALL:anchor()), SrsExtra),
        fun(B2b) -> recorded(Config, B2b, 7000) end
    ),
    #{during := #{info := Info, started := Started}} = R,
    Rs = recording(),
    Stored = maps:get(rate, stream_want(Want)),
    Checks =
        [{started, ok_of(Started)}, {one_session, one_session(Rs)}] ++
            offer_checks(Rs, Want) ++
            codec_checks(Info, Codec, Want) ++
            streams_checks(Rs, Want, [{<<"1">>, a}, {<<"2">>, b}], Stored) ++
            [{store_closed, closed(Rs)}],
    ?CALL:check(Checks).

%% what each Want records at, and how its streams are judged
stream_want(hd) -> #{rate => ?RATE, by => wide};
stream_want(nb) -> #{rate => 8000, by => narrow};
stream_want(nb_srs) -> #{rate => 8000, by => narrow}.

%% the offer of the recording client and the server's answer: L16 at
%% 16 kHz offered for an HD party and answered by chappe's server, not
%% offered for a PCMU one, not answered by a G.711-only server
offer_checks(#{offer := Offer, answer := Answer}, hd) ->
    [
        {l16_offered, yes(?HD:has(Offer, <<"L16/16000">>))},
        {l16_answered, yes(?HD:has(Answer, <<"L16/16000">>))}
    ];
offer_checks(#{offer := Offer}, nb) ->
    [{no_l16_offered, yes(not ?HD:has(Offer, <<"L16">>))}];
offer_checks(#{offer := Offer, answer := Answer}, nb_srs) ->
    [
        {l16_offered, yes(?HD:has(Offer, <<"L16/16000">>))},
        {no_l16_answered, yes(not ?HD:has(Answer, <<"L16">>))}
    ];
offer_checks(Rs, _Want) ->
    [{offer, {error, Rs}}].

%% chappe_sip_b2b:info/1 says the codec each leg of an HD call was
%% answered with, which the client's offer goes by
codec_checks(Info, Codec, hd) ->
    Want = list_to_binary(string:uppercase(Codec)),
    [{{codec, Leg}, first_codec(Info, Leg, Want)} || Leg <- [a, b]];
codec_checks(_Info, _Codec, _Want) ->
    [].

%% The recording, from the call's start: the SIPREC session to sip:srs@
%% of this node, Ms long. Returns what it did, for the case's checks, and
%% the call's info as the recording started, while both legs are up.
recorded(Config, B2b, Ms) ->
    Started = start_siprec(Config, B2b),
    Info = chappe_sip_b2b:info(B2b),
    timer:sleep(Ms),
    #{started => Started, info => Info}.

start_siprec(Config, B2b) ->
    case chappe_sip_siprec:start(B2b, srs_uri(Config, <<"srs">>), #{}) of
        {ok, Rec} -> {siprec_event(Rec, started, 15000), Rec};
        Err -> {Err, undefined}
    end.

%% ---- SIPREC across a move ----

%% A G.722 caller is recorded while it is on an IVR endpoint playing
%% marker 1 (the endpoint's), then moved into a native 16 kHz room, where
%% an HD member plays marker 2 (b's). It stays one RS with one file per
%% stream. Stream 1 holds the caller's probe from start to end, wideband,
%% with no gap over 200 ms at the move; stream 2 holds marker 1, then
%% marker 2, each once and wideband. The metadata of the re-INVITE says
%% the endpoint left and the room came.
siprec_across_move(Config) ->
    {ok, Conf} = chappe_mrf:conference(<<"rec-hd-move">>, #{
        rate => 16000, anchor_params => #{b => ?CALL:host()}
    }),
    Test = self(),
    Room = fun(Req, Res) ->
        case binary:match(chappe_sip_req:uri(Req), <<"sip:ivr@">>) of
            nomatch ->
                Test !
                    {joined, chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})};
            _ ->
                ?CALL:in_ivr(Test, Req, Res, told(Test))
        end
    end,
    R = ?CALL:run(
        Config,
        [
            {b, phone(Config, b, "G722", ?RATE, #{dur => 30}), <<"room">>},
            {a, phone(Config, a, "G722", ?RATE, #{dur => 24}), <<"ivr">>}
        ],
        with_srs(Room, #{}),
        fun(B2b) -> move_recorded(Config, Conf, B2b) end
    ),
    ok = chappe_mrf_conf:stop(Conf),
    #{during := During} = R,
    #{move := TMove, joined := Joined, updated := Updated} = During,
    Before = parties(maps:get(before, During)),
    After = parties(maps:get(info, During)),
    ct:log("the move: ~p", [maps:without([info, before], During)]),
    Rs = recording(),
    Meta = metadata_change(Before, After),
    Checks =
        [
            {started, ok_of(maps:get(started, During))},
            {played, maps:get(played, During)},
            {moved, ok_of(Joined)},
            {updated, ok_of(Updated)},
            {one_session, one_session(Rs)},
            {participant_change, Meta},
            {{codec, b}, first_codec(maps:get(info, During), b, <<"L16">>)}
        ] ++
            case streams(Rs) of
                [S1, S2] ->
                    caller_checks(S1, TMove) ++ callee_checks(S2, TMove);
                Ss ->
                    [{streams, {error, Ss}}]
            end ++
            [{store_closed, closed(Rs)}],
    ?CALL:check(Checks).

%% In the case's process, once the call is on the IVR and b in the room:
%% the recording starts, the endpoint plays marker 1, and the call moves
%% into the room for 6 s.
move_recorded(Config, Conf, B2b) ->
    Ep = ivr_endpoint(),
    Member = ?CALL:joined(),
    {_, Rec} = Started = start_siprec(Config, B2b),
    Before = chappe_sip_b2b:info(B2b),
    Played = chappe_mrf:play(Ep, ?EP_PROMPT),
    timer:sleep(500),
    TMove = now_ms(),
    Joined = chappe_mrf_conf:join(Conf, B2b, #{}),
    Moved = now_ms() - TMove,
    Updated = siprec_event(Rec, updated, 15000),
    timer:sleep(6000),
    #{
        member => Member,
        started => Started,
        played => Played,
        move => TMove,
        moved_ms => Moved,
        joined => Joined,
        updated => Updated,
        before => Before,
        info => chappe_sip_b2b:info(B2b)
    }.

%% Stream 1: the caller's own audio, its marker alone, wideband before and
%% after the move, never silent for more than ?GAP_MS, none of its audio
%% lost at the move.
caller_checks(#{rate := Rate, samples := S, writes := W}, TMove) ->
    [
        {{s1, rate}, want_rate(Rate, ?RATE)},
        {
            {s1, band_before},
            wideband(Rate, between(S, W, TMove - 3000, TMove - 500))
        },
        {
            {s1, band_after},
            wideband(Rate, between(S, W, TMove + 2000, TMove + 5000))
        },
        {{s1, marks}, marks(S, Rate, [mark(a)], [mark(b), ?EP_MARK])},
        {{s1, silence}, silence(S, Rate, mark(a))},
        {{s1, lost_at_move}, lost(W, Rate, TMove)}
    ];
caller_checks(S, _TMove) ->
    [{s1, {error, S}}].

%% Stream 2: the far party, the endpoint (marker 1) and then the room
%% (marker 2), each once, in that order in the file and on the clock, each
%% wideband.
callee_checks(#{rate := Rate, samples := S, writes := W}, TMove) ->
    Ep = ?PIN:segments(S, Rate, ?EP_MARK),
    Room = ?PIN:segments(S, Rate, mark(b)),
    ct:log(
        "stream 2: marker 1 at ~p, marker 2 at ~p (ms of the file); on the "
        "clock from the move: ~p, ~p",
        [Ep, Room, clock(W, Rate, Ep, TMove), clock(W, Rate, Room, TMove)]
    ),
    [
        {{s2, rate}, want_rate(Rate, ?RATE)},
        {
            {s2, audio_after_move},
            yes(lists:any(fun({At, _}) -> At > TMove + 1000 end, W))
        },
        {{s2, not_the_caller}, marks(S, Rate, [], [mark(a)])},
        {{s2, marker_1_once}, once(Ep)},
        {{s2, marker_2_once}, once(Room)},
        {{s2, order}, order(Ep, Room, W, Rate, TMove)},
        {{s2, band_1}, band_in(S, Rate, Ep)},
        {{s2, band_2}, band_in(S, Rate, Room)}
    ];
callee_checks(S, _TMove) ->
    [{s2, {error, S}}].

once([_]) -> ok;
once(Segs) -> {error, {segments, Segs}}.

%% marker 1 ends before marker 2 starts, in the file and on the clock;
%% marker 2 starts after the move did. A segment starts with the first
%% 200 ms window of ?PIN:segments/3 that holds its marker, and the
%% windows lie on a fixed grid of the file, not on the marker: the room's
%% audio may start anywhere in its first window, so marker 2's segment
%% may start up to a window before the move.
order([{_, End1}], [{Start2, _}], W, Rate, TMove) ->
    T1 = time_at(W, End1 * Rate div 1000),
    T2 = time_at(W, Start2 * Rate div 1000),
    case End1 =< Start2 andalso T1 =< T2 andalso T2 + 200 >= TMove of
        true -> ok;
        false -> {error, {order, End1, Start2, T1 - TMove, T2 - TMove}}
    end;
order(Ep, Room, _W, _Rate, _TMove) ->
    {error, {segments, Ep, Room}}.

%% the clock of each segment, in ms from the move
clock(W, Rate, Segs, TMove) ->
    [
        {
            sub(time_at(W, F * Rate div 1000), TMove),
            sub(time_at(W, T * Rate div 1000), TMove)
        }
     || {F, T} <- Segs
    ].

sub(undefined, _) -> undefined;
sub(A, B) -> A - B.

%% The participant change in the metadata of a re-INVITE: the one
%% participant disassociated from its stream is leg B before the move
%% (the endpoint), and stream 2's sender now is leg B after it (the room),
%% each named by its address of record. Before and After are
%% chappe_sip_b2b:info/1's parties.
metadata_change(Parties0, Parties1) ->
    Before = maps:get(b, Parties0, undefined),
    After = maps:get(b, Parties1, undefined),
    receive
        {chappe_sip_siprec_srs, _D, {metadata, Doc}} ->
            Aor = participant_aors(Doc),
            Gone = [
                Aor(P)
             || #{participant_id := P, disassociate_time := _} <- maps:get(
                    participant_stream_assocs, Doc, []
                )
            ],
            Now = [
                Aor(P)
             || #{label := <<"2">>, participants := Ps} <-
                    chappe_sip_siprec_meta:senders(Doc),
                #{id := P} <- Ps
            ],
            case {Gone, Now} =:= {[uri_of(Before)], [uri_of(After)]} of
                true -> ok;
                false -> {error, {participants, Gone, Now, Before, After}}
            end
    after 0 -> {error, no_metadata_update}
    end.

%% the parties of chappe_sip_b2b:info/1, none for a call gone
parties(#{parties := P}) -> P;
parties(_Info) -> #{}.

%% a participant's address of record, by its id
participant_aors(Doc) ->
    Aors = maps:from_list([
        {Id, A}
     || #{id := Id, names := [#{aor := A} | _]} <- maps:get(
            participants, Doc, []
        )
    ]),
    fun(Id) -> maps:get(Id, Aors, undefined) end.

uri_of(undefined) ->
    undefined;
uri_of(NameAddr) ->
    case chappe_sip_hdr:name_addr(NameAddr) of
        {ok, #{uri := Uri}} -> Uri;
        _ -> NameAddr
    end.

%% ---- SIPREC of a room ----

%% A native 16 kHz room with two HD members, recorded at 16 kHz: the
%% client offers the room's L16 and chappe's server takes it. A plays
%% first, then b: the mix holds A's marker, then b's, each wideband.
siprec_hd_room(Config) ->
    room_recorded(Config, 16000, "G722", "opus").

%% An 8 kHz room is recorded as today: an 8 kHz file with both members'
%% markers and narrow band.
siprec_8k_room(Config) ->
    room_recorded(Config, 8000, "PCMU", "PCMU").

%% A and B call a native room of Rate (A's codec CodecA, B's CodecB): A
%% plays from 2 s of its call for 8 s, B from 12 s of its own for 8 s, so
%% the mix holds one at a time. The room is recorded to sip:srs-room@ from
%% once both are in until A's sound has long ended and B's too.
room_recorded(Config, Rate, CodecA, CodecB) ->
    Base = ?CALL:left(#{rtpe => 0, fs1 => 0, fs2 => 0}),
    Name = <<"rec-room-", (integer_to_binary(Rate))/binary>>,
    {ok, Conf} = chappe_mrf:conference(Name, #{
        rate => Rate, anchor_params => #{b => ?CALL:host()}
    }),
    Test = self(),
    {Route, RouteOpts} = with_srs(
        fun(Req, Res) ->
            Test ! {joined, chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})}
        end,
        #{}
    ),
    ok = chappe_sip:handle(<<"INVITE">>, Route, RouteOpts),
    PRate = fun
        ("PCMU") -> 8000;
        (_) -> ?RATE
    end,
    Phones = [
        {a, staggered(Config, a, CodecA, PRate(CodecA), 2, #{dur => 26}),
            <<"room">>},
        {b, staggered(Config, b, CodecB, PRate(CodecB), 12, #{dur => 24}),
            <<"room">>}
    ],
    Ps = ?CALL:start(Config, Phones),
    Joins = [?CALL:joined(), ?CALL:joined()],
    Ref = <<Name/binary, "-", (integer_to_binary(now_ms()))/binary>>,
    Recorded = chappe_mrf_conf:record(
        Conf, srs_uri(Config, <<"srs-room">>), #{ref => Ref}
    ),
    timer:sleep(18000),
    StopRec = chappe_mrf_conf:stop_record(Conf),
    [?HD:wait_pjsua(P, 90000) || P <- Ps],
    ok = chappe_mrf_conf:stop(Conf),
    Rs = recording(),
    Left = ?CALL:left(Base),
    ct:log("joins ~p; record ~p, stop ~p; the lab before ~p, after ~p", [
        Joins, Recorded, StopRec, Base, Left
    ]),
    ?assertEqual(Base, Left),
    Checks =
        [
            {joins, yes(lists:all(fun(J) -> ok_of(J) =:= ok end, Joins))},
            {recorded, Recorded},
            {stop_record, StopRec},
            {one_session, one_session(Rs)}
        ] ++
            [
                {l16_answered, yes(?HD:has(answer(Rs), <<"L16/16000">>))}
             || Rate =:= ?RATE
            ] ++
            case streams(Rs) of
                [S] -> mix_checks(S, Rate);
                Ss -> [{streams, {error, Ss}}]
            end ++
            [{store_closed, closed(Rs)}],
    ?CALL:check(Checks).

%% the room's one stream: at the room's rate, A's marker then B's, each
%% with the band of the room
mix_checks(#{rate := Got, samples := S}, Rate) ->
    SegA = ?PIN:segments(S, Got, mark(a)),
    SegB = ?PIN:segments(S, Got, mark(b)),
    ct:log("the mix: A's marker at ~p, B's at ~p (ms)", [SegA, SegB]),
    Band =
        case Rate of
            ?RATE -> fun(Seg) -> band_in(S, Got, Seg) end;
            _ -> fun(Seg) -> narrow_in(S, Got, Seg) end
        end,
    [
        {{mix, rate}, want_rate(Got, Rate)},
        {{mix, a_once}, once(SegA)},
        {{mix, b_once}, once(SegB)},
        {{mix, a_then_b}, before(SegA, SegB)},
        {{mix, band_a}, Band(SegA)},
        {{mix, band_b}, Band(SegB)}
    ];
mix_checks(S, _Rate) ->
    [{mix, {error, S}}].

before([{_, EndA}], [{StartB, _}]) when EndA =< StartB -> ok;
before(A, B) -> {error, {segments, A, B}}.

%% ---- taps ----

%% Two subscriptions on the caller of an anchored G.722 call: one
%% L16/16000 into a chappe_audio_rtp receiver, judged by band_shape, the
%% other the default PCMU, judged by levels. Then replace_b/3 moves leg B
%% to c: the caller's taps keep running, with none of the caller's audio
%% lost at the move and no silence over 200 ms.
tap_wideband_and_narrowband(Config) ->
    R = ?CALL:run(
        Config,
        [
            {b, phone(Config, b, "G722", ?RATE, #{dur => 26}), none},
            {c, phone(Config, c, "G722,PCMU", ?RATE, #{dur => 26}), none},
            {a, phone(Config, a, "G722", ?RATE, #{dur => 20}), <<"b2b">>}
        ],
        ?CALL:b2b(?CALL:anchor()),
        fun(B2b) ->
            #{session := S} = chappe_sip_b2b:info(B2b),
            Wide = tap(S, l16),
            Narrow = tap(S, pcmu),
            timer:sleep(5000),
            TMove = now_ms(),
            Moved = chappe_sip_b2b:replace_b(B2b, ?CALL:uri(c), #{
                anchor_params => #{b => ?CALL:host()}
            }),
            timer:sleep(6000),
            #{
                move => TMove,
                moved => Moved,
                wide => untap(S, Wide),
                narrow => untap(S, Narrow)
            }
        end
    ),
    #{during := #{move := TMove, moved := Moved, wide := W, narrow := N}} = R,
    ?CALL:check(
        [{moved, Moved}] ++
            tap_checks(wide, W, ?RATE, TMove) ++
            tap_checks(narrow, N, 8000, TMove)
    ).

%% Subscribe the caller's media to a receiver of this node: l16 asks
%% rtpengine for L16 at 16 kHz alone, pcmu takes the subscription's
%% default. The receiver hands its audio to a collector, which stamps each
%% frame with the clock.
tap(S, Kind) ->
    case chappe_sip_media:subscribe(S, sub(Kind)) of
        {ok, #{sdp := Offer, to_tag := Tag}} ->
            ct:log("the ~p tap's offer:~n~s", [Kind, Offer]),
            tap(S, Kind, Offer, Tag);
        Err ->
            #{kind => Kind, error => Err}
    end.

tap(S, Kind, Offer, Tag) ->
    Collector = collector(),
    {ok, Rtp} = chappe_audio:rtp_receiver(receiver(Kind, Offer, Collector)),
    {ok, Answer} = chappe_rtpengine_sdp:fork_answer(
        Offer, {index, 0}, #{
            address => ?CALL:media_ip(), port => chappe_audio_rtp:port(Rtp)
        }
    ),
    Answered = chappe_sip_media:subscribe_answer(S, #{
        to_tag => Tag,
        sdp => only(Answer, pt(Kind, Offer)),
        flags => [allow_transcoding]
    }),
    #{
        kind => Kind,
        tag => Tag,
        rtp => Rtp,
        collector => Collector,
        offer => Offer,
        answered => Answered
    }.

sub(l16) ->
    #{
        party => caller,
        holder => self(),
        codec => #{mask => [<<"all">>], transcode => [<<"L16/16000/1">>]}
    };
sub(pcmu) ->
    #{party => caller, holder => self()}.

%% A receiver of the tap's stream (chappe_audio_rtp), on every interface:
%% rtpengine sends from the lab to MRF_MEDIA_IP. An L16 stream is told
%% its payload type and rate, from the offer's rtpmap.
receiver(Kind, Offer, Collector) ->
    Base = #{
        owner => self(),
        ip => {0, 0, 0, 0},
        label => atom_to_binary(Kind),
        sink => {pid, Collector},
        tag => tap
    },
    case {Kind, rtpmap(Offer, <<"L16">>)} of
        {l16, {ok, Pt, Rate}} ->
            Base#{rtpmap => #{Pt => {l16, Rate}}};
        {_, _} ->
            Base
    end.

%% the payload type the receiver of a tap decodes: the offer's L16, or
%% PCMU
pt(l16, Offer) ->
    case rtpmap(Offer, <<"L16">>) of
        {ok, Pt, _Rate} -> Pt;
        error -> 96
    end;
pt(pcmu, _Offer) ->
    0.

%% An answer that takes format Pt alone: the subscription's default offers
%% the party's own codec first, then PCMU, and the receiver decodes PCMU
%% (or L16) only.
only(Sdp, Pt) ->
    P = integer_to_binary(Pt),
    iolist_to_binary([
        [L, <<"\r\n">>]
     || L0 <- binary:split(Sdp, <<"\r\n">>, [global, trim_all]),
        L <- format_line(L0, P)
    ]).

format_line(<<"m=", M/binary>>, P) ->
    [Kind, Port, Proto | _] = binary:split(M, <<" ">>, [global, trim_all]),
    [<<"m=", Kind/binary, " ", Port/binary, " ", Proto/binary, " ", P/binary>>];
format_line(<<"a=rtpmap:", Rest/binary>> = L, P) ->
    with_pt(L, Rest, P);
format_line(<<"a=fmtp:", Rest/binary>> = L, P) ->
    with_pt(L, Rest, P);
format_line(L, _P) ->
    [L].

with_pt(L, Rest, P) ->
    case binary:split(Rest, <<" ">>) of
        [P | _] -> [L];
        _ -> []
    end.

%% the payload type and rate of the offer's first Name format
rtpmap(Sdp, Name) ->
    case
        re:run(
            Sdp,
            <<"a=rtpmap:([0-9]+) ", Name/binary, "/([0-9]+)">>,
            [{capture, all_but_first, binary}]
        )
    of
        {match, [Pt, Rate]} ->
            {ok, binary_to_integer(Pt), binary_to_integer(Rate)};
        nomatch ->
            error
    end.

%% the tap removed and its receiver stopped: what it collected
untap(_S, #{error := _} = T) ->
    T;
untap(S, #{tag := Tag, rtp := Rtp, collector := C} = T) ->
    _ = chappe_sip_media:unsubscribe(S, #{to_tag => Tag}),
    Stats = chappe_audio_rtp:stats(Rtp),
    _ = chappe_audio_rtp:stop(Rtp),
    C ! {frames, self()},
    receive
        {frames, C, Frames, Info} ->
            T#{frames => Frames, info => Info, stats => Stats}
    after 5000 -> T#{frames => [], info => none, stats => Stats}
    end.

%% A sink of a receiver: each frame with the clock it came at, and
%% whatever else the receiver says (its format).
collector() ->
    spawn(fun() -> collect([], []) end).

collect(Frames, Info) ->
    receive
        {tap, _Rtp, {audio, Pcm}} ->
            collect([{now_ms(), Pcm} | Frames], Info);
        {tap, _Rtp, Other} ->
            collect(Frames, [Other | Info]);
        {frames, From} ->
            From ! {frames, self(), lists:reverse(Frames), lists:reverse(Info)}
    after 120000 -> ok
    end.

%% a tap of the caller's audio: at Rate, its marker alone, its band (the
%% whole band at 16 kHz, else the narrow one) before and after the move,
%% no silence over ?GAP_MS, none of its audio lost at the move
tap_checks(Name, #{error := Err}, _Rate, _T) ->
    [{{Name, subscribe}, {error, Err}}];
tap_checks(Name, #{frames := Frames, stats := Stats, info := Info}, Rate, T) ->
    S = [X || {_, Pcm} <- Frames, <<X:16/little-signed>> <= Pcm],
    W = [{At, byte_size(Pcm)} || {At, Pcm} <- Frames],
    ct:log("the ~p tap: ~b frames, ~b samples; receiver ~p; told ~p", [
        Name, length(Frames), length(S), Stats, Info
    ]),
    Band =
        case Rate of
            ?RATE -> fun(X) -> wideband(Rate, X) end;
            _ -> fun(X) -> ?PIN:judge(8000, Rate, X) end
        end,
    [
        {{Name, audio}, yes(S =/= [])},
        {{Name, format}, format_told(Info, Rate)},
        {{Name, band_before}, Band(between(S, W, T - 3000, T - 500))},
        {{Name, band_after}, Band(between(S, W, T + 2000, T + 5000))},
        {{Name, marks}, marks(S, Rate, [mark(a)], [mark(b), mark(c)])},
        {{Name, silence}, silence(S, Rate, mark(a))},
        {{Name, lost_at_move}, lost(W, Rate, T)}
    ].

%% A receiver started with an rtpmap tells its sink the format of the
%% audio it hands it, before the first frame; one with none (G.711 at
%% 8 kHz) need not.
format_told([{format, #{rate := Rate, channels := 1}} | _], Rate) -> ok;
format_told([], 8000) -> ok;
format_told(Info, _Rate) -> {error, {told, Info}}.

%% ---- injection ----

%% chappe_sip_media:play/2 of the 16 kHz probe into an anchored G.722 call
%% is heard wideband by the caller. duck/2 then silences the caller toward
%% B for 3 s, and unduck/2 brings it back: B hears A's marker, then
%% nothing, then A's marker again.
play_into_hd_call(Config) ->
    Dir = ?config(priv_dir, Config),
    Tone = ?HD:wav(Dir, "b-tone.wav", tone(mark(b), 8, ?RATE), ?RATE),
    R = ?CALL:run(
        Config,
        [
            {b, #{codec => "G722", rate => ?RATE, play => Tone, dur => 22},
                none},
            {a, phone(Config, a, "G722", ?RATE, #{dur => 20}), <<"b2b">>}
        ],
        ?CALL:b2b(?CALL:anchor()),
        fun(B2b) ->
            #{session := S} = chappe_sip_b2b:info(B2b),
            timer:sleep(2000),
            Played = chappe_sip_media:play(S, #{file => ?PROBE}),
            timer:sleep(6000),
            T1 = now_ms(),
            Ducked = chappe_sip_media:duck(S, #{party => caller}),
            timer:sleep(3000),
            T2 = now_ms(),
            Unducked = chappe_sip_media:unduck(S, #{party => caller}),
            timer:sleep(3000),
            #{
                played => Played,
                ducked => Ducked,
                unducked => Unducked,
                duck_ms => T2 - T1
            }
        end
    ),
    #{during := #{duck_ms := DuckMs} = During} = R,
    RecA = maps:get(rec, maps:get(a, R)),
    RecB = maps:get(rec, maps:get(b, R)),
    Heard = ?PIN:segments(RecB, ?RATE, mark(a)),
    ct:log("~p; B hears A's marker at ~p (ms)", [During, Heard]),
    ?CALL:check([
        {played, maps:get(played, During)},
        {ducked, maps:get(ducked, During)},
        {unducked, maps:get(unducked, During)},
        {prompt_wideband,
            case ?HD:heard(RecA, ?RATE, 2) of
                [] -> {error, no_prompt};
                Prompt -> wideband(?RATE, Prompt)
            end},
        {duck_gap, ducked(Heard, DuckMs)}
    ]).

%% B heard A twice, the gap between about as long as the duck
ducked([{_, End1}, {Start2, _}], DuckMs) when
    abs(Start2 - End1 - DuckMs) =< 1000
->
    ok;
ducked(Segs, DuckMs) ->
    {error, {segments, Segs, DuckMs}}.

%% ---- FreeSWITCH recordings and forks ----

%% A G.722 caller on an IVR endpoint, recorded with record_session/3 and
%% stereo => true: a 16000 Hz, 2-channel file, the caller's probe on the
%% left (band_shape) and the endpoint's prompt on the right.
fs_record_session_stereo_hd(Config) ->
    Name =
        "rec-hd-rs-" ++ integer_to_list(erlang:unique_integer([positive])) ++
            ".wav",
    File = list_to_binary("/media/" ++ Name),
    R = ?CALL:run(
        Config,
        [{a, phone(Config, a, "G722", ?RATE, #{dur => 16}), <<"ivr">>}],
        ?CALL:ivr(told(self())),
        fun(_B2b) ->
            Ep = ivr_endpoint(),
            Started = chappe_mrf:record_session(Ep, File, #{stereo => true}),
            timer:sleep(1000),
            Played = chappe_mrf:play(Ep, ?EP_TONE),
            timer:sleep(1000),
            Stopped = chappe_mrf:record_session_stop(Ep, File),
            #{started => Started, played => Played, stopped => Stopped}
        end
    ),
    #{during := During} = R,
    {Rate, Ch, Chans} = settled_wav(
        filename:join(?config(media, Config), Name)
    ),
    ct:log("~p; the recording at ~p Hz, ~p channels", [During, Rate, Ch]),
    ?CALL:check(
        [
            {started, maps:get(started, During)},
            {played, maps:get(played, During)},
            {stopped, maps:get(stopped, During)}
        ] ++ stereo_checks(Rate, Ch, Chans)
    ).

%% A 16000 Hz, 2-channel file: the caller on the left (its probe, its
%% marker alone), what the endpoint played on the right (its marker, not
%% the caller's)
stereo_checks(Rate, Ch, Chans) ->
    [
        {rate, want_rate(Rate, ?RATE)},
        {channels,
            case Ch of
                2 -> ok;
                _ -> {error, {channels, Ch}}
            end}
    ] ++
        case Chans of
            [Left, Right] ->
                [
                    {left_band, wideband(Rate, ?HD:window(Left, Rate, 1, 4))},
                    {left_marks, marks(Left, Rate, [mark(a)], [?EP_MARK])},
                    {right_marks, marks(Right, Rate, [?EP_MARK], [mark(a)])}
                ];
            _ ->
                [{left_right, {error, {channels, Ch}}}]
        end.

%% A stereo fork of a G.722 caller on an IVR endpoint into the store
%% (store => default), with chappe_audio's default rate and the fork's
%% own: a 16000 Hz, 2-channel wav, the caller's probe on the left, the
%% endpoint's prompt on the right. The fork belongs to the FreeSWITCH
%% channel: it runs until the caller moves to a phone (bridge/3), and
%% ends within 5 s of the move. A watcher owns the stream and stamps its
%% close with the clock.
fs_fork_hd(Config) ->
    Ref = <<"rec-hd-fork-", (integer_to_binary(now_ms()))/binary>>,
    L = ?config(listener, Config),
    R = ?CALL:run(
        Config,
        [
            {b, phone(Config, b, "G722", ?RATE, #{dur => 22}), none},
            {a, phone(Config, a, "G722", ?RATE, #{dur => 18}), <<"ivr">>}
        ],
        ?CALL:ivr(told(self())),
        fun(B2b) ->
            Ep = ivr_endpoint(),
            {ok, _Stream, Url} = chappe_audio:open(L, #{
                ref => Ref,
                store => default,
                format => #{channels => 2},
                owner => fork_watcher(self())
            }),
            Forked = chappe_mrf:fork_audio_start(Ep, Url, #{mix => stereo}),
            Played = chappe_mrf:play(Ep, ?EP_TONE),
            timer:sleep(1000),
            Early =
                receive
                    {fork_closed, _, Why} -> {error, {closed_before_move, Why}}
                after 0 -> ok
                end,
            TMove = now_ms(),
            Bridged = chappe_mrf:bridge(B2b, ?CALL:uri(b), #{
                anchor_params => #{b => ?CALL:host()}
            }),
            Closed =
                receive
                    {fork_closed, At, Why1} -> {Why1, At - TMove}
                after 15000 -> timeout
                end,
            #{
                forked => Forked,
                played => Played,
                early => Early,
                bridged => Bridged,
                closed => Closed
            }
        end
    ),
    #{during := During} = R,
    [#{path := Path}] = Stored = chappe_mrf_SUITE:stored(Ref, 100),
    {Rate, Ch, Chans} = settled_wav(Path),
    ct:log("~p; stored ~p at ~p Hz, ~p channels", [During, Stored, Rate, Ch]),
    ?CALL:check(
        [
            {forked, maps:get(forked, During)},
            {played, maps:get(played, During)},
            {open_until_the_move, maps:get(early, During)},
            {bridged, maps:get(bridged, During)},
            {ended_with_the_channel,
                case maps:get(closed, During) of
                    {_, Ms} when Ms >= 0, Ms < 5000 -> ok;
                    Other -> {error, Other}
                end}
        ] ++ stereo_checks(Rate, Ch, Chans)
    ).

%% The owner of a fork's stream: its frames dropped, its close told to
%% Test with the clock it came at, {fork_closed, Ms, Why}.
fork_watcher(Test) ->
    spawn(fun() -> fork_watch(Test) end).

fork_watch(Test) ->
    receive
        {chappe_audio, _Stream, {closed, Why}} ->
            Test ! {fork_closed, now_ms(), Why};
        {chappe_audio, _Stream, _Event} ->
            fork_watch(Test)
    after 120000 -> ok
    end.

%% ---- the calls ----

%% What phone Name (a, b or c) of Opts' codec plays: the probe at 16 kHz,
%% its narrow band tones at 8 kHz, with its marker, for the whole call.
phone(Config, Name, Codec, Rate) ->
    phone(Config, Name, Codec, Rate, #{}).

phone(Config, Name, Codec, Rate, Extra) ->
    File = atom_to_list(Name) ++ "-mark.wav",
    Play = ?HD:wav(
        ?config(priv_dir, Config), File, sound(Rate, mark(Name)), Rate
    ),
    maps:merge(#{codec => Codec, rate => Rate, play => Play}, Extra).

%% the same, its sound played from Secs of its call for 8 s, silent
%% before and after
staggered(Config, Name, Codec, Rate, Secs, Extra) ->
    File = atom_to_list(Name) ++ "-staggered.wav",
    Sound = zeros(Secs, Rate) ++ sound(Rate, mark(Name)) ++ zeros(20, Rate),
    Play = ?HD:wav(?config(priv_dir, Config), File, Sound, Rate),
    maps:merge(#{codec => Codec, rate => Rate, play => Play}, Extra).

sound(?RATE, Mark) ->
    add(probe(8), tone(Mark, 8, ?RATE));
sound(8000, Mark) ->
    add(?HD:narrow_tones(8), tone(Mark, 8, 8000)).

mark(a) -> 700;
mark(b) -> 1300;
mark(c) -> 400.

probe(Secs) ->
    chappe_mix_test_tone:band_probe(Secs * 1000).

tone(Freq, Secs, Rate) ->
    chappe_mix_test_tone:tone(Freq, ?MARK_AMP, Secs * Rate, Rate).

add(A, B) ->
    lists:zipwith(fun erlang:'+'/2, A, B).

zeros(Secs, Rate) ->
    lists:duplicate(Secs * Rate, 0).

%% in the IVR's handler, which owns the endpoint: Test is told it
told(Test) ->
    fun(_B2b, Ep) -> Test ! {ivr_endpoint, Ep} end.

ivr_endpoint() ->
    receive
        {ivr_endpoint, Ep} -> Ep
    after 15000 -> ct:fail(no_ivr_endpoint)
    end.

siprec_event(Rec, Ev, Ms) ->
    receive
        {chappe_sip_siprec, Rec, {Ev, Info}} -> {ok, Info};
        {chappe_sip_siprec, Rec, {stopped, Info}} -> {stopped, Info}
    after Ms -> {error, {no, Ev}}
    end.

%% ---- the recording server ----

srs_uri(Config, User) ->
    iolist_to_binary([
        "sip:", User, "@127.0.0.1:", integer_to_list(?config(sip_port, Config))
    ]).

%% The INVITE route of a case: chappe's recording server for sip:srs@
%% (the taps rtpengine sends, to MRF_MEDIA_IP) and sip:srs-room@ (a
%% room's leg, which chappe_mix sends from this host), Handler for every
%% other call. Extra: more serve/3 options (codecs).
with_srs(Handler, Extra) ->
    Test = self(),
    {
        fun(Req, Res) ->
            case chappe_sip_req:uri(Req) of
                <<"sip:srs@", _/binary>> ->
                    srs(
                        Test, Req, Res, srs_opts(Test, ?CALL:media_ip(), Extra)
                    );
                <<"sip:srs-room@", _/binary>> ->
                    srs(Test, Req, Res, srs_opts(Test, <<"127.0.0.1">>, Extra));
                _ ->
                    Handler(Req, Res)
            end
        end,
        #{option_tags => [<<"siprec">>]}
    }.

srs_opts(Test, Advertise, Extra) ->
    maps:merge(
        #{
            store => ?MODULE,
            ip => {0, 0, 0, 0},
            advertise => Advertise,
            %% the RS comes over loopback UDP, not TLS
            keys_over_tls => false,
            %% rtpengine is behind docker's NAT: on Linux its RTP comes
            %% from the container's address, not its SDP's 127.0.0.1;
            %% the re-tap of a party change sends from a new port
            rtp_source => learn,
            notify => Test
        },
        Extra
    ).

%% the recording session in the handler: what serve/3 took, then the end
%% of the session
srs(Test, Req, Res, Opts) ->
    Served = chappe_sip_siprec_srs:serve(Req, Res, Opts),
    Test ! {srs, self(), {served, chappe_sip_req:body(Req), Served}},
    case Served of
        {ok, Srs} -> Test ! {srs, self(), chappe_sip_siprec_srs:run(Srs)};
        {error, _} -> ok
    end.

%% What the recording server took, once its session ended and its store
%% recordings closed: none when no session came, else #{offer, answer,
%% stopped, served, log, streams}, each stream #{label, rate, samples,
%% writes} or #{label, error}, in the order of the offer.
recording() ->
    receive
        {srs, Pid, {served, Offer, {ok, #{streams := Ss} = Srs}}} ->
            Stopped =
                receive
                    {srs, Pid, {stopped, Why}} -> Why
                after 30000 -> timeout
                end,
            Log = store_log(),
            ct:log("the session ~p ended ~p; the store ~p", [
                maps:with([call_ref, streams], Srs),
                Stopped,
                [maps:without([writes], E) || E <- Log]
            ]),
            #{
                offer => Offer,
                answer => maps:get(answer, Srs),
                stopped => Stopped,
                served => 1 + more_sessions(),
                log => Log,
                streams => [stream(S, Log) || S <- Ss]
            };
        {srs, _Pid, {served, Offer, Err}} ->
            #{offer => Offer, answer => <<>>, error => Err, served => 1}
    after 10000 -> none
    end.

more_sessions() ->
    receive
        {srs, _, {served, _, _}} -> 1 + more_sessions()
    after 0 -> 0
    end.

streams(#{streams := Ss}) -> Ss;
streams(Rs) -> {no_recording, Rs}.

answer(#{answer := A}) -> A;
answer(_Rs) -> <<>>.

one_session(#{served := 1, streams := [_ | _]}) -> ok;
one_session(Rs) -> {error, Rs}.

%% a stream of the session: the one store recording its receiver wrote,
%% read back
stream(#{pid := Pid, label := Label}, Log) ->
    case [E || #{receiver := P} = E <- Log, P =:= Pid] of
        [#{closed := {ok, Id}, writes := W}] ->
            case chappe_audio_store:get(Id) of
                {ok, #{path := Path}} ->
                    {Rate, Ch, Chans} = wav_file(Path),
                    ct:log("stream ~s: ~p, ~p Hz, ~p channels, ~b writes", [
                        Label, Path, Rate, Ch, length(W)
                    ]),
                    #{
                        label => Label,
                        rate => Rate,
                        channels => Ch,
                        samples => lists:append(lists:sublist(Chans, 1)),
                        writes => W
                    };
                Err ->
                    #{label => Label, error => {not_stored, Id, Err}}
            end;
        Es ->
            #{label => Label, error => {recordings, length(Es)}}
    end.

%% every recording the server opened was closed and is in the store
closed(#{log := Log}) ->
    case [E || #{closed := C} = E <- Log, not is_ok(C)] of
        [] -> ok;
        Open -> {error, Open}
    end;
closed(_) ->
    ok.

is_ok({ok, _}) -> true;
is_ok(_) -> false.

%% The streams' checks: each stream of Streams ({Label, Party}) holds its
%% party's marker alone, at Rate, with its band (stored_band/2).
streams_checks(Rs, Want, Streams, Rate) ->
    case streams(Rs) of
        Ss when is_list(Ss), length(Ss) =:= length(Streams) ->
            Band = maps:get(by, stream_want(Want)),
            lists:append([
                stream_checks(
                    S,
                    Party,
                    [mark(P) || {_, P} <- Streams, P =/= Party],
                    Rate,
                    Band
                )
             || {S, {_, Party}} <- lists:zip(Ss, Streams)
            ]);
        Ss ->
            [{streams, {error, Ss}}]
    end.

stream_checks(
    #{label := L, rate := Got, samples := S}, Party, Others, Rate, Band
) ->
    Mid = lists:sublist(S, Got + 1, 4 * Got),
    [
        {{L, rate}, want_rate(Got, Rate)},
        {
            {L, probe},
            case Band of
                wide -> stored_band(Got, Mid);
                narrow -> ?PIN:judge(8000, Got, Mid)
            end
        },
        {{L, marks}, marks(S, Got, [mark(Party)], Others)}
    ];
stream_checks(#{label := L} = S, _Party, _Others, _Rate, _Band) ->
    [{L, {error, S}}].

%% ---- the store, timed ----

%% chappe_audio_store's open/2, write/2 and close/2, each one told to the
%% case's process with the clock: {store, open, Id, Receiver, Meta},
%% {store, write, Id, Ms, Bytes}, {store, closed, Id, Result}.
open(Meta, Opts) ->
    case chappe_audio_store:open(Meta, Opts) of
        {ok, Rec} ->
            Id = make_ref(),
            tell({store, open, Id, self(), Meta}),
            {ok, {timed, Id, Rec}};
        Err ->
            Err
    end.

write({timed, Id, Rec}, Pcm) ->
    tell({store, write, Id, now_ms(), iolist_size(Pcm)}),
    chappe_audio_store:write(Rec, Pcm).

close({timed, Id, Rec}, Extra) ->
    R = chappe_audio_store:close(Rec, Extra),
    tell({store, closed, Id, R}),
    R.

tell(Msg) ->
    case persistent_term:get({?MODULE, watcher}, undefined) of
        undefined -> ok;
        Pid -> Pid ! Msg
    end.

%% The store's recordings of the case, once each one opened is closed (at
%% most 15 s): [#{receiver, meta, writes => [{Ms, Bytes}], closed}].
store_log() ->
    store_log(#{}, now_ms() + 15000).

store_log(Log, Deadline) ->
    receive
        {store, open, Id, Pid, Meta} ->
            E = #{receiver => Pid, meta => Meta, writes => [], closed => open},
            store_log(Log#{Id => E}, Deadline);
        {store, write, Id, At, N} ->
            store_log(
                logged(
                    Id,
                    fun(#{writes := W} = E) ->
                        E#{writes := [{At, N} | W]}
                    end,
                    Log
                ),
                Deadline
            );
        {store, closed, Id, R} ->
            store_log(logged(Id, fun(E) -> E#{closed := R} end, Log), Deadline)
    after 100 ->
        Open = [Id || Id := #{closed := open} <- Log],
        case Open =:= [] orelse now_ms() > Deadline of
            true ->
                [
                    E#{writes := lists:reverse(W)}
                 || _ := #{writes := W} = E <- Log
                ];
            false ->
                store_log(Log, Deadline)
        end
    end.

%% a write or close of a recording opened before this log (a case
%% before this one's, late) is left out
logged(Id, Update, Log) ->
    case Log of
        #{Id := E} -> Log#{Id := Update(E)};
        #{} -> Log
    end.

%% ---- judging a stream ----

%% the probe's whole band (band_shape) in S, a 16 kHz stream
wideband(?RATE, S) ->
    ?PIN:judge(?RATE, ?RATE, S);
wideband(Rate, _S) ->
    {error, {rate, Rate}}.

%% The probe's whole band in a stream the server stored at 16 kHz, as
%% the party's phone sent it: band_shape/3 with 6 dB, the shape of the
%% band whatever the phone's gain (pjsua's G.722 sends it 6 dB down),
%% each tone within 6 dB of where 1000 Hz puts it, as through a
%% perceptual codec (Opus keeps 2500 Hz about 3 dB down beside the
%% party's marker), and the alias bins 30 dB below.
stored_band(?RATE, S) ->
    chappe_mix_test_tone:band_shape(
        S,
        chappe_mix_test_tone:band_calibrate(
            chappe_mix_test_tone:band_probe(2000)
        ),
        #{tolerance => 6.0}
    );
stored_band(Rate, _S) ->
    {error, {rate, Rate}}.

want_rate(Rate, Rate) -> ok;
want_rate(Got, _Want) -> {error, {rate, Got}}.

%% the band in the inside of a segment of S (300 ms in from each end, at
%% most 3 s)
band_in(S, Rate, [{From, To}]) ->
    inside(S, Rate, From, To, fun(X) -> wideband(Rate, X) end);
band_in(_S, _Rate, Segs) ->
    {error, {segments, Segs}}.

narrow_in(S, Rate, [{From, To}]) ->
    inside(S, Rate, From, To, fun(X) -> ?PIN:judge(8000, Rate, X) end);
narrow_in(_S, _Rate, Segs) ->
    {error, {segments, Segs}}.

inside(S, Rate, From, To, Judge) ->
    case min(To - From - 600, 3000) of
        Len when Len >= 1000 -> Judge(?PIN:from(S, Rate, From + 300, Len));
        _ -> {error, {too_short, From, To}}
    end.

%% Own's markers heard in S (at Rate), Others' nowhere. An own marker's
%% median level over 200 ms windows is above ?PRESENT dBFS. Another's is
%% below ?ABSENT, and no 500 ms window carries it above ?PRESENT: the
%% wrong party in a part of the stream fails too.
marks(S, Rate, Own, Others) ->
    Level = fun(F) -> mark_level(S, Rate, F) end,
    case
        [{missing, F, Level(F)} || F <- Own, Level(F) =< ?PRESENT] ++
            [{heard, F, Level(F)} || F <- Others, Level(F) >= ?ABSENT] ++
            [
                {heard_at_ms, F, Ms}
             || F <- Others, Ms <- [heard_in(S, Rate, F)], Ms =/= none
            ]
    of
        [] -> ok;
        Faults -> {error, Faults}
    end.

%% where Freq is first above ?PRESENT dBFS in a 500 ms window of S, in
%% ms, or none
heard_in(S, Rate, Freq) ->
    Ws = chappe_mix_test_tone:windows(S, Rate div 2),
    case
        lists:splitwith(
            fun(W) ->
                [{_, L}] = chappe_mix_test_tone:levels(W, [Freq], Rate),
                L =< ?PRESENT
            end,
            Ws
        )
    of
        {_, []} -> none;
        {Before, _} -> length(Before) * 500
    end.

mark_level(S, Rate, F) ->
    case chappe_mix_test_tone:windows(S, Rate div 5) of
        [] ->
            -200.0;
        Ws ->
            chappe_mix_test_tone:median([
                L
             || W <- Ws, {_, L} <- chappe_mix_test_tone:levels(W, [F], Rate)
            ])
    end.

%% No silence in S over ?GAP_MS: Mark, the sender's marker, is above
%% ?PRESENT dBFS in every 100 ms window from its first to its last.
silence(S, Rate, Mark) ->
    On = [
        L > ?PRESENT
     || W <- chappe_mix_test_tone:windows(S, Rate div 10),
        {_, L} <- chappe_mix_test_tone:levels(W, [Mark], Rate)
    ],
    Inner = lists:reverse(
        lists:dropwhile(
            fun(X) -> not X end,
            lists:reverse(
                lists:dropwhile(fun(X) -> not X end, On)
            )
        )
    ),
    case longest_off(Inner, 0, 0) * 100 of
        Ms when Inner =:= [] -> {error, {no_audio, Ms}};
        Ms when Ms =< ?GAP_MS -> ok;
        Ms -> {error, {silent_ms, Ms}}
    end.

longest_off([], _Run, Max) ->
    Max;
longest_off([false | T], Run, Max) ->
    longest_off(T, Run + 1, max(Max, Run + 1));
longest_off([true | T], _Run, Max) ->
    longest_off(T, 0, Max).

%% The audio of a stream (Writes, {Ms, Bytes} of 16-bit mono at Rate)
%% lost at T: how much further its audio runs behind the clock after T
%% than before it. A write's lag is when it came less the audio before
%% it; the least lag of a window is its packets on time, so a late packet
%% made up for by a burst does not count, and audio that never came does.
lost(Writes, Rate, T) ->
    lost(Writes, Rate, T, []).

%% The same, less the audio the sender never sent: Skip, [{From, To}] on
%% the case's clock (a caller's digits, chappe_mrf_continuous_live_SUITE).
%% A gap between two writes that runs past the audio of the first is
%% forgiven as far as it overlaps Skip; the rest of it counts.
lost(Writes, Rate, T, Skip) ->
    case lost_ms(Writes, Rate, T, Skip) of
        {ok, Ms} when Ms < ?GAP_MS -> ok;
        {ok, Ms} -> {error, {lost_ms, Ms}};
        {error, _} = E -> E
    end.

%% lost/4's measure: {ok, Ms}, or no audio on one side of T
lost_ms(Writes, Rate, T, Skip) ->
    {Lags, _} = lists:mapfoldl(
        fun({At, Bytes}, {Pos, Prev, Forgiven}) ->
            F = Forgiven + forgiven(Prev, At, Skip),
            {{At, At - Pos * 1000 div Rate - F}, {
                Pos + Bytes div 2, {At, Bytes * 500 div Rate}, F
            }}
        end,
        {0, none, 0},
        Writes
    ),
    Before = [L || {At, L} <- Lags, At >= T - 3000, At < T - 500],
    After = [L || {At, L} <- Lags, At > T + 2000, At =< T + 5000],
    case {Before, After} of
        {[_ | _], [_ | _]} ->
            {ok, lists:min(After) - lists:min(Before)};
        _ ->
            {error, {no_audio_around, length(Before), length(After)}}
    end.

%% what a gap from the write at From (its Ms of audio) to one at To is
%% forgiven: its time past that audio, no more than it overlaps Skip
forgiven(none, _To, _Skip) ->
    0;
forgiven({From, Ms}, To, Skip) ->
    Overlap = lists:sum([
        max(0, min(To, B) - max(From, A))
     || {A, B} <- Skip
    ]),
    min(max(0, To - From - Ms), Overlap).

%% the samples of S (16-bit mono, written as Writes) that came
%% from T1 to T2 on the clock
between(S, Writes, T1, T2) ->
    P1 = pos_at(Writes, T1),
    P2 = pos_at(Writes, T2),
    lists:sublist(S, P1 + 1, max(0, P2 - P1)).

pos_at(Writes, T) ->
    lists:sum([B || {At, B} <- Writes, At < T]) div 2.

%% when the write holding sample Pos came
time_at([{At, B} | Rest], Pos) ->
    case Pos < B div 2 of
        true -> At;
        false -> time_at(Rest, Pos - B div 2)
    end;
time_at([], _Pos) ->
    undefined.

%% ---- files ----

%% A wav file's rate, channels and samples, a list per channel.
wav_file(Path) ->
    {ok, Bin} = file:read_file(Path),
    case chappe_audio_wav:info(Bin) of
        {ok, #{rate := R, channels := C, data_offset := Off} = Info} ->
            Avail = byte_size(Bin) - Off,
            Len =
                case maps:get(data_bytes, Info) of
                    0 -> Avail;
                    N -> min(N, Avail)
                end,
            {R, C, channels(binary:part(Bin, Off, Len - Len rem (2 * C)), C)};
        error ->
            {0, 0, []}
    end.

channels(Data, 1) ->
    [[X || <<X:16/little-signed>> <= Data]];
channels(Data, 2) ->
    [
        [X || <<X:16/little-signed, _:16>> <= Data],
        [Y || <<_:16, Y:16/little-signed>> <= Data]
    ];
channels(_Data, _C) ->
    [].

%% a file FreeSWITCH writes, once its size held for 500 ms (at most 10 s)
settled_wav(Path) ->
    settled_wav(Path, -1, 20).

settled_wav(Path, Size, N) ->
    case filelib:file_size(Path) of
        Size when Size > 0 ->
            wav_file(Path);
        _ when N =:= 0 ->
            {0, 0, []};
        Now ->
            timer:sleep(500),
            settled_wav(Path, Now, N - 1)
    end.

%% ---- helpers ----

%% the first codec chappe_sip_b2b:info/1 gives leg Leg (telephone-event
%% and CN aside) is Want
first_codec(#{codecs := Codecs}, Leg, Want) ->
    Media = [
        C
     || C <- maps:get(Leg, Codecs, []),
        not lists:member(
            string:uppercase(hd(binary:split(C, <<"/">>))),
            [<<"TELEPHONE-EVENT">>, <<"CN">>]
        )
    ],
    case Media of
        [C | _] ->
            case string:uppercase(hd(binary:split(C, <<"/">>))) of
                Want -> ok;
                _ -> {error, {codecs, Leg, Media}}
            end;
        [] ->
            {error, {codecs, Leg, []}}
    end;
first_codec(Info, _Leg, _Want) when is_map(Info) ->
    {error, {no_codecs, maps:keys(Info)}};
first_codec(Info, _Leg, _Want) ->
    {error, Info}.

ok_of({ok, _}) -> ok;
ok_of({{ok, _}, _}) -> ok;
ok_of(Other) -> {error, Other}.

yes(true) -> ok;
yes(false) -> {error, false}.

audio_port() ->
    list_to_integer(os:getenv("MRF_AUDIO_PORT", "17085")).

now_ms() ->
    erlang:monotonic_time(millisecond).
