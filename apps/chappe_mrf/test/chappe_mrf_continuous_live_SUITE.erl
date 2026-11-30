%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% One continuous call against the real lab (make interop-mrf), the way a
%% user lives it, with pjsua phones (apps/chappe_sip/interop/pjsua/hd.sh):
%%
%%   1. an HD caller (a) calls the IVR (connect_caller/3 on fs1), hears
%%      the 16 kHz prompt and, on native, enters the PIN (hd.sh -D);
%%   2. the IVR joins it to a 16 kHz room (join/3 with the call and, on
%%      native, its endpoint and the PIN);
%%   3. a REFER to the room's URI adds a second HD phone (callee) by
%%      dial-out, the room's policy allowing it;
%%   4. a PCMU phone (c) dials in;
%%   5. a supervisor (d) dials in muted, whisper/3 sends it to the first
%%      caller, and it is unmuted;
%%   6. SIPREC to chappe's recording server in this node records the
%%      first caller's call from the IVR on;
%%   7. a REFER with method=BYE removes the PCMU member.
%%
%% The room is made without a backend option: the conference_backend
%% setting picks native or fs, so the fs case proves the switch with the
%% same options. The fs case skips the PIN, which a call enters on the
%% IVR's own endpoint on native only.
%%
%% The first caller and the callee play the 16 kHz band probe with a
%% marker of their own (700 and 1300 Hz), the PCMU member its marker
%% alone (450 Hz) and the supervisor its own (1150 Hz); the prompt is
%% the probe with 1700 Hz. Each recording maps to the clock by the first
%% audio it hears. The checks: the prompt's band; the band both ways
%% between the HD pair after each change; the supervisor's marker in the
%% first caller's audio only, once whispered, while the supervisor hears
%% the room; the PCMU member heard and hearing; one recording session
%% whose caller stream has no gap over 200 ms, nor audio lost at the
%% handoff, the REFER add and the BYE; the roster (conference-info) after
%% each change; and the room, rtpengine, fs1 and chappe_mrf's endpoints
%% back to nothing at the end. The setup, the phones and the checks are
%% those of chappe_mrf_live_SUITE, chappe_mrf_hd_live_SUITE,
%% chappe_mrf_pin_live_SUITE, chappe_mrf_call_hd_live_SUITE and
%% chappe_mrf_record_hd_live_SUITE.
%%
%% continuous_pcmu_first is the same flow for a caller that lists PCMU
%% before G.722, answered G.722 by an IVR that prefers wideband; it is
%% skipped until chappe_sip_sdp:prefer_wideband/1 exists.
%% Skipped unless MRF=1 (apps/chappe_mrf/test/e2e.sh) and docker runs.
-module(chappe_mrf_continuous_live_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([continuous_native_g722/1, continuous_native_opus/1]).
-export([continuous_fs/1, continuous_pcmu_first/1]).

-define(HD, chappe_mrf_hd_live_SUITE).
-define(PIN, chappe_mrf_pin_live_SUITE).
-define(CALL, chappe_mrf_call_hd_live_SUITE).
-define(REC, chappe_mrf_record_hd_live_SUITE).
-define(UA, chappe_mrf_live_ua).
-define(RATE, 16000).
-define(PIN_CODE, "4321").
-define(PROMPT, <<"/media/cont-prompt.wav">>).
%% the markers of the prompt, the PCMU member and the supervisor; the
%% first caller's and the callee's are chappe_mrf_record_hd_live_SUITE's
%% mark(a) and mark(b). None of them, nor their harmonics, falls on a
%% tone or an alias bin of the probe.
-define(PROMPT_MARK, 1700).
-define(PCMU_MARK, 450).
-define(SUP_MARK, 1150).
-define(MARK_AMP, 3000).
%% each phase lasts this long at least, so that a window of 2 s from 1.5
%% s in, and the recording's lost/3 around a change, fit in it
-define(PHASE_MS, 5500).
%% one digit as pjsua sends it: 200 ms of events, then two more end
%% packets 20 ms apart
-define(DIGIT_MS, 240).

all() ->
    [
        continuous_native_g722,
        continuous_native_opus,
        continuous_fs,
        continuous_pcmu_first
    ].

init_per_suite(Config) ->
    case ?REC:init_per_suite(Config) of
        {skip, _} = Skip ->
            Skip;
        Config1 ->
            Prompt = lists:zipwith(
                fun erlang:'+'/2, ?REC:probe(4), tone(?PROMPT_MARK, 4, ?RATE)
            ),
            _ = ?HD:wav(
                ?config(media, Config1), "cont-prompt.wav", Prompt, ?RATE
            ),
            Config1
    end.

end_per_suite(Config) ->
    ?REC:end_per_suite(Config).

init_per_testcase(continuous_pcmu_first = Case, Config) ->
    _ = code:ensure_loaded(chappe_sip_sdp),
    case erlang:function_exported(chappe_sip_sdp, prefer_wideband, 1) of
        true ->
            ?REC:init_per_testcase(Case, Config);
        false ->
            {skip,
                "needs chappe_sip_sdp:prefer_wideband/1 and the "
                "prefer_wideband option of connect_caller/3"}
    end;
init_per_testcase(Case, Config) ->
    ?REC:init_per_testcase(Case, Config).

%% the phones a failed case left running, and the setting
end_per_testcase(Case, Config) ->
    _ = [
        os:cmd("docker rm -f " ++ ?HD:container(N) ++ " >/dev/null 2>&1")
     || N <- [callee, d]
    ],
    _ = application:unset_env(chappe_mrf, conference_backend),
    ?REC:end_per_testcase(Case, Config).

%% ---- cases ----

%% A G.722 caller through the whole flow in a native 16 kHz room.
continuous_native_g722(Config) ->
    continuous(Config, #{
        name => <<"cont-g722">>, backend => native, codec => "G722"
    }).

