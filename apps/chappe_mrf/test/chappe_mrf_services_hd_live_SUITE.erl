%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% FreeSWITCH media services in HD against the real lab (make
%% interop-mrf): pjsua phones (apps/chappe_sip/interop/pjsua/hd.sh) on
%% G.722, Opus and PCMU, on the IVR (connect_caller/3, the caller on fs1)
%% and on anchored B2BUA calls through rtpengine 26.3.
%%
%% - Barge-in: a key in play/3's terminators stops a prompt at once, one
%%   not in them does not; the app stops one with stop_play/1.
%% - Echo: FreeSWITCH's echo sends back what the phone sends, in band.
%% - Music on hold of a B2B call (hold_music): while A holds, rtpengine
%%   plays the music to B in B's codec, A's audio blocked; a hold sent as
%%   a=inactive reaches B as a=sendonly. Without hold_music a hold is as
%%   before.
%% - Music on hold of an endpoint: hold/2 has rtpengine play the music
%%   to the IVR's caller in its codec, FreeSWITCH told nothing, and
%%   unhold/1 brings FreeSWITCH back.
%% - Voicemail: record/3 with a beep, a key that ends it and a rate,
%%   played back at once and adopted into the store.
%%
%% Each phone plays the 16 kHz band probe (its narrow band tones at 8 kHz)
%% with a marker tone of its own (chappe_mrf_record_hd_live_SUITE's), the
%% music carries the probe and a marker of its own, so a recording tells
%% whose audio it holds. A 16 kHz recording keeps the band by band_shape
%% (6 dB, the marker beside), a PCMU one carries the narrow tones; each
%% stays above a level floor and has no dropout over 40 ms
%% (chappe_mix_test_tone:wav_gaps/3). The gap check finds the silence a
%% sender sends, not loss on the way: pjsua's packet loss concealment
%% fills a lost packet of a steady tone with more of it. A phone's log
%% stamps its first media update, where its recording starts, and each
%% digit it sends: a prompt's stop is timed against the digit in the
%% phone's own clock. Each case ends with rtpengine and FreeSWITCH empty,
%% and a failed one leaves nothing for the next (end_per_testcase). The
%% setup is chappe_mrf_live_SUITE's, the calls
%% chappe_mrf_call_hd_live_SUITE's.
%% Skipped unless MRF=1 (apps/chappe_mrf/test/e2e.sh) and docker runs.
-module(chappe_mrf_services_hd_live_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([barge_in_g722/1, barge_in_opus/1, barge_in_pcmu/1]).
-export([stop_play_from_app/1]).
-export([echo_g722/1, echo_opus/1, echo_pcmu/1]).
-export([b2b_moh_g722/1, b2b_moh_opus/1, b2b_moh_pcmu/1]).
-export([b2b_moh_inactive/1, b2b_moh_off/1]).
-export([moh_g722/1, moh_opus/1, moh_pcmu/1, moh_failed_bridge/1]).
-export([voicemail_g722/1, voicemail_opus/1, voicemail_pcmu/1]).

-define(HD, chappe_mrf_hd_live_SUITE).
-define(PIN, chappe_mrf_pin_live_SUITE).
-define(CALL, chappe_mrf_call_hd_live_SUITE).
-define(REC, chappe_mrf_record_hd_live_SUITE).
-define(RTPE, chappe_mrf_live_rtpe).
-define(RATE, 16000).

%% the barge-in prompt: the 16 kHz probe, longer than any case waits
-define(PROMPT, <<"/media/svc-prompt.wav">>).
-define(PROMPT_SECS, 20).
%% what the endpoint plays after a hold: a marker tone alone
-define(AFTER_HOLD, <<"/media/svc-after-hold.wav">>).
-define(AFTER_MARK, 900).
%% the music on hold, of a B2B call and of an endpoint: one 16 kHz file
%% in /media, which rtpengine reads and encodes to each caller's codec.
%% It lasts 4 s, the probe (its narrow tones at 8 kHz) and the music's
%% marker, so a 6 or 7 s hold crosses a seam of its loop.
-define(MUSIC, <<"/media/svc-music.wav">>).
%% (500 Hz or more from the alias bins of the band check, 2000 and 3000
%% Hz: Opus spreads a tone into the bins beside it)
-define(MUSIC_MARK, 1500).
-define(MARK_AMP, 3000).

%% a tone is heard above PRESENT dBFS, and is absent below ABSENT
-define(PRESENT, -35.0).
-define(ABSENT, -45.0).
%% the 1000 Hz of the probe, through a codec, at least LEVEL_FLOOR dBFS
%% (the probe sends it at -16.3)
-define(LEVEL_FLOOR, -30.0).
%% the longest dropout a span may have
-define(GAP_MS, 40).
%% A prompt stops at most STOP_MS after FreeSWITCH has the whole digit,
%% its RFC 4733 end packet. pjsua logs a digit's first packet only, and
%% its end packet leaves DIGIT_END_MS later: a digit lasts 200 ms
%% (PJMEDIA_DTMF_DURATION_MSEC), a packet each 20 ms whose duration
%% counts its own 20 ms, so the one that reaches 200 ms, the 10th, is the
%% end (pjmedia stream.c, create_dtmf_payload). STOP_MS covers the path,
%% the phone's jitter buffer and the 50 ms windows the stop is read in.
-define(DIGIT_END_MS, 180).
-define(STOP_MS, 300).
%% the holder is heard again this long after the music ends at most, and
%% at least a window before it: one 50 ms window may hold both
-define(BACK_MS, 500).
-define(WINDOW_MS, 50).
-define(MUSIC_MIN_MS, 200).

all() ->
    [
        barge_in_g722,
        barge_in_opus,
        barge_in_pcmu,
        stop_play_from_app,
        echo_g722,
        echo_opus,
        echo_pcmu,
        b2b_moh_g722,
        b2b_moh_opus,
        b2b_moh_pcmu,
        b2b_moh_inactive,
        b2b_moh_off,
        moh_g722,
        moh_opus,
        moh_pcmu,
        moh_failed_bridge,
        voicemail_g722,
        voicemail_opus,
        voicemail_pcmu
    ].

init_per_suite(Config) ->
    case ?CALL:init_per_suite(Config) of
        {skip, _} = Skip ->
            Skip;
        Config1 ->
            ok = write_media(?config(media, Config1)),
            Config1
    end.

end_per_suite(Config) ->
    ?CALL:end_per_suite(Config).

%% the case's calls and handlers, which tracked/1 keeps for
%% end_per_testcase (the table belongs to the case's process)
init_per_testcase(Case, Config) ->
    ok = drop_table(),
    ?MODULE = ets:new(?MODULE, [named_table, public, bag]),
    ?CALL:init_per_testcase(Case, Config).

end_per_testcase(Case, Config) ->
    %% a moh case's ESL trace, if it failed before stopping it
    _ = dbg:stop(),
    ok = clear(),
    ?CALL:end_per_testcase(Case, Config).

%% What a failed case leaves, gone: its B2B calls hung up, its handlers
%% and relays stopped, then the FreeSWITCH channels and the rtpengine
%% calls still there. After a case that passed there is nothing to do.
clear() ->
    Kept =
        case ets:info(?MODULE) of
            undefined -> [];
            _ -> ets:tab2list(?MODULE)
        end,
    _ = [
        quietly(fun() -> chappe_sip_b2b:hangup(B2b, #{}) end)
     || {call, B2b, _} <- Kept
    ],
    _ = [exit(P, kill) || {call, _, P} <- Kept],
    _ = [exit(P, kill) || {relay, P} <- Kept],
    _ = [
        quietly(fun() ->
            chappe_esl:node_api(N, <<"hupall MANAGER_REQUEST">>)
        end)
     || N <- [fs1, fs2]
    ],
    _ =
        case chappe_rtpengine:list(?RTPE) of
            {ok, Calls} ->
                [
                    chappe_rtpengine:delete(?RTPE, #{call_id => Id})
                 || Id <- Calls
                ];
            _ ->
                []
        end,
    drop_table().

drop_table() ->
    case ets:info(?MODULE) of
        undefined ->
            ok;
        _ ->
            true = ets:delete(?MODULE),
            ok
    end.

%% Fun(), a failure of it left aside (a call that already ended, say)
quietly(Fun) ->
    try
        Fun()
    catch
        _:_ -> ok
    end.

%% The INVITE handler Make() builds, made in a relay: the relay is its
%% case process (the handler's {call, B2b, Owner}, the call's events, the
%% endpoint's), passes every message on to this one, and keeps each call
%% and the relay itself for clear/0.
tracked(Make) ->
    Case = self(),
    Relay = spawn(fun() ->
        Case ! {handler, self(), Make()},
        relay(Case)
    end),
    true = ets:insert(?MODULE, {relay, Relay}),
    receive
        {handler, Relay, Handler} -> Handler
    after 5000 -> ct:fail(no_handler)
    end.

relay(Case) ->
    receive
        {call, B2b, Owner} = Msg ->
            _ = quietly(fun() -> ets:insert(?MODULE, {call, B2b, Owner}) end),
            Case ! Msg,
            relay(Case);
        {chappe_mrf, _, Ev} = Msg ->
            Ms = ?REC:now_ms(),
            _ = quietly(fun() -> ets:insert(?MODULE, {event, Ev, Ms}) end),
            Case ! Msg,
            relay(Case);
        Msg ->
            Case ! Msg,
            relay(Case)
    end.

%% ---- barge-in ----

%% A G.722 caller on the IVR presses 5 then # while a 20 s prompt plays
%% with terminators => <<"#">> (telephone-event/8000): 5 reaches the
%% node and the prompt goes on, heard with no dropout up to the #, which
%% stops it within ?STOP_MS of its end packet, and play/3 returns which
%% key stopped it.
barge_in_g722(Config) ->
    barge_in(Config, "G722", <<"telephone-event/8000">>).

%% The same on Opus, whose digits go out on the 48 kHz clock: FreeSWITCH
%% answered telephone-event/48000 alone, so the phone sent them so, and
%% it reads them.
barge_in_opus(Config) ->
    barge_in(Config, "opus", <<"telephone-event/48000">>).

barge_in_pcmu(Config) ->
    barge_in(Config, "PCMU", <<"telephone-event/8000">>).

barge_in(Config, Codec, Te) ->
    R = ?CALL:run(
        Config,
        [
            {a,
                phone(Config, a, Codec, #{
                    dur => 22, dtmf => [{8, "5"}, {12, "#"}]
                }), <<"ivr">>}
        ],
        ivr(),
        fun(_B2b) ->
            Ep = ?REC:ivr_endpoint(),
            Played = chappe_mrf:play(Ep, ?PROMPT, #{terminators => <<"#">>}),
            #{played => Played, digits => digits(Ep)}
        end
    ),
    #{during := #{played := Played, digits := Digits}} = R,
    #{a := #{rec := Rec, log := Log}} = R,
    Rate = rate(Codec),
    Prompt = present(Rec, Rate, 1000),
    {Five, Hash} = {sent_at(Log, <<"5">>), sent_at(Log, <<"#">>)},
    ct:log("the prompt in A's recording ~p; 5 sent at ~p ms, # at ~p ms", [
        Prompt, Five, Hash
    ]),
    ?CALL:check(
        [
            {played, want({ok, {stopped, <<"#">>}}, Played)},
            {digits_at_node, want([<<"5">>, <<"#">>], Digits)},
            {te_answered, want([Te], answered_te(Log))}
        ] ++ barge_checks(Prompt, Five, Hash, Rec, Rate)
    ),
    clean().

%% The prompt heard from P0 to P1 (ms of the recording, Rec at Rate): 5
%% sent while it played and the prompt on for 1 s after it at least; the
%% prompt heard with no dropout from its start to #; it stops after # was
%% sent and within ?STOP_MS of its end packet.
barge_checks([{P0, _} | _] = Prompt, {ok, Five}, {ok, Hash}, Rec, Rate) when
    Hash > P0
->
    {_, P1} = lists:last(Prompt),
    [
        {five_in_prompt, ?REC:yes(P0 < Five andalso Five + 1000 < P1)},
        %% from the window after its first: the prompt starts anywhere in
        %% the 50 ms window it is first heard in
        {prompt_until_key,
            gaps(
                ?PIN:from(Rec, Rate, P0 + ?WINDOW_MS, Hash - P0 - ?WINDOW_MS),
                Rate
            )},
        {stop_after_key_ms, within(P1 - Hash, 0, ?DIGIT_END_MS + ?STOP_MS)}
    ];
barge_checks(Prompt, Five, Hash, _Rec, _Rate) ->
    [{prompt_and_keys, {error, {Prompt, Five, Hash}}}].

%% the telephone-events of the answer a pjsua's call got (its first 200):
%% what it sends its digits as
answered_te(Log) ->
    Answer = nth_sdp(invites(Log, <<"RX">>, <<"Response msg 200/INVITE">>), 1),
    case
        re:run(Answer, <<"a=rtpmap:[0-9]+ (telephone-event/[0-9]+)">>, [
            global, {capture, all_but_first, binary}
        ])
    of
        {match, Ms} -> lists:usort([T || [T] <- Ms]);
        nomatch -> []
    end.

%% The app stops a 20 s prompt with stop_play/1 after 4 s. FreeSWITCH says
%% when it played (its PLAYBACK_START and PLAYBACK_STOP, the second with
%% the break): its stop comes after the app asked, and within ?STOP_MS of
%% stop_play/1 returning, once uuid_break was done; play/3 returns ok in
%% the same span. The caller heard the prompt for as long as FreeSWITCH
%% played it, within ?STOP_MS: both events reach this node through the
%% same event socket, and the prompt's start and end reach the phone
%% through the same media path, so the two spans differ by how those
%% delays move between start and stop, and the 50 ms windows the prompt
%% is read in. Timing against the app's own calls would count the event
%% socket's round trips, which a loaded host stretches.
stop_play_from_app(Config) ->
    Test = self(),
    R = ?CALL:run(
        Config,
        [{a, phone(Config, a, "G722", #{dur => 16}), <<"ivr">>}],
        ivr(#{events => [playback_start, playback_stop]}),
        fun(_B2b) ->
            Ep = ?REC:ivr_endpoint(),
            _ = spawn(fun() ->
                Test ! {played, chappe_mrf:play(Ep, ?PROMPT), ?REC:now_ms()}
            end),
            timer:sleep(4000),
            T1 = ?REC:now_ms(),
            Stopped = chappe_mrf:stop_play(Ep),
            T2 = ?REC:now_ms(),
            receive
                {played, Played, T3} ->
                    timer:sleep(500),
                    #{
                        stopped => Stopped,
                        played => Played,
                        asked => T1,
                        stop_returned => T2,
                        play_returned => T3,
                        events => stamped()
                    }
            after ?PROMPT_SECS * 1000 -> #{stopped => Stopped, played => none}
            end
        end
    ),
    #{during := During, a := #{rec := Rec}} = R,
    Prompt = present(Rec, ?RATE, 1000),
    ct:log("~p; the prompt in A's recording ~p", [During, Prompt]),
    ?CALL:check(
        [
            {stopped, want(ok, maps:get(stopped, During))},
            {played, want(ok, maps:get(played, During))}
        ] ++ stop_checks(During, Prompt)
    ),
    clean().

stop_checks(
    #{
        asked := T1,
        stop_returned := T2,
        play_returned := T3,
        events := [
            {{playback_start, _}, Start}, {{playback_stop, _, Why}, Stop}
        ]
    },
    [{P0, _} | _] = Prompt
) ->
    {_, P1} = lists:last(Prompt),
    Span = T2 - T1 + ?STOP_MS,
    [
        {stopped_by, want(<<"break">>, Why)},
        {stop_event_ms, within(Stop - T1, 0, Span)},
        {play_returned_ms, within(T3 - T1, 0, Span)},
        {heard_as_played_ms, within(abs(P1 - P0 - (Stop - Start)), 0, ?STOP_MS)}
    ];
stop_checks(During, Prompt) ->
    [{stop, {error, {During, Prompt}}}].

%% the endpoint's playback events the relay stamped as they came, in order
stamped() ->
    lists:keysort(2, [
        {Ev, Ms}
     || {event, Ev, Ms} <- ets:tab2list(?MODULE), playback(Ev)
    ]).

playback({playback_start, _}) -> true;
playback({playback_stop, _, _}) -> true;
playback(_) -> false.

%% ---- echo ----

%% A G.722 caller on the IVR, the endpoint running FreeSWITCH's echo: the
%% phone hears its own probe and marker back, with the whole band, above
%% the level floor, with no dropout over ?GAP_MS from 2 s to 10 s.
echo_g722(Config) ->
    echo(Config, "G722").

echo_opus(Config) ->
    echo(Config, "opus").

%% PCMU: the narrow tones and the marker come back at 8 kHz.
echo_pcmu(Config) ->
    echo(Config, "PCMU").

echo(Config, Codec) ->
    R = ?CALL:run(
        Config,
        [{a, phone(Config, a, Codec, #{dur => 14}), <<"ivr">>}],
        ivr(),
        fun(_B2b) ->
            Ep = ?REC:ivr_endpoint(),
            #{
                echo => chappe_mrf:execute(Ep, <<"echo">>, <<>>, #{
                    wait => false
                })
            }
        end
    ),
    #{during := #{echo := Echo}, a := #{rec := Rec}} = R,
    Rate = rate(Codec),
    ?CALL:check(
        [{echo, ok_of(Echo)}] ++
            heard(echo, ?HD:window(Rec, Rate, 2, 10), Rate, ?REC:mark(a), [])
    ),
    clean().

%% ---- music on hold of a B2B call ----

%% Two G.722 phones on an anchored call with hold_music (a 16 kHz file:
%% the probe and the music's marker). A holds at 8 s and resumes at 14 s
%% (hd.sh -A, sendonly then sendrecv): B hears the music with the whole
%% band, A blocked meanwhile, then A again within ?BACK_MS of the music's
%% end, and the music no more. The owner hears of the music.
b2b_moh_g722(Config) ->
    b2b_moh(Config, "G722").

b2b_moh_opus(Config) ->
    b2b_moh(Config, "opus").

%% PCMU: rtpengine encodes the 16 kHz music to B's PCMU, narrowband.
b2b_moh_pcmu(Config) ->
    b2b_moh(Config, "PCMU").

b2b_moh(Config, Codec) ->
    R = ?CALL:run(
        Config,
        held_phones(Config, Codec),
        b2b((?CALL:anchor())#{hold_music => ?MUSIC}),
        fun ?CALL:nothing/1
    ),
    #{b := #{rec := RecB}} = R,
    ?CALL:check(
        [{music_events, want(music_events(), music_events(R))}] ++
            held_b(RecB, rate(Codec))
    ),
    clean().

%% A holds with a=inactive, which pjsua sends for a hold while it does
%% not send itself (pjsua_call.c modify_sdp_of_call_hold): B's answer to
%% the call reaches A as sendonly (rewrite_sdp), so A only receives, and
%% its hold at 8 s offers a=inactive. B gets the hold as a=sendonly and
%% answers recvonly, so it can receive the music: it hears it, then A
%% after the resume.
b2b_moh_inactive(Config) ->
    Once = atomics:new(1, []),
    R = ?CALL:run(
        Config,
        held_phones(Config, "G722"),
        b2b((?CALL:anchor())#{
            hold_music => ?MUSIC,
            rewrite_sdp => fun(Leg, Kind, Sdp) ->
                sends_only(Once, Leg, Kind, Sdp)
            end
        }),
        fun ?CALL:nothing/1
    ),
    #{a := #{log := LogA}, b := #{rec := RecB, log := LogB}} = R,
    HoldA = nth_sdp(invites(LogA, <<"TX">>, <<"Request msg INVITE">>), 2),
    HoldB = nth_sdp(invites(LogB, <<"RX">>, <<"Request msg INVITE">>), 2),
    AnswerB = nth_sdp(
        invites(LogB, <<"TX">>, <<"Response msg 200/INVITE">>), 2
    ),
    ct:log("A's hold~n~s~nB's hold~n~s~nB's answer~n~s", [HoldA, HoldB, AnswerB]),
    ?CALL:check(
        [
            {a_holds_inactive, ?REC:yes(?HD:has(HoldA, <<"a=inactive">>))},
            {b_held_sendonly,
                ?REC:yes(
                    ?HD:has(HoldB, <<"a=sendonly">>) andalso
                        not ?HD:has(HoldB, <<"a=inactive">>)
                )},
            {b_answers_recvonly, ?REC:yes(?HD:has(AnswerB, <<"a=recvonly">>))},
            {music_events, want(music_events(), music_events(R))}
        ] ++ held_b(RecB, ?RATE)
    ),
    clean().

%% B's first answer, the call's, as sendonly; every other SDP as it is
sends_only(Once, b, answer, Sdp) ->
    case atomics:compare_exchange(Once, 1, 0, 1) of
        ok -> binary:replace(Sdp, <<"a=sendrecv">>, <<"a=sendonly">>);
        _ -> Sdp
    end;
sends_only(_Once, _Leg, _Kind, Sdp) ->
    Sdp.

%% The same G.722 call without hold_music is as phase 4's
%% hold_resume_g722: the hold and the resume reach the owner, no music
%% does and B hears none, both phones hear each other's band before the
%% hold and after the resume, on G.722.
b2b_moh_off(Config) ->
    R = ?CALL:run(
        Config,
        held_phones(Config, "G722"),
        b2b(?CALL:anchor()),
        fun ?CALL:nothing/1
    ),
    #{b := #{rec := RecB}} = R,
    ?assertEqual([{hold, a}, {unhold, a}], music_events(R)),
    ?CALL:check([{no_music, ?REC:yes(present(RecB, ?RATE, ?MUSIC_MARK) =:= [])}]),
    ?CALL:both_ways(R, fun ?CALL:early/2),
    ?CALL:both_ways(R, fun ?CALL:tail/2),
    ?CALL:same_codec(R, [a, b], <<"G722">>),
    clean().

%% B answers, A calls it through the B2B, holds at 8 s and resumes at
%% 14 s of its pjsua (as phase 4's holds, after the 3 s that early/2
%% judges), and hangs up at 20 s of the call
held_phones(Config, Codec) ->
    [
        {b, phone(Config, b, Codec, #{dur => 24}), none},
        {a,
            phone(Config, a, Codec, #{
                dur => 20, actions => [{8, hold}, {14, resume}]
            }), <<"b2b">>}
    ].

%% what the owner hears of the holds and the music, in order: a hold
%% once B answered it, then the music; the music's stop as rtpengine
%% takes the resume, then the resume once B answered it
music_events(#{events := Events}) ->
    [E || E <- Events, music_event(E)].

music_events() ->
    [{hold, a}, {music, b, on}, {music, b, off}, {unhold, a}].

music_event({hold, _}) -> true;
music_event({unhold, _}) -> true;
music_event({music, _, _}) -> true;
music_event({music_failed, _, _}) -> true;
music_event(_) -> false.

%% B while A held: the B2B call's music, 4 s at least, none of A's marker
%% in it, then A
held_b(Rec, Rate) ->
    A = ?REC:mark(a),
    held(Rec, Rate, {?MUSIC_MARK, 4000, [A]}, [A], A).

%% What a held party heard (Rec at Rate): the music (its marker Music)
%% once, MinMs at least, its inside in band, above the floor, with no
%% dropout and none of Others' markers; Back's marker again within
%% ?BACK_MS of the music's end, and the music not heard then (one music
%% segment in Rec says it does not come back after).
held(Rec, Rate, {Music, MinMs, Not}, Others, Back) ->
    case music_in(Rec, Rate, Music, Not) of
        [{M0, M1}] when M1 - M0 >= MinMs ->
            Inside = ?PIN:from(Rec, Rate, M0 + 300, M1 - M0 - 600),
            heard(music, Inside, Rate, Music, Others) ++
                back(Rec, Rate, Back, Music, M1);
        Segs ->
            [{music, {error, {heard_at_ms, Music, Segs}}}]
    end.

back(Rec, Rate, Mark, Music, End) ->
    case [S || {F, _} = S <- present(Rec, Rate, Mark), F >= End - 250] of
        [{Back, BackEnd} | _] ->
            Rest = ?PIN:from(Rec, Rate, Back, BackEnd - Back),
            ct:log("the music ends at ~b ms, ~b Hz is back at ~b ms: ~b ms", [
                End, Mark, Back, Back - End
            ]),
            [
                {back_after_music_ms,
                    within(Back - End, -?WINDOW_MS, ?BACK_MS)},
                {music_stopped, ?REC:marks(Rest, Rate, [Mark], [Music])}
            ];
        [] ->
            [{back_after_music_ms, {error, never_back}}]
    end.

%% ---- music on hold of an endpoint ----

%% A G.722 caller on the IVR, which holds it with hold/2 for 7 s, then
%% unhold/1 and a prompt: rtpengine plays the music to the caller with
%% the whole band, above the floor and with no dropout across the seams
%% of its loop; then FreeSWITCH's prompt within ?BACK_MS of the music's
%% end, and no music. FreeSWITCH gets no hold command: the ESL commands
%% of the case (traced) hold no hold and no displace.
moh_g722(Config) ->
    moh(Config, "G722").

%% Opus: rtpengine encodes the 16 kHz file to Opus, the phone hears its
%% band.
moh_opus(Config) ->
    moh(Config, "opus").

%% PCMU: the same file at 8 kHz, its narrow tones above the floor.
moh_pcmu(Config) ->
    moh(Config, "PCMU").

moh(Config, Codec) ->
    ok = trace_esl(),
    R = ?CALL:run(
        Config,
        [{a, phone(Config, a, Codec, #{dur => 20}), <<"ivr">>}],
        ivr(),
        fun(_B2b) ->
            Ep = ?REC:ivr_endpoint(),
            timer:sleep(1000),
            Held = chappe_mrf:hold(Ep, #{music => ?MUSIC}),
            timer:sleep(7000),
            Unheld = chappe_mrf:unhold(Ep),
            #{
                held => Held,
                unheld => Unheld,
                played => chappe_mrf:play(Ep, ?AFTER_HOLD)
            }
        end
    ),
    Esl = esl_cmds(),
    _ = dbg:stop(),
    #{during := During, a := #{rec := Rec}} = R,
    Rate = rate(Codec),
    ct:log("~p~nESL commands:~n~p", [During, Esl]),
    ?CALL:check(
        [{K, want(ok, maps:get(K, During))} || K <- [held, unheld, played]] ++
            [
                {esl_traced,
                    ?REC:yes(
                        lists:any(fun(C) -> ?HD:has(C, <<"playback">>) end, Esl)
                    )},
                {no_fs_hold, want([], [C || C <- Esl, fs_hold(C)])}
            ] ++
            held(Rec, Rate, {?MUSIC_MARK, 5000, []}, [], ?AFTER_MARK)
    ),
    clean().

%% A G.722 caller held on the IVR is bridged to a party that rings 3 s,
%% then answers 486: the caller hears the music from the hold through
%% the ring and the refusal (one stretch, no dropout over ?GAP_MS: the
%% move's offer and the old party's SDP given back to rtpengine do not
%% stop it), and it is still held, so unhold/1 brings FreeSWITCH's prompt
%% back.
moh_failed_bridge(Config) ->
    Busy = list_to_binary(?HD:target(Config, <<"busy">>)),
    R = ?CALL:run(
        Config,
        [{a, phone(Config, a, "G722", #{dur => 20}), <<"ivr">>}],
        busy_or(ivr()),
        fun(B2b) ->
            Ep = ?REC:ivr_endpoint(),
            timer:sleep(1000),
            Held = chappe_mrf:hold(Ep, #{music => ?MUSIC}),
            timer:sleep(1000),
            Bridged = chappe_mrf:bridge(B2b, Busy),
            timer:sleep(2000),
            Unheld = chappe_mrf:unhold(Ep),
            #{
                held => Held,
                bridged => Bridged,
                unheld => Unheld,
                played => chappe_mrf:play(Ep, ?AFTER_HOLD)
            }
        end
    ),
    #{during := During, a := #{rec := Rec}} = R,
    ct:log("~p", [During]),
    ?CALL:check(
        [{K, want(ok, maps:get(K, During))} || K <- [held, unheld, played]] ++
            [{bridge_refused, refused(maps:get(bridged, During))}] ++
            held(Rec, ?RATE, {?MUSIC_MARK, 5500, []}, [], ?AFTER_MARK)
    ),
    clean().

%% Handler, but an INVITE to busy rings 3 s, then is refused 486
busy_or(Handler) ->
    fun(Req, Res) ->
        case chappe_sip_uri:parse(chappe_sip_req:uri(Req)) of
            {ok, #{user := <<"busy">>}} ->
                timer:sleep(3000),
                chappe_sip_res:send(Res, 486, #{reason => <<"Busy Here">>});
            _ ->
                Handler(Req, Res)
        end
    end.

refused({error, _}) -> ok;
refused(Other) -> {error, {not_refused, Other}}.

%% Trace the ESL commands this node sends (chappe_esl_conn:request/4:
%% api, bgapi, sendmsg), whichever process sends them.
trace_esl() ->
    Test = self(),
    {ok, _} = dbg:tracer(
        process, {
            fun(M, ok) ->
                Test ! {esl_trace, M},
                ok
            end,
            ok
        }
    ),
    {ok, _} = dbg:p(all, [c]),
    {ok, _} = dbg:tpl(chappe_esl_conn, request, 4, []),
    ok.

%% the ESL commands traced so far, in order
esl_cmds() ->
    receive
        {esl_trace, {trace, _, call, {chappe_esl_conn, request, [_, Cmd | _]}}} ->
            [iolist_to_binary(Cmd) | esl_cmds()];
        {esl_trace, _} ->
            esl_cmds()
    after 500 -> []
    end.

%% an ESL command that holds the channel, replaces its audio, or sets the
%% idle frames such a replacement needs (by its name: a file name may
%% hold the word hold)
fs_hold(Cmd) ->
    lists:any(fun(Name) -> ?HD:has(Cmd, Name) end, [
        <<"uuid_hold">>,
        <<"uuid_displace">>,
        <<"execute-app-name: hold\n">>,
        <<"execute-app-name: soft_hold">>,
        <<"execute-app-name: displace_session">>,
        <<"send_silence_when_idle">>
    ]).

%% ---- voicemail ----

%% A G.722 caller leaves a message: record/3 with beep, terminators #
%% and no rate. The caller hears the beep, speaks (its probe and marker)
%% and presses #, which ends the recording at once. The file is at the
%% channel's 16000 Hz, in band, above the floor, with no dropout; played
%% back at once the caller hears it in band; then it is adopted into the
%% store.
voicemail_g722(Config) ->
    voicemail(Config, "G722", #{}, ?RATE).

%% Opus with rate => 16000: a 16 kHz file whatever the 48 kHz channel.
voicemail_opus(Config) ->
    voicemail(Config, "opus", #{rate => 16000}, ?RATE).

%% PCMU: an 8000 Hz file, the narrow tones in it and in the playback.
voicemail_pcmu(Config) ->
    voicemail(Config, "PCMU", #{}, 8000).

voicemail(Config, Codec, Extra, Want) ->
    Name =
        "svc-vm-" ++ integer_to_list(erlang:unique_integer([positive])) ++
            ".wav",
    Path = list_to_binary("/media/" ++ Name),
    Local = filename:join(?config(media, Config), Name),
    Test = self(),
    R = ?CALL:run(
        Config,
        [
            {a, phone(Config, a, Codec, #{dur => 26, dtmf => [{11, "#"}]}),
                <<"ivr">>}
        ],
        ivr(),
        fun(_B2b) ->
            Ep = ?REC:ivr_endpoint(),
            Opts = Extra#{beep => true, terminators => <<"#">>, max_secs => 20},
            _ = spawn(fun() ->
                Test !
                    {recorded, chappe_mrf:record(Ep, Path, Opts), ?REC:now_ms()}
            end),
            Key =
                receive
                    {chappe_mrf, Ep, {dtmf, <<"#">>}} -> ?REC:now_ms()
                after 30000 -> none
                end,
            {Recorded, Done} =
                receive
                    {recorded, Res, At} -> {Res, At}
                after 30000 -> {none, none}
                end,
            %% the file as FreeSWITCH wrote it, before the store moves it
            File = ?REC:settled_wav(Local),
            #{
                recorded => Recorded,
                key_to_end_ms =>
                    case {Key, Done} of
                        {K, D} when is_integer(K), is_integer(D) -> D - K;
                        _ -> {Key, Done}
                    end,
                file => File,
                played => chappe_mrf:play(Ep, Path),
                adopted => chappe_mrf_store:adopt(Path, <<"svc-vm">>, #{})
            }
        end
    ),
    #{during := During, a := #{rec := Rec}} = R,
    ct:log("~p", [maps:without([file], During)]),
    ?CALL:check(
        [
            {recorded, want(ok, maps:get(recorded, During))},
            {ended_by_key_ms, within(maps:get(key_to_end_ms, During), 0, 1000)},
            {played, want(ok, maps:get(played, During))},
            {adopted, ok_of(maps:get(adopted, During))}
        ] ++
            file_checks(maps:get(file, During), Want) ++
            caller_checks(Rec, rate(Codec))
    ),
    clean().

%% The message as stored: Want Hz, one channel, and from 300 ms in to
%% 500 ms before its end (the # goes out as telephone-event in place of
%% audio), 3 s at least, the caller's audio in band, above the floor,
%% with no dropout.
file_checks({Rate, Ch, Chans}, Want) ->
    [{file_rate, ?REC:want_rate(Rate, Want)}, {file_channels, want(1, Ch)}] ++
        case Chans of
            [S] when Rate =:= Want, length(S) > 3800 * Rate div 1000 ->
                Inside = ?PIN:from(
                    S, Rate, 300, length(S) * 1000 div Rate - 800
                ),
                heard(file, Inside, Rate, ?REC:mark(a), []);
            _ ->
                [{file, {error, {samples, [length(C) || C <- Chans]}}}]
        end.

%% What the caller heard (Rec at Rate): the beep (1000 Hz alone, 300 to
%% 800 ms), then its message played back, in band, above the floor, with
%% no dropout.
caller_checks(Rec, Rate) ->
    case present(Rec, Rate, 1000) of
        [{B0, B1}, {P0, P1} | _] ->
            Beep = ?PIN:from(Rec, Rate, B0, B1 - B0),
            [{_, Hi}] = chappe_mix_test_tone:levels(Beep, [2500], Rate),
            [
                {beep_ms, ?REC:yes(B1 - B0 >= 300 andalso B1 - B0 =< 800)},
                {beep_alone, ?REC:yes(Hi < ?PRESENT)}
            ] ++
                case P1 - P0 of
                    Len when Len >= 3000 ->
                        heard(
                            playback,
                            ?PIN:from(Rec, Rate, P0 + 300, Len - 600),
                            Rate,
                            ?REC:mark(a),
                            []
                        );
                    Len ->
                        [{playback, {error, {too_short_ms, Len}}}]
                end;
        Segs ->
            [{beep_then_playback, {error, {heard_at_ms, Segs}}}]
    end.

%% ---- judging ----

%% What, a span of a recording (S at Rate) that should carry the probe
%% and Mark from end to end: the probe's whole band at 16 kHz (6 dB,
%% beside the marker) or its narrow tones at 8 kHz, its 1000 Hz above
%% the floor, Mark heard and Others not, and no dropout over ?GAP_MS.
heard(What, S, Rate, Mark, Others) ->
    [
        {{What, in_band}, in_band(Rate, S)},
        {{What, level}, level(S, Rate)},
        {{What, marks}, ?REC:marks(S, Rate, [Mark], Others)},
        {{What, gaps}, gaps(S, Rate)}
    ].

in_band(_Rate, []) ->
    {error, nothing_heard};
in_band(?RATE, S) ->
    ?REC:stored_band(?RATE, S);
in_band(Rate, S) ->
    ?PIN:judge(8000, Rate, S).

level([], _Rate) ->
    {error, nothing_heard};
level(S, Rate) ->
    case ?REC:mark_level(S, Rate, 1000) of
        L when L >= ?LEVEL_FLOOR -> ok;
        L -> {error, {level_db, L}}
    end.

gaps([], _Rate) ->
    {error, nothing_heard};
gaps(S, Rate) ->
    case chappe_mix_test_tone:wav_gaps(S, Rate, ?GAP_MS) of
        [] -> ok;
        Gaps -> {error, {gaps, Gaps}}
    end.

%% Where the music is in Rec (at Rate): the 50 ms windows its marker Music
%% is heard in (above -35 dBFS) and the markers of Not are not (below -45
%% dBFS, the level chappe_mrf_record_hd_live_SUITE takes as absent), runs
%% under 300 ms apart merged. Neither the probe nor a party's marker holds
%% Music, but a party's audio a codec garbles (Opus on a loaded host,
%% clipped at full scale) puts energy in every bin, Music's too; it still
%% carries its own marker, and the music never does: on a B2B call the
%% holder, in Not, is blocked while the music plays. On FreeSWITCH only
%% the music plays while the caller is held, and Not is empty. Runs shorter
%% than ?MUSIC_MIN_MS are left out: the music is a continuous tone that
%% lasts seconds, while Opus turns A's probe (1000 and 2500 Hz) into a
%% 1500 Hz difference tone that fills a single window now and then, with
%% A's marker gone from that window too. Music that went on after the
%% resume would still show as a run of its own.
music_in(Rec, Rate, Music, Not) ->
    Segs = ?PIN:segments_where(
        Rec,
        Rate,
        fun(W) ->
            [{_, M} | Ls] = chappe_mix_test_tone:levels(W, [Music | Not], Rate),
            M > ?PRESENT andalso lists:all(fun({_, L}) -> L < ?ABSENT end, Ls)
        end,
        ?WINDOW_MS,
        300
    ),
    [S || {From, To} = S <- Segs, To - From >= ?MUSIC_MIN_MS].

%% Where Freq is heard in Rec (at Rate): [{FromMs, ToMs}] of the 50 ms
%% windows above -35 dBFS, runs under 300 ms apart merged. Every tone of
%% the suite is a whole number of cycles in 50 ms, so the bins do not
%% leak into each other.
present(Rec, Rate, Freq) ->
    ?PIN:segments(Rec, Rate, Freq, ?WINDOW_MS, 300).

%% Digit's first telephone-event packet (pjsua's stream logs it), in ms
%% of the phone's recording, which starts at its first media update
sent_at(Log, Digit) ->
    case
        {
            ?CALL:stamp(Log, <<"Audio updated, stream #0">>),
            ?CALL:stamp(Log, <<"Sending DTMF digit id ", Digit/binary>>)
        }
    of
        {{ok, T0}, {ok, T1}} -> {ok, ?CALL:since(T0, T1)};
        Got -> {error, Got}
    end.

%% The bodies of the messages a pjsua log shows (Way: TX or RX, What:
%% Request msg INVITE or Response msg 200/INVITE), one per CSeq, in order
invites(Log, Way, What) ->
    Re =
        <<Way/binary, " [0-9]+ bytes \\Q", What/binary,
            "\\E/cseq=([0-9]+)[^\\n]*\\n(.*?)--end msg--">>,
    case re:run(Log, Re, [global, dotall, {capture, all_but_first, binary}]) of
        {match, Ms} ->
            lists:ukeysort(1, [{binary_to_integer(C), B} || [C, B] <- Ms]);
        nomatch ->
            []
    end.

nth_sdp(Msgs, N) when length(Msgs) >= N ->
    element(2, lists:nth(N, Msgs));
nth_sdp(_Msgs, _N) ->
    <<>>.

%% Ms from Min to Max (an earlier event, a negative one, fails as a late
%% one does)
within(Ms, Min, Max) when is_integer(Ms), Ms >= Min, Ms =< Max -> ok;
within(Ms, Min, Max) -> {error, {ms, Ms, from, Min, to, Max}}.

want(V, V) -> ok;
want(_Want, Got) -> {error, {got, Got}}.

ok_of(ok) -> ok;
ok_of({ok, _}) -> ok;
ok_of(Other) -> {error, Other}.

%% ---- the calls ----

%% Phone Name on Codec, playing its probe and marker for the whole call
phone(Config, Name, Codec, Extra) ->
    ?REC:phone(Config, Name, Codec, rate(Codec), Extra).

rate("PCMU") -> 8000;
rate(_) -> ?RATE.

%% Every INVITE goes to the IVR on fs1 (chappe_mrf_call_hd_live_SUITE's,
%% whose handler owns the endpoint and passes its events on), which tells
%% the case its endpoint ({ivr_endpoint, Ep}); tracked for clear/0.
ivr() ->
    ivr(#{}).

%% the same with Extra options of connect_caller/3
ivr(Extra) ->
    tracked(fun() -> ?CALL:ivr(?REC:told(self()), Extra) end).

%% Every INVITE a B2B call to b with Opts, tracked for clear/0.
b2b(Opts) ->
    tracked(fun() -> ?CALL:b2b(Opts) end).

%% the digits the endpoint's owner got, in order
digits(Ep) ->
    receive
        {chappe_mrf, Ep, {dtmf, D}} -> [D | digits(Ep)]
    after 1000 -> []
    end.

%% No rtpengine call and no FreeSWITCH channel left.
clean() ->
    Empty = #{rtpe => 0, fs1 => 0, fs2 => 0},
    ?assertEqual(Empty, ?CALL:left(Empty)).

%% ---- the media ----

%% The prompts and the music, in the shared /media.
write_media(Media) ->
    _ = ?HD:wav(Media, "svc-prompt.wav", ?REC:probe(?PROMPT_SECS), ?RATE),
    _ = ?HD:wav(
        Media,
        "svc-after-hold.wav",
        chappe_mix_test_tone:tone(?AFTER_MARK, 5000, 3 * ?RATE, ?RATE),
        ?RATE
    ),
    _ = ?HD:wav(Media, "svc-music.wav", music(?RATE, 4, ?MUSIC_MARK), ?RATE),
    ok.

%% Secs of the music at Rate: the probe's tones that Rate carries (all
%% four from 16 kHz up, 1000 and 2500 Hz at 8 kHz), 5000 of amplitude
%% each, and Mark. One second, a whole number of cycles of each tone,
%% repeated: the file loops with no seam.
music(Rate, Secs, Mark) ->
    Tones = [F || F <- [1000, 2500, 5000, 6000], F < Rate div 2 - 500],
    Second = lists:foldl(
        fun(Tone, Acc) -> lists:zipwith(fun erlang:'+'/2, Tone, Acc) end,
        chappe_mix_test_tone:tone(Mark, ?MARK_AMP, Rate, Rate),
        [chappe_mix_test_tone:tone(F, 5000, Rate, Rate) || F <- Tones]
    ),
    lists:append(lists:duplicate(Secs, Second)).