%% The same for an Opus caller.
continuous_native_opus(Config) ->
    continuous(Config, #{
        name => <<"cont-opus">>, backend => native, codec => "opus"
    }).

%% The same on a room the setting sends to FreeSWITCH (fs1's wideband
%% profile), with the same options, and no PIN.
continuous_fs(Config) ->
    continuous(Config, #{name => <<"cont-fs">>, backend => fs, codec => "G722"}).

%% A caller that lists PCMU before G.722: the IVR prefers wideband, so the
%% caller is answered G.722 and the flow keeps the band.
continuous_pcmu_first(Config) ->
    R = continuous(Config, #{
        name => <<"cont-nb-first">>,
        backend => native,
        codec => "PCMU,G722",
        ivr => #{prefer_wideband => true}
    }),
    ?CALL:same_codec(R, [a], <<"G722">>).

%% ---- the flow ----

continuous(Config, #{name := Name, backend := Backend, codec := Codec} = Case) ->
    Test = self(),
    ok = chappe_sip:refer(fun chappe_mrf:focus_refer/2),
    ok = chappe_sip:event_package(
        <<"conference">>, fun chappe_mrf:focus_subscribe/2
    ),
    ok = application:set_env(chappe_mrf, conference_backend, Backend),
    {ok, Conf} = chappe_mrf:conference(Name, room_opts()),
    ok = wait_clean(Conf, 80),
    #{backend := Backend, entity := Entity} = chappe_mrf_conf:info(Conf),
    ?assert(lists:member(Name, maps:get(Backend, chappe_mrf:rooms()))),
    W = ?UA:subscribe(?config(sip_port, Config), Entity, []),
    Room = #{conf => Conf, entity => Entity, watcher => W},
    Route = fun(Req, Res) -> route(Test, Conf, Case, Req, Res) end,
    A = ?REC:phone(Config, a, Codec, ?RATE, #{
        dur => 80, dtmf => [{15, ?PIN_CODE} || Backend =:= native]
    }),
    R = ?CALL:run(
        Config,
        [{a, A, <<"ivr">>}],
        ?REC:with_srs(Route, #{}),
        fun(B2b) -> flow(Config, Room, Backend, B2b) end
    ),
    ok = ?UA:stop(W),
    %% the room empty, and rtpengine, fs1 and chappe_mrf's endpoints with
    %% nothing of the call
    Left = ?PIN:settled(Conf, clean()),
    ct:log("the lab at the end ~p", [Left]),
    ok = chappe_mrf_conf:stop(Conf),
    Rs = ?REC:recording(),
    #{during := During} = R,
    ?CALL:check(
        maps:get(checks, During) ++
            audio_checks(During, recordings(Config, R)) ++
            recording_checks(Rs, During, digits(maps:get(log, maps:get(a, R))))
    ),
    R.

%% Options both backends take, each leaving the other's alone: native at
%% 16 kHz with the callers and the mixer on the host, its dial-outs from
%% an endpoint on fs1; fs on fs1's wideband profile, each caller bridged
%% to the node through rtpengine, its dial-outs by mod_conference. A
%% focus room whose policy takes a REFER that adds or removes a party.
room_opts() ->
    #{
        rate => ?RATE,
        anchor_params => #{b => ?CALL:host()},
        endpoint_params => #{
            offer => #{direction => [<<"host">>, <<"docker">>]},
            answer => #{direction => [<<"docker">>, <<"host">>]}
        },
        dial_endpoint => #{node => fs1},
        node => fs1,
        profile => <<"wideband">>,
        bridge => #{anchor_params => ?HD:to_fs()},
        focus => true,
        refer_policy => fun(#{action := Action}) ->
            Action =:= add orelse Action =:= remove
        end,
        dial_profile => <<"mrf">>,
        dial_timeout => 15000
    }.

%% sip:ivr@ goes to the IVR, which tells the case its endpoint;
%% sip:sup@ joins the room muted, as the supervisor; anything else joins
%% it
route(Test, Conf, Case, Req, Res) ->
    case chappe_sip_req:uri(Req) of
        <<"sip:ivr@", _/binary>> ->
            ?CALL:in_ivr(
                Test, Req, Res, ?REC:told(Test), maps:get(ivr, Case, #{})
            );
        <<"sip:sup@", _/binary>> ->
            Test !
                {joined, sup,
                    chappe_mrf_conf:join(Conf, {call, Req, Res}, #{
                        name => <<"supervisor">>, mute => true
                    })};
        _ ->
            Test !
                {joined, room,
                    chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})}
    end.

%% In the case's process, once the first caller is on the IVR: the steps,
%% each change's time on the clock and the checks made on the way.
flow(Config, #{conf := Conf, entity := E, watcher := W}, Backend, B2b) ->
    Dir = ?config(priv_dir, Config),
    Ep = ?REC:ivr_endpoint(),
    {Started, _Rec} = ?REC:start_siprec(Config, B2b),
    %% 1, 2: the prompt, then the room (the PIN on native)
    TPrompt = now_ms(),
    Played = chappe_mrf:play(Ep, ?PROMPT),
    {ok, MA} = join_caller(Conf, B2b, Ep, Backend),
    TMove = now_ms(),
    InA = roster(W, E, MA, <<"<status>connected</status>">>),
    timer:sleep(2000),
    %% 3: the REFER adds the callee
    {MB, TAdd, CalleeP, Added} = refer_add(Config, Conf, E),
    InB = roster(W, E, MB, <<"<joining-method>dialed-out</joining-method>">>),
    timer:sleep(?PHASE_MS),
    %% 4: the PCMU member dials in
    CP = ?HD:pjsua(
        Config,
        c,
        #{
            codec => "PCMU",
            rate => 8000,
            play => ?HD:wav(
                Dir, "c-mark.wav", tone(?PCMU_MARK, 40, 8000), 8000
            ),
            dur => 30,
            contact => "127.0.0.1"
        },
        ?HD:target(Config, <<"room">>)
    ),
    {ok, MC} = joined(room),
    TC = now_ms(),
    InC = roster(W, E, MC, <<"<status>connected</status>">>),
    timer:sleep(?PHASE_MS),
    %% 5: the supervisor, muted, whispers to the first caller
    DP = ?HD:pjsua(
        Config,
        d,
        #{
            codec => "G722",
            rate => ?RATE,
            play => ?HD:wav(
                Dir, "d-mark.wav", tone(?SUP_MARK, 40, ?RATE), ?RATE
            ),
            dur => 30,
            contact => "127.0.0.1"
        },
        ?HD:target(Config, <<"sup">>)
    ),
    {ok, MD} = joined(sup),
    TD = now_ms(),
    InD = roster(W, E, MD, <<"<status>muted-via-focus</status>">>),
    Whisper = chappe_mrf:whisper(Conf, MD, MA),
    Unmute = chappe_mrf_conf:unmute(Conf, MD),
    TW = now_ms(),
    Unmuted = roster(W, E, MD, <<"<status>connected</status>">>),
    timer:sleep(?PHASE_MS),
    %% 7: a REFER with method=BYE removes the PCMU member
    {ok, ByeId, _} = chappe_sip_refer:send(
        E,
        #{uri => <<E/binary, ";member=", MC/binary>>, method => <<"BYE">>},
        #{}
    ),
    Bye = ?HD:refer_final(ByeId),
    TBye = now_ms(),
    Booted = roster(
        W, E, MC, <<"<disconnection-method>booted</disconnection-method>">>
    ),
    timer:sleep(?PHASE_MS),
    Members = [Id || #{id := Id} <- chappe_mrf_conf:members(Conf)],
    %% everyone leaves: the calls end, and the recording with the first
    %% caller's; the callee, which answered, would wait out twice its
    %% duration
    _ = [chappe_mrf_conf:leave(Conf, Id) || Id <- Members],
    timer:sleep(1000),
    _ = os:cmd("docker rm -f " ++ ?HD:container(callee) ++ " >/dev/null 2>&1"),
    [?HD:wait_pjsua(P, 90000) || P <- [CalleeP, CP, DP]],
    Flow = #{
        members => #{a => MA, callee => MB, c => MC, d => MD},
        t => #{
            prompt => TPrompt,
            move => TMove,
            add => TAdd,
            c => TC,
            d => TD,
            w => TW,
            bye => TBye
        },
        checks => [
            {siprec_started, ?REC:ok_of(Started)},
            {prompt_played, Played},
            {refer_add, final(Added)},
            {whisper, Whisper},
            {unmute, Unmute},
            {refer_bye, final(Bye)},
            {members_left, same_set(Members, [MA, MB, MD])},
            {{roster, a_in}, InA},
            {{roster, callee_dialed_out}, InB},
            {{roster, pcmu_in}, InC},
            {{roster, supervisor_muted}, InD},
            {{roster, supervisor_unmuted}, Unmuted},
            {{roster, pcmu_booted}, Booted}
        ]
    },
    %% in the log even when the lab check after the call fails
    ct:log("the flow ~p", [Flow]),
    Flow.

%% the first caller into the room: on native it enters the PIN on the
%% IVR's endpoint (the prompt asks for it in 520 Hz), and the call moves
join_caller(Conf, B2b, Ep, native) ->
    chappe_mrf_conf:join(Conf, B2b, #{
        name => <<"caller">>,
        pin => ?PIN_CODE,
        endpoint => Ep,
        pin_prompt => <<"/media/pin.wav">>,
        pin_timeout => 12000
    });
join_caller(Conf, B2b, _Ep, fs) ->
    chappe_mrf_conf:join(Conf, B2b, #{name => <<"caller">>}).

%% The callee, a G.722 phone on the lab's network where fs1 reaches it
%% by its container name, brought in by a REFER to the room's URI from
%% this node: {Member, when the final NOTIFY came, its pjsua, that
%% NOTIFY's status}.
refer_add(Config, Conf, E) ->
    Name = ?HD:container(callee),
    Opts = ?REC:phone(Config, b, "G722", ?RATE, #{
        dur => 55, net => ?HD:lab_network(Config)
    }),
    P = ?HD:pjsua(Config, callee, Opts, none),
    ok = ?HD:running(Name, 20),
    {Sip, _} = ?HD:ports(callee),
    Party = iolist_to_binary([
        "sip:", Name, "@", Name, ":", integer_to_list(Sip)
    ]),
    {ok, Id, #{status := 200}} = chappe_sip_refer:send(E, Party, #{}),
    Final = ?HD:refer_final(Id),
    T = now_ms(),
    [M] = [
        M
     || #{id := M, uri := U} <- chappe_mrf_conf:members(Conf), U =:= Party
    ],
    {M, T, P, Final}.

joined(Way) ->
    receive
        {joined, Way, R} -> R
    after 40000 -> ct:fail({no_join, Way})
    end.

%% ---- what the phones heard ----

recordings(Config, R) ->
    Dir = ?config(priv_dir, Config),
    Rec = fun(N) -> ?HD:wav_samples(filename:join(Dir, N ++ ".wav")) end,
    #{
        a => maps:get(rec, maps:get(a, R)),
        callee => Rec("callee"),
        c => Rec("c"),
        d => Rec("d")
    }.

%% Each recording on the clock by the first audio it heard: the first
%% caller's prompt, then the room's first audio at the callee's add; the
%% callee's, the PCMU member's and the supervisor's first audio of the
%% room at their own join. Each phase is judged 1.5 s in, for 2 s.
audio_checks(#{t := T}, #{a := RecA, callee := RecB, c := RecC, d := RecD}) ->
    #{add := TAdd, c := TC, d := TD, w := TW, bye := TBye} = T,
    case
        {
            ?PIN:segments(RecA, ?RATE, 1000),
            onset(RecB, ?RATE, TAdd),
            onset(RecC, 8000, TC),
            onset(RecD, ?RATE, TD)
        }
    of
        {[{P0, _}, _ | _] = Segs, {ok, B}, {ok, C}, {ok, D}} ->
            {R0, _} = lists:last(Segs),
            A = {R0, TAdd},
            In = fun(Rec, Rate, Anchor, From) ->
                window(Rec, Rate, Anchor, From + 1500, 2000)
            end,
            Phases = [
                {added, TAdd}, {with_pcmu, TC}, {whisper, TW}, {after_bye, TBye}
            ],
            [
                {prompt_band,
                    ?REC:stored_band(
                        ?RATE, ?PIN:from(RecA, ?RATE, P0 + 500, 2500)
                    )}
            ] ++
                lists:append([
                    [
                        {
                            {Ph, a_to_callee},
                            ?REC:stored_band(?RATE, In(RecB, ?RATE, B, At))
                        },
                        {
                            {Ph, callee_to_a},
                            ?REC:stored_band(?RATE, In(RecA, ?RATE, A, At))
                        }
                    ]
                 || {Ph, At} <- Phases
                ]) ++
                [
                    {pcmu_heard_by_a,
                        ?REC:marks(
                            In(RecA, ?RATE, A, TC), ?RATE, [?PCMU_MARK], []
                        )},
                    {pcmu_heard_by_callee,
                        ?REC:marks(
                            In(RecB, ?RATE, B, TC), ?RATE, [?PCMU_MARK], []
                        )},
                    {pcmu_hears,
                        ?PIN:judge(?RATE, 8000, In(RecC, 8000, C, TC))},
                    {pcmu_gone,
                        ?REC:marks(In(RecA, ?RATE, A, TBye), ?RATE, [], [
                            ?PCMU_MARK
                        ])},
                    {whisper_heard_by_a,
                        ?REC:marks(
                            In(RecA, ?RATE, A, TW), ?RATE, [?SUP_MARK], []
                        )},
                    {whisper_not_before,
                        ?REC:marks(
                            window(RecA, ?RATE, A, TAdd, TW - TAdd - 500),
                            ?RATE,
                            [],
                            [?SUP_MARK]
                        )},
                    {whisper_not_to_callee,
                        ?REC:marks(RecB, ?RATE, [], [?SUP_MARK])},
                    {whisper_not_to_pcmu,
                        ?REC:marks(RecC, 8000, [], [?SUP_MARK])},
                    %% and the whisper takes nothing else from it: it
                    %% still hears both callers
                    {pcmu_hears_room_in_whisper,
                        ?REC:marks(
                            In(RecC, 8000, C, TW),
                            8000,
                            [?REC:mark(a), ?REC:mark(b)],
                            []
                        )},
                    {supervisor_hears_room,
                        ?REC:marks(
                            In(RecD, ?RATE, D, TW),
                            ?RATE,
                            [?REC:mark(a), ?REC:mark(b)],
                            []
                        )}
                ];
        Anchors ->
            [{anchors, {error, Anchors}}]
    end.

%% where in Rec (at Rate) the first audio came, as the clock's T
onset(Rec, Rate, T) ->
    case ?HD:heard_at(Rec, Rate) of
        none -> {error, nothing_heard};
        Ms -> {ok, {Ms, T}}
    end.

%% Len ms of Rec from the clock's At, Rec's Ms being the clock's T
window(Rec, Rate, {Ms, T}, At, Len) ->
    ?PIN:from(Rec, Rate, max(0, Ms + At - T), Len).

%% The SIPREC of the first caller's call: one session; its own stream,
%% wideband, never silent over 200 ms, and no audio lost at the handoff
%% to the room, the REFER add and the BYE. The caller's digits (Digits)
%% are not audio it sent: what the stream lacks then is not lost.
recording_checks(
    Rs, #{t := #{move := TMove, add := TAdd, bye := TBye}}, Digits
) ->
    ct:log("the caller's digits, from the handoff: ~w", [
        [{A - TMove, B - TMove} || {A, B} <- Digits]
    ]),
    _ = [
        ct:log(
            "stream ~s: ms of audio written per second, from 5 s before "
            "the handoff~n~w",
            [L, per_second(W, Rate, TMove - 5000)]
        )
     || #{label := L, rate := Rate, writes := W} <- ?REC:streams(Rs)
    ],
    [{one_session, ?REC:one_session(Rs)}] ++
        case ?REC:streams(Rs) of
            [#{rate := Rate, samples := S, writes := W} | _] ->
                Lost = [
                    {At, ?REC:lost_ms(W, Rate, T, Digits)}
                 || {At, T} <- [{handoff, TMove}, {add, TAdd}, {bye, TBye}]
                ],
                ct:log("stream 1: lost ms (digits aside) ~p", [Lost]),
                [
                    {{s1, rate}, ?REC:want_rate(Rate, ?RATE)},
                    {{s1, silence}, ?REC:silence(S, Rate, ?REC:mark(a))},
                    {{s1, lost_at_handoff}, ?REC:lost(W, Rate, TMove, Digits)},
                    {{s1, lost_at_add}, ?REC:lost(W, Rate, TAdd, Digits)},
                    {{s1, lost_at_bye}, ?REC:lost(W, Rate, TBye, Digits)}
                ];
            Ss ->
                [{streams, {error, Ss}}]
        end ++
        [{store_closed, ?REC:closed(Rs)}].

%% The caller's RFC 4733 digits on the case's clock, from its pjsua log:
%% [{From, To}] of each digit, from the `Sending DTMF digit id' line its
%% stream logs as the digit starts, to the next digit of the run or, for
%% the last one, as long as the one before took (?DIGIT_MS alone). While
%% a digit runs the phone sends events, then its repeated end packets,
%% and no audio.
digits(Log) ->
    Starts =
        case
            re:run(
                Log,
                <<
                    "(?m)^([0-9]{2}):([0-9]{2}):([0-9]{2})\\.([0-9]{3}) "
                    ".*Sending DTMF digit id"
                >>,
                [global, {capture, all_but_first, list}]
            )
        of
            {match, Ms} ->
                lists:sort([
                    on_clock(((H * 60 + M) * 60 + S) * 1000 + Ms1)
                 || [H, M, S, Ms1] <- [
                        [list_to_integer(X) || X <- Stamp]
                     || Stamp <- Ms
                    ]
                ]);
            nomatch ->
                []
        end,
    spans(Starts, ?DIGIT_MS).

spans([A, B | Rest], _Last) when B - A < 1000 ->
    [{A, B} | spans([B | Rest], B - A)];
spans([A | Rest], Last) ->
    [{A, A + Last} | spans(Rest, ?DIGIT_MS)];
spans([], _Last) ->
    [].

%% a pjsua log's ms of the day (UTC, the container's clock) on the case's
%% monotonic clock: the latest such time not past 12 h from now
on_clock(DayMs) ->
    Now = erlang:system_time(millisecond),
    Wall = Now - Now rem 86400000 + DayMs,
    Near =
        case Wall - Now > 43200000 of
            true -> Wall - 86400000;
            false -> Wall
        end,
    Near - erlang:time_offset(millisecond).

%% the ms of audio a stream's writes ({Ms, Bytes} of 16-bit mono at
%% Rate) carry in each second of the clock from From on
per_second(Writes, Rate, From) ->
    Secs = lists:foldl(
        fun
            ({At, Bytes}, Acc) when At >= From ->
                K = (At - From) div 1000,
                Acc#{K => maps:get(K, Acc, 0) + Bytes * 500 div Rate};
            (_, Acc) ->
                Acc
        end,
        #{},
        Writes
    ),
    [
        maps:get(K, Secs, 0)
     || K <- lists:seq(0, lists:max([0 | maps:keys(Secs)]))
    ].

%% ---- the roster ----

%% A conference-info document from watcher W whose endpoint for member Id
%% of the room E holds Part, within 10 s: ok, or why not. The documents
%% before it are read and dropped.
roster(W, E, Id, Part) ->
    Ep = <<"<endpoint entity=\"", E/binary, ";member=", Id/binary, "\"">>,
    receive
        {ua, W, {conference, Body}} ->
            case binary:split(Body, Ep) of
                [_, Rest] ->
                    [El | _] = binary:split(Rest, <<"</endpoint>">>),
                    case ?HD:has(El, Part) of
                        true -> ok;
                        false -> roster(W, E, Id, Part)
                    end;
                [_] ->
                    roster(W, E, Id, Part)
            end;
        {ua, W, _Other} ->
            roster(W, E, Id, Part)
    after 10000 -> {error, {no_roster, Id, Part}}
    end.

%% ---- helpers ----

%% The room and the lab with nothing in them, waited for (every 500 ms,
%% N times): an endpoint of a case before lingers 30 s after its call.
wait_clean(Conf, 0) ->
    ct:fail({lab_not_clean, ?PIN:baseline(Conf)});
wait_clean(Conf, N) ->
    case
        maps:remove(codecs, ?PIN:baseline(Conf)) =:=
            maps:remove(codecs, clean())
    of
        true ->
            ok;
        false ->
            timer:sleep(500),
            wait_clean(Conf, N - 1)
    end.

%% the lab and the room with nothing in them
clean() ->
    #{
        rtpe => 0,
        fs1 => 0,
        endpoints => 0,
        legs => 0,
        members => 0,
        codecs => #{}
    }.

final(200) -> ok;
final(St) -> {error, St}.

same_set(A, B) ->
    case lists:sort(A) =:= lists:sort(B) of
        true -> ok;
        false -> {error, {members, A}}
    end.

tone(Freq, Secs, Rate) ->
    chappe_mix_test_tone:tone(Freq, ?MARK_AMP, Secs * Rate, Rate).

now_ms() ->
    ?REC:now_ms().
