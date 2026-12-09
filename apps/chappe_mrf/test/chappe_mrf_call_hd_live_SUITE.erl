%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% HD on two-party calls against the real lab (make interop-mrf): pjsua
%% phones (apps/chappe_sip/interop/pjsua/hd.sh) on a B2BUA call, direct or
%% anchored in rtpengine 26.3, each playing the 16 kHz band probe (its
%% narrow band tones at 8 kHz) for the whole call and recording what it
%% hears. G.722 and Opus phones hear each other with the whole band, PCMU
%% ones at 1000 and 2500 Hz; the G.722 stream rtpengine receives runs on
%% the 8000 RTP clock of RFC 3551 though its audio is 16 kHz. rtpengine
%% converts Opus to G.722 with the whole band (G.722 to Opus only
%% narrowband, a limit of rtpengine 26.3), an HD phone talks to a
%% PCMU-only one, a WebRTC-style leg (ICE, DTLS-SRTP, Opus) to a plain
%% Opus phone. A phone that lists PCMU before G.722 keeps PCMU on a plain
%% call and is answered G.722 by a 16 kHz room. Holds
%% and resumes from either side (hd.sh -A) leave each phone on its codec
%% and its band. A caller moved to another party (the IVR's bridge to a
%% phone or onto a FreeSWITCH endpoint, replace_b/3, a blind transfer by
%% REFER) sees no re-INVITE and keeps the codec it was answered with:
%% when the new party takes another one, rtpengine converts. A caller
%% moved into a 16 kHz room holds and resumes, and is answered its codec
%% again; with hold_music, its hold plays no music into the room. Each
%% case leaves rtpengine and FreeSWITCH as it found them. The
%% setup is chappe_mrf_live_SUITE's, the phones and the checks
%% chappe_mrf_hd_live_SUITE's and chappe_mrf_pin_live_SUITE's.
%% Skipped unless MRF=1 (apps/chappe_mrf/test/e2e.sh) and docker runs.
-module(chappe_mrf_call_hd_live_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([direct_g722/1, anchored_g722/1, anchored_opus/1, anchored_pcmu/1]).
-export([opus_to_g722_conversion/1, hd_to_pcmu_phone/1]).
-export([narrow_first_keeps_pcmu/1, room_answers_narrow_first_hd/1]).
-export([hold_resume_g722/1, hold_resume_opus/1, hold_resume_pcmu/1]).
-export([ivr_bridge_g722_phone/1, ivr_bridge_pcmu_phone/1]).
-export([endpoint_bridge_hd/1, move_codec_order/1, transfer_keeps_hd/1]).
-export([room_hold_keeps_codec/1, room_hold_plays_no_music/1]).
-export([webrtc_style_opus/1]).
%% the calls, the phones and the lab, which chappe_mrf_record_hd_live_SUITE
%% and chappe_mrf_services_hd_live_SUITE share
-export([run/4, start/2, two/2, b2b/1, anchor/0, host/0, uri/1]).
-export([ivr/1, ivr/2, in_ivr/4, in_ivr/5, joined/0, left/1, check/1]).
-export([media_ip/0]).
-export([early/2, tail/2, both_ways/2, same_codec/3, stamp/2, since/2]).
-export([nothing/1, transcode/1, once_up/4, g722/1]).

-define(HD, chappe_mrf_hd_live_SUITE).
-define(PIN, chappe_mrf_pin_live_SUITE).
-define(RTPE, chappe_mrf_live_rtpe).
-define(RATE, 16000).
-define(PROBE, <<"/media/call-hd-probe.wav">>).
%% the hold music of room_hold_plays_no_music: 440 Hz, in no probe
-define(MOH, <<"/media/call-hd-moh.wav">>).
-define(MOH_HZ, 440).
%% how long after a DTLS-SRTP phone's SRTP is up it must hear the far end
-define(FIRST_HEARD_MS, 1500).
%% how far into its recording a phone must first hear the far end, when
%% the call has no action
-define(EARLY_HEARD_MS, 3000).
%% how long before the case's first action the early window ends
-define(ACTION_MARGIN_MS, 500).

all() ->
    [
        direct_g722,
        anchored_g722,
        anchored_opus,
        anchored_pcmu,
        opus_to_g722_conversion,
        hd_to_pcmu_phone,
        narrow_first_keeps_pcmu,
        room_answers_narrow_first_hd,
        hold_resume_g722,
        hold_resume_opus,
        hold_resume_pcmu,
        ivr_bridge_g722_phone,
        ivr_bridge_pcmu_phone,
        endpoint_bridge_hd,
        move_codec_order,
        transfer_keeps_hd,
        room_hold_keeps_codec,
        room_hold_plays_no_music,
        webrtc_style_opus
    ].

init_per_suite(Config) ->
    case ?HD:init_per_suite(Config) of
        {skip, _} = Skip ->
            Skip;
        Config1 ->
            _ = ?HD:wav(
                ?config(media, Config1),
                "call-hd-probe.wav",
                chappe_mix_test_tone:band_probe(8000),
                ?RATE
            ),
            Config1
    end.

end_per_suite(Config) ->
    ?HD:end_per_suite(Config).

%% each case's recordings and pjsua logs in a directory of its own
init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    ok = filelib:ensure_path(Dir),
    ?HD:init_per_testcase(Case, [
        {priv_dir, Dir} | proplists:delete(priv_dir, Config)
    ]).

%% a pjsua a failed case left running would hold its name for the next
end_per_testcase(Case, Config) ->
    _ = [
        os:cmd("docker rm -f " ++ ?HD:container(N) ++ " >/dev/null 2>&1")
     || N <- [a, b, c]
    ],
    ?HD:end_per_testcase(Case, Config).

%% ---- direct and anchored calls ----

%% Media straight between the phones (media => direct): G.722 both ways,
%% and no rtpengine call.
direct_g722(Config) ->
    R = run(Config, two(g722(), g722()), b2b(#{media => direct}), fun info/1),
    ?assertMatch(#{media := direct}, maps:get(during, R)),
    both_ways(R, early),
    same_codec(R, [a, b], <<"G722">>).

%% G.722 anchored in rtpengine, both ways. A passthrough subscription
%% (codec => #{}) of A's stream shows what rtpengine receives from it:
%% payload type 9, G722/8000, and timestamps 160 apart for 20 ms
%% packets. That is the 8000 RTP clock RFC 3551 keeps for G.722, while
%% the phones record the 16 kHz audio.
anchored_g722(Config) ->
    R = run(
        Config,
        two(g722(), g722()),
        b2b(anchor()),
        fun(B2b) ->
            timer:sleep(3000),
            clock(B2b)
        end
    ),
    both_ways(R, early),
    same_codec(R, [a, b], <<"G722">>),
    #{during := #{offer := Offer, packets := Pkts}} = R,
    Pts = lists:usort([Pt || {Pt, _, _} <- Pkts]),
    Steps = lists:usort([
        (T2 - T1) band 16#ffffffff
     || {{_, S1, T1}, {_, S2, T2}} <- lists:zip(
            lists:droplast(Pkts), tl(Pkts)
        ),
        S2 =:= (S1 + 1) band 16#ffff
    ]),
    ct:log(
        "the fork of A's stream: ~b packets, payload types ~w, timestamp "
        "steps ~w~noffer:~n~s",
        [length(Pkts), Pts, Steps, Offer]
    ),
    ?assert(length(Pkts) >= 40, {packets, length(Pkts)}),
    ?assertEqual([9], Pts),
    ?assertEqual([160], Steps),
    ?assert(has(Offer, <<"a=rtpmap:9 G722/8000">>), Offer).

%% Opus anchored, both ways.
anchored_opus(Config) ->
    R = run(Config, two(opus(), opus()), b2b(anchor()), fun nothing/1),
    both_ways(R, early),
    same_codec(R, [a, b], <<"OPUS">>).

%% PCMU anchored: the 8 kHz control.
anchored_pcmu(Config) ->
    R = run(Config, two(pcmu(), pcmu()), b2b(anchor()), fun nothing/1),
    both_ways(R, early),
    same_codec(R, [a, b], <<"PCMU">>).

%% A offers Opus only, B takes G.722 only: with transcode toward B in the
%% call's anchor_params, rtpengine offers B G.722 too and converts both
%% ways, each phone on its own codec. B hears A's whole band. A hears B
%% narrowband only: rtpengine 26.3 opens the Opus encoder it feeds from
%% G.722 at G.722's RTP clock, 8000 Hz (its log: "Encoder created with
%% clockrate 8000"), and codec set => opus/48000/2/32000 toward either
%% side does not change it. The case holds that limit: A hears B's
%% 1000 and 2500 Hz.
opus_to_g722_conversion(Config) ->
    R = run(
        Config,
        two(opus(), g722()),
        b2b(#{
            media => anchor,
            anchor_params => #{a => host(), b => transcode(<<"G722">>)}
        }),
        fun nothing/1
    ),
    #{a := #{rec := RecA}} = R,
    check([
        hears(R, a, b, early),
        {{b, a}, judge(8000, ?RATE, early(RecA, ?RATE))}
    ]),
    same_codec(R, [a], <<"OPUS">>),
    same_codec(R, [b], <<"G722">>).

%% A offers G.722 and PCMU, B takes PCMU only: both are on PCMU and hear
%% each other narrowband.
hd_to_pcmu_phone(Config) ->
    R = run(
        Config,
        two(#{codec => "G722,PCMU", rate => ?RATE}, pcmu()),
        b2b(anchor()),
        fun nothing/1
    ),
    both_ways(R, early),
    same_codec(R, [a, b], <<"PCMU">>).

%% A lists PCMU before G.722 and B, which prefers G.722, takes both: a
%% plain anchored call keeps A's order, so both are on PCMU and hear each
%% other narrowband.
narrow_first_keeps_pcmu(Config) ->
    R = run(
        Config,
        two(
            #{codec => "PCMU,G722", rate => ?RATE},
            #{codec => "G722,PCMU", rate => 8000}
        ),
        b2b(anchor()),
        fun nothing/1
    ),
    both_ways(R, early),
    same_codec(R, [a, b], <<"PCMU">>).

%% A lists PCMU before G.722 and dials a native 16 kHz room, where a G.722
%% member is: the room's call offers rtpengine A's G.722 first
%% (prefer_wideband), so A is answered G.722. A holds and resumes, its
%% re-INVITEs listing PCMU first again: it stays on G.722, and A and the
%% member hear each other's whole band after the resume.
room_answers_narrow_first_hd(Config) ->
    {ok, Conf} = chappe_mrf:conference(<<"call-hd-narrow">>, #{
        rate => 16000, anchor_params => #{b => host()}
    }),
    Test = self(),
    %% run/4 goes on once a call is up: each join tells it
    Handler = fun(Req, Res) ->
        Test ! {joined, chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})},
        Test ! {call, none, self()}
    end,
    R = run(
        Config,
        [
            {b, g722(#{dur => 24}), <<"room">>},
            {a,
                #{
                    codec => "PCMU,G722",
                    rate => ?RATE,
                    dur => 22,
                    actions => [{8, hold}, {11, resume}]
                },
                <<"room">>}
        ],
        Handler,
        fun(_B2b) -> [joined(), joined()] end
    ),
    ok = chappe_mrf_conf:stop(Conf),
    ?assertMatch([{ok, _}, {ok, _}], maps:get(during, R)),
    check([hears(R, a, b, fun tail/2), hears(R, b, a, fun tail/2)]),
    same_codec(R, [a], <<"G722">>).

%% ---- hold and resume ----

%% A holds and resumes, then B does (each a re-INVITE through rtpengine,
%% sendonly then sendrecv): the call's notify process sees the four
%% events, each phone stays on the codec of the call, and both hear each
%% other's band before the holds and after the resumes.
hold_resume_g722(Config) ->
    hold_resume(Config, g722(), <<"G722">>).

hold_resume_opus(Config) ->
    hold_resume(Config, opus(), <<"OPUS">>).

hold_resume_pcmu(Config) ->
    hold_resume(Config, pcmu(), <<"PCMU">>).

%% A's holds at 8 and 11 s of its pjsua, B's at 16 and 19 s of its own,
%% about 13 and 16 s in A's: A's call ends at 22 s, after both.
hold_resume(Config, Phone, Codec) ->
    R = run(
        Config,
        [
            {b, Phone#{dur => 26, actions => [{16, hold}, {19, resume}]}, none},
            {a, Phone#{dur => 22, actions => [{8, hold}, {11, resume}]},
                <<"b2b">>}
        ],
        b2b(anchor()),
        fun nothing/1
    ),
    ?assertEqual(
        [{hold, a}, {unhold, a}, {hold, b}, {unhold, b}], holds(R)
    ),
    both_ways(R, early),
    both_ways(R, fun tail/2),
    same_codec(R, [a, b], Codec).

%% ---- moves ----

%% The IVR (connect_caller/3, the caller on fs1) hands the caller to a
%% G.722 phone (chappe_mrf:bridge/3): both hear each other's band, the
%% FreeSWITCH channel hangs up once the phone answered, and the caller
%% kept its codec with no re-INVITE.
%% req: MRF-33
ivr_bridge_g722_phone(Config) ->
    ivr_bridge(Config, g722()).

%% The same with a phone that takes PCMU only: the caller keeps G.722 (no
%% re-INVITE, no packet of another payload type, rtpengine receiving
%% G.722 from it) and rtpengine converts; both hear each other's narrow
%% band.
%% req: MRF-33
ivr_bridge_pcmu_phone(Config) ->
    ivr_bridge(Config, pcmu()).

ivr_bridge(Config, Phone) ->
    R = run(
        Config,
        [
            {b, Phone#{dur => 26}, none},
            {a, #{codec => "G722,PCMU", rate => ?RATE, dur => 18}, <<"ivr">>}
        ],
        ivr(),
        fun(B2b) ->
            timer:sleep(2000),
            Before = ?PIN:channels(fs1),
            T0 = erlang:monotonic_time(millisecond),
            ok = chappe_mrf:bridge(B2b, uri(b), #{
                anchor_params => #{b => host()}
            }),
            timer:sleep(2000),
            Codecs = codecs(),
            Hangup =
                receive
                    {ep_hangup, T} -> T - T0
                after 3000 -> none
                end,
            #{channels => Before, hangup => Hangup, codecs => Codecs}
        end
    ),
    #{during := #{channels := Before, hangup := Hangup, codecs := Codecs}} = R,
    ct:log(
        "fs1: ~b channels before the bridge; the endpoint heard its "
        "channel's hangup ~p ms after it",
        [Before, Hangup]
    ),
    both_ways(R, fun tail/2),
    ok = ?PIN:kept_codec(log(R, a), #{answered => <<"G722">>}, Codecs),
    %% the BYE reached the node at once and its channel hung up; the
    %% endpoint keeps the socket 30 s more (its linger), and the node lists
    %% the channel until then
    ?assert(is_integer(Hangup) andalso Hangup < 3000, {hangup, Hangup}).

%% A G.722 caller on the IVR is moved onto an endpoint of
%% create_endpoint/1 (answered PCMU and PCMA, inactive, before it had a
%% caller), which re-INVITEs FreeSWITCH with the caller's media. The
%% endpoint plays the 16 kHz probe and the caller hears its band; the
%% caller kept G.722 with no re-INVITE.
%% req: MRF-33
endpoint_bridge_hd(Config) ->
    R = run(
        Config,
        [{a, #{codec => "G722,PCMU", rate => ?RATE, dur => 20}, <<"ivr">>}],
        ivr(),
        fun(B2b) ->
            timer:sleep(2000),
            {ok, Ep} = endpoint(),
            ok = chappe_mrf:bridge(B2b, Ep, #{anchor_params => ?HD:to_fs()}),
            ok = chappe_mrf:play(Ep, ?PROBE),
            #{codecs => codecs()}
        end
    ),
    #{during := #{codecs := Codecs}} = R,
    Heard = ?HD:heard(rec(R, a), ?RATE, 3),
    Checks = [{endpoint_to_a, ?PIN:judge(?RATE, ?RATE, Heard)}],
    check(Checks),
    ok = ?PIN:kept_codec(log(R, a), #{answered => <<"G722">>}, Codecs).

%% A offers PCMU then G.722 and is answered G.722 by B1 (G.722 only).
%% replace_b/3 moves it to B2, which takes both: A stays on G.722 with no
%% re-INVITE and hears B2's band, and B2 hears A's.
move_codec_order(Config) ->
    R = run(
        Config,
        [
            {b, g722(#{dur => 26}), none},
            {c, #{codec => "G722,PCMU", rate => ?RATE, dur => 26}, none},
            {a, #{codec => "PCMU,G722", rate => ?RATE, dur => 18}, <<"b2b">>}
        ],
        b2b(anchor()),
        fun(B2b) ->
            %% after B1's early window
            timer:sleep(6000),
            ok = chappe_sip_b2b:replace_b(B2b, uri(c), #{
                anchor_params => #{b => host()}
            }),
            timer:sleep(3000),
            %% the early window ends before C's INVITE
            #{codecs => codecs(), move_to => c}
        end
    ),
    #{during := #{codecs := Codecs}} = R,
    check([hears(R, a, b, early), hears(R, b, a, early)]),
    check([hears(R, a, c, fun tail/2), hears(R, c, a, fun tail/2)]),
    ok = ?PIN:kept_codec(log(R, a), #{answered => <<"G722">>}, Codecs).

%% B transfers A to C (a blind REFER, hd.sh -A 12:xfer=C), carried out
%% by the call (transfer => auto): C takes B's leg behind rtpengine, A
%% sees no re-INVITE and keeps G.722, and A and C hear each other's band.
transfer_keeps_hd(Config) ->
    R = run(
        Config,
        [
            {b,
                g722(#{
                    dur => 16,
                    actions => [{12, {xfer, binary_to_list(uri(c))}}]
                }), none},
            {c, #{codec => "G722,PCMU", rate => ?RATE, dur => 26}, none},
            {a, #{codec => "G722,PCMU", rate => ?RATE, dur => 20}, <<"b2b">>}
        ],
        b2b((anchor())#{
            transfer => auto,
            transfer_opts => #{policy => fun(_) -> true end}
        }),
        fun(_B2b) ->
            timer:sleep(12000),
            #{codecs => codecs()}
        end
    ),
    #{during := #{codecs := Codecs}, events := Events} = R,
    ?assertMatch(
        [{transfer, b, _}, {replaced, b}, {transferred, b, _}],
        [E || E <- Events, transfer(E)]
    ),
    check([hears(R, a, b, early), hears(R, b, a, early)]),
    check([hears(R, a, c, fun tail/2), hears(R, c, a, fun tail/2)]),
    ok = ?PIN:kept_codec(log(R, a), #{answered => <<"G722">>}, Codecs).

%% A caller whose list puts speex/8000, which FreeSWITCH does not take
%% and rtpengine converts, ahead of G.722 is answered G.722 on the IVR,
%% then moved into a native 16 kHz room (chappe_mrf_conf:join/3 of its
%% call), where rtpengine converts it to the mixer's L16. It holds and
%% resumes, each re-INVITE offering its whole list again: it is answered
%% G.722 each time, is heard in wideband by a G.722 member, and hears it.
room_hold_keeps_codec(Config) ->
    {ok, Conf} = chappe_mrf:conference(<<"call-hd-room">>, #{
        rate => 16000, anchor_params => #{b => host()}
    }),
    Test = self(),
    Handler = fun(Req, Res) ->
        case binary:match(chappe_sip_req:uri(Req), <<"sip:ivr@">>) of
            nomatch ->
                Test !
                    {joined, chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})};
            _ ->
                in_ivr(Test, Req, Res, fun(B2b, _Ep) ->
                    Test ! {joined, chappe_mrf_conf:join(Conf, B2b, #{})}
                end)
        end
    end,
    R = run(
        Config,
        [
            {b, g722(#{dur => 24}), <<"room">>},
            {a,
                #{
                    codec => "speex/8000,G722",
                    rate => ?RATE,
                    dur => 22,
                    actions => [{8, hold}, {11, resume}]
                },
                <<"ivr">>}
        ],
        Handler,
        fun(_B2b) -> [joined(), joined()] end
    ),
    ok = chappe_mrf_conf:stop(Conf),
    ct:log("joins ~p", [maps:get(during, R)]),
    ?assertMatch([{ok, _}, {ok, _}], maps:get(during, R)),
    ?assertEqual([{hold, a}, {unhold, a}], holds(R)),
    check([hears(R, a, b, fun tail/2), hears(R, b, a, fun tail/2)]),
    same_codec(R, [a], <<"G722">>).

%% A caller with hold_music on the IVR is moved into a native 16 kHz room
%% (chappe_mrf_conf:join/3 of its call), with a G.722 member already in,
%% and holds for 7 s. The room's leg is a conference: rtpengine plays no
%% music into it, the call reports none, and the member hears no 440 Hz
%% of the music in any 200 ms of its call (40 dB under a full tone). It
%% hears the caller's band once it resumed.
room_hold_plays_no_music(Config) ->
    _ = ?HD:wav(
        ?config(media, Config),
        "call-hd-moh.wav",
        chappe_mix_test_tone:tone(?MOH_HZ, 8000, 10 * ?RATE, ?RATE),
        ?RATE
    ),
    {ok, Conf} = chappe_mrf:conference(<<"call-hd-moh">>, #{
        rate => 16000, anchor_params => #{b => host()}
    }),
    Test = self(),
    Join = fun(B2b, _Ep) ->
        Test ! {joined, chappe_mrf_conf:join(Conf, B2b, #{})}
    end,
    Handler = fun(Req, Res) ->
        case binary:match(chappe_sip_req:uri(Req), <<"sip:ivr@">>) of
            nomatch ->
                Test !
                    {joined, chappe_mrf_conf:join(Conf, {call, Req, Res}, #{})};
            _ ->
                in_ivr(Test, Req, Res, Join, #{hold_music => ?MOH})
        end
    end,
    R = run(
        Config,
        [
            {b, g722(#{dur => 24}), <<"room">>},
            {a, g722(#{dur => 22, actions => [{8, hold}, {15, resume}]}),
                <<"ivr">>}
        ],
        Handler,
        fun(_B2b) -> [joined(), joined()] end
    ),
    ok = chappe_mrf_conf:stop(Conf),
    ?assertMatch([{ok, _}, {ok, _}], maps:get(during, R)),
    ?assertEqual([{hold, a}, {unhold, a}], holds(R)),
    Levels = [
        L
     || W <- chappe_mix_test_tone:windows(rec(R, b), ?RATE div 5),
        [{_, L}] <- [chappe_mix_test_tone:levels(W, [?MOH_HZ], ?RATE)]
    ],
    Loud = [L || L <- Levels, L > -40.0],
    ct:log("the member's ~b Hz: loudest 200 ms ~.1f dBFS, ~b of ~b over -40", [
        ?MOH_HZ, lists:max(Levels), length(Loud), length(Levels)
    ]),
    ?assertEqual([], [E || E <- maps:get(events, R), music(E)]),
    ?assertEqual([], Loud),
    check([hears(R, a, b, fun tail/2)]).

%% A WebRTC-style phone (hd.sh -W: ICE, DTLS-SRTP, rtcp-mux) on Opus
%% calls a plain Opus phone: rtpengine bridges A's UDP/TLS/RTP/SAVP leg
%% to B's plain RTP with no codec conversion, and both hear each other's
%% band. A hears nothing before its DTLS-SRTP handshake is done, which
%% its log stamps: B is first heard by A (its 1000 Hz above -35 dBFS)
%% within ?FIRST_HEARD_MS of that, and B to A is judged on the whole 3 s
%% from 1 s after.
webrtc_style_opus(Config) ->
    R = run(
        Config,
        two(opus(#{webrtc => true}), opus()),
        b2b(anchor()),
        fun nothing/1
    ),
    Profiles = fun(N) ->
        {match, Ps} = re:run(log(R, N), <<"m=audio [0-9]+ ([A-Z/]+)">>, [
            global, {capture, all_but_first, binary}
        ]),
        lists:usort(lists:append(Ps))
    end,
    ct:log("profiles: A ~p, B ~p", [Profiles(a), Profiles(b)]),
    ?assertEqual([<<"UDP/TLS/RTP/SAVP">>], Profiles(a)),
    ?assertEqual([<<"RTP/AVP">>], Profiles(b)),
    %% Neither direction carries media until A's ICE + DTLS-SRTP handshake
    %% finishes, so judge both directions relative to A's SRTP completion.
    check([
        once_up(R, {a, b}, ?RATE, srtp_up(log(R, b), log(R, a))),
        once_up(R, srtp_up(log(R, a)))
    ]),
    same_codec(R, [a, b], <<"OPUS">>).

%% B to A once A's SRTP is up Ms into A's recording, B's whole band.
once_up(R, Up) ->
    once_up(R, {b, a}, ?RATE, Up).

%% From to To once To's media is up Ms into To's recording: From first
%% heard within ?FIRST_HEARD_MS of it, then a whole 3 s window from 1 s
%% after that, judged as sent at RateIn (?PIN:judge/3's: 8000 for a path
%% that keeps the narrow band only).
once_up(R, {From, To}, RateIn, {ok, Ms}) ->
    #{To := #{rec := Rec, opts := #{rate := Rate}}} = R,
    Tail = lists:nthtail(min(Ms * Rate div 1000, length(Rec)), Rec),
    At = ?HD:heard_at(Tail, Rate),
    ct:log("~p's media is up ~b ms into its recording, ~p heard ~p ms after", [
        To, Ms, From, At
    ]),
    case At of
        none ->
            {{From, To}, {error, never_heard}};
        Late when Late > ?FIRST_HEARD_MS ->
            {{From, To}, {error, {heard_late, Late}}};
        _ ->
            Window = lists:sublist(
                Tail, (At + 1000) * Rate div 1000 + 1, 3 * Rate
            ),
            case length(Window) of
                N when N =:= 3 * Rate ->
                    {{From, To}, ?PIN:judge(RateIn, Rate, Window)};
                N ->
                    {{From, To}, {error, {short_window, N}}}
            end
    end;
once_up(_R, Way, _RateIn, error) ->
    {Way, {error, no_media_up_in_log}}.

%% When a DTLS-SRTP phone can hear: the ms from its first media update,
%% where its recording starts (hd.sh --auto-rec), to the end of its SRTP
%% negotiation, both read from the time stamps of its pjsua log.
srtp_up(Log) ->
    srtp_up(Log, Log).

%% The ms from RecLog's recording start to SrtpLog's SRTP completion.
srtp_up(RecLog, SrtpLog) ->
    case
        {
            stamp(RecLog, <<"Audio updated, stream #0">>),
            stamp(SrtpLog, <<"SRTP negotiation completes: Success">>)
        }
    of
        {{ok, T0}, {ok, T1}} -> {ok, since(T0, T1)};
        _ -> error
    end.

%% the ms from T0 to T1, ms of the day: 0 when T1 came first (pjsua may
%% end the SRTP negotiation before it logs the media update), across
%% midnight when T1 is far before T0
since(T0, T1) when T1 - T0 < -43200000 -> T1 - T0 + 86400000;
since(T0, T1) -> max(0, T1 - T0).

%% the ms of the day of the first line of a pjsua log that holds What
stamp(Log, What) ->
    case
        re:run(
            Log,
            <<"(?m)^([0-9]{2}):([0-9]{2}):([0-9]{2})\\.([0-9]{3}) .*\\Q",
                What/binary, "\\E">>,
            [{capture, all_but_first, list}]
        )
    of
        {match, [H, M, S, Ms]} ->
            [Hi, Mi, Si, Msi] = [list_to_integer(X) || X <- [H, M, S, Ms]],
            {ok, ((Hi * 60 + Mi) * 60 + Si) * 1000 + Msi};
        nomatch ->
            error
    end.

%% ---- the calls ----

g722() -> g722(#{}).
g722(Extra) -> maps:merge(#{codec => "G722", rate => ?RATE}, Extra).
opus() -> opus(#{}).
opus(Extra) -> maps:merge(#{codec => "opus", rate => ?RATE}, Extra).
pcmu() -> #{codec => "PCMU", rate => 8000}.

%% B answers, A calls it through the B2B 12 s
two(A, B) ->
    [{b, B#{dur => 14}, none}, {a, A#{dur => 12}, <<"b2b">>}].

%% rtpengine's interfaces: the phones and chappe_mix on the host
host() ->
    #{direction => [<<"host">>, <<"host">>]}.

transcode(Codec) ->
    (host())#{codec => #{transcode => [Codec]}}.

anchor() ->
    #{media => anchor, anchor_params => #{a => host(), b => host()}}.

%% pjsua Name's URI, where it answers
uri(Name) ->
    {Sip, _} = ?HD:ports(Name),
    iolist_to_binary([
        "sip:", ?HD:container(Name), "@127.0.0.1:", integer_to_list(Sip)
    ]).

%% Every INVITE becomes a B2B call to b with Opts (create_b2bua/4's),
%% this process its notify process.
b2b(Opts) ->
    Test = self(),
    fun(Req, Res) ->
        case chappe_sip:create_b2bua(Req, Res, uri(b), Opts#{notify => Test}) of
            {ok, Legs} ->
                {ok, B2b} = chappe_sip_b2b:relay_async(Legs, #{}),
                Test ! {call, B2b, self()};
            Err ->
                Test ! {call_failed, Err}
        end
    end.

%% Every INVITE goes to the IVR on fs1.
ivr() ->
    ivr(fun(_, _) -> ok end).

%% the same, Then(B2b, Ep) run in the handler once the caller is on fs1
ivr(Then) ->
    ivr(Then, #{}).

%% the same, Extra more options of connect_caller/3 (events, say)
ivr(Then, Extra) ->
    Test = self(),
    fun(Req, Res) -> in_ivr(Test, Req, Res, Then, Extra) end.

%% connect_caller/3, the caller on fs1, Test the call's notify process;
%% then Then(B2b, Ep). The handler owns the endpoint until the case ends, as
%% an IVR that waits for the call's end does, and tells Test when its
%% channel hung up ({ep_hangup, Ms}, monotonic).
in_ivr(Test, Req, Res, Then) ->
    in_ivr(Test, Req, Res, Then, #{}).

%% in_ivr/4 with more connect_caller/3 options (events, say, hold_music)
in_ivr(Test, Req, Res, Then, Extra) ->
    case
        chappe_mrf:connect_caller(Req, Res, Extra#{
            node => fs1, anchor_params => ?HD:to_fs(), notify => Test
        })
    of
        {ok, Ep, B2b} ->
            Then(B2b, Ep),
            Test ! {call, B2b, self()},
            own(Test, Ep);
        Err ->
            Test ! {call_failed, Err}
    end.

%% An endpoint of create_endpoint/1 on fs1, whose owner ends once its
%% channel hung up, as an IVR's worker would.
endpoint() ->
    Test = self(),
    _ = spawn(fun() ->
        R = chappe_mrf:create_endpoint(#{node => fs1}),
        Test ! {endpoint, R},
        receive
            {chappe_mrf, _, {hangup, _}} -> ok
        after 120000 -> ok
        end
    end),
    receive
        {endpoint, R} -> R
    after 40000 -> ct:fail(no_endpoint)
    end.

%% the endpoint's events go on to Test as they came (its digits, say)
own(Test, Ep) ->
    receive
        {chappe_mrf, Ep, {hangup, _}} = Ev ->
            Test ! {ep_hangup, erlang:monotonic_time(millisecond)},
            Test ! Ev,
            own(Test, Ep);
        {chappe_mrf, Ep, _} = Ev ->
            Test ! Ev,
            own(Test, Ep);
        stop ->
            ok
    after 120000 -> ok
    end.

%% Start Phones ({Name, Opts, User}: User is where it calls, none for one
%% that answers), each in turn, with Handler taking the INVITEs ({Fun,
%% RouteOpts} for a route with options, chappe_sip:handle/3's). Once the
%% call is up During(B2b) runs. After the phones ended, the lab must be
%% as it was. #{during => what During returned, events => the call's
%% events, Name => #{opts, rec, log, exit}}, exit the phone's status. A
%% phone that wrote no recording fails the case.
run(Config, Phones, Handler, During) ->
    %% what a case before left is gone (an endpoint lingers 30 s)
    Base = left(#{rtpe => 0, fs1 => 0, fs2 => 0}, lab(), 80),
    ok = route(Handler),
    Ps = start(Config, Phones),
    {B2b, Owner} =
        receive
            {call, H, O} -> {H, O};
            {call_failed, Err} -> ct:fail({call_failed, Err})
        after 40000 -> ct:fail(no_call)
        end,
    Got = During(B2b),
    Exits = [{N, ?HD:wait_pjsua(P, 90000)} || {N, _} = P <- Ps],
    Owner ! stop,
    Events = events(),
    ct:log("the call's events ~p", [Events]),
    Left = left(Base),
    ct:log("the lab before the call ~p, after ~p", [Base, Left]),
    ?assertEqual(Base, Left),
    Dir = ?config(priv_dir, Config),
    Got1 = [
        {N, #{
            opts => Opts,
            rec => recording(Dir, N),
            log => phone_log(Dir, N, Opts),
            exit => proplists:get_value(N, Exits)
        }}
     || {N, Opts, _} <- Phones
    ],
    [
        ct:log("~p: ~b samples; its SDP and media~n~ts", [
            N, length(Rec), lists:join("\n", sdp_lines(Log))
        ])
     || {N, #{rec := Rec, log := Log}} <- Got1
    ],
    maps:from_list([{during, Got}, {events, Events} | Got1]).

route({Fun, Opts}) -> chappe_sip:handle(<<"INVITE">>, Fun, Opts);
route(Fun) -> chappe_sip:invite(Fun).

%% the SDP lines that say which codec and direction, and each media
%% update, of a pjsua log
sdp_lines(Log) ->
    case
        re:run(
            Log,
            <<
                "(m=audio[^\\r\\n]*|a=rtpmap:[^\\r\\n]*|a=fmtp:[^\\r\\n]*|"
                "a=(?:sendrecv|sendonly|recvonly|inactive)|"
                "Audio updated[^\\r\\n]*|RX [0-9]+ bytes Request msg [A-Z]+)"
            >>,
            [global, {capture, all_but_first, binary}]
        )
    of
        {match, Ls} -> [L || [L] <- Ls];
        nomatch -> []
    end.

%% Each phone plays its band for the whole call (or its Opts' play), with
%% 127.0.0.1 in its Contact: this node's SIP socket is bound to loopback,
%% and reaches a phone of the host network there only (on a Mac its own
%% address is a VM's). The next one starts once it runs, in another
%% second (pjsua seeds its Call-ID and tags from the time). A phone is a
%% pjsua (?HD:pjsua/4) unless its Opts name another kind: start, a fun of
%% the same arguments and result, and container, the name of its
%% container and of its log (chappe_mrf_browser_live_SUITE's browser).
start(_Config, []) ->
    [];
start(Config, [{Name, Opts, User} | Rest]) ->
    Dir = ?config(priv_dir, Config),
    Target =
        case User of
            none -> none;
            _ -> ?HD:target(Config, User)
        end,
    Play =
        case Opts of
            #{play := File} -> File;
            #{} -> ?PIN:looped(Dir, Name, Opts)
        end,
    Start = maps:get(start, Opts, fun ?HD:pjsua/4),
    P = Start(
        Config, Name, Opts#{play => Play, contact => "127.0.0.1"}, Target
    ),
    case Rest of
        [] -> ok;
        _ -> ok = ?HD:running(container(Name, Opts), 20)
    end,
    [P | start(Config, Rest)].

container(Name, Opts) ->
    maps:get(container, Opts, ?HD:container(Name)).

recording(Dir, Name) ->
    Path = filename:join(Dir, atom_to_list(Name) ++ ".wav"),
    case filelib:is_regular(Path) of
        true -> ?HD:wav_samples(Path);
        false -> ct:fail({no_recording, Name, Path})
    end.

%% the log a phone writes next to its recording, named after its container
phone_log(Dir, Name, Opts) ->
    {ok, Log} = file:read_file(
        filename:join(Dir, container(Name, Opts) ++ ".log")
    ),
    Log.

nothing(_B2b) -> ok.

info(B2b) -> chappe_sip_b2b:info(B2b).

joined() ->
    receive
        {joined, R} -> R
    after 40000 -> ct:fail(no_join)
    end.

%% the call's events so far
events() ->
    receive
        {chappe_sip_b2b, _, Ev} -> [Ev | events()]
    after 0 -> []
    end.

holds(#{events := Events}) ->
    [E || E <- Events, hold(E)].

hold({hold, _}) -> true;
hold({unhold, _}) -> true;
hold(_) -> false.

music({music, _, _}) -> true;
music({music_failed, _, _}) -> true;
music(_) -> false.

transfer({transfer, _, _}) -> true;
transfer({replaced, _}) -> true;
transfer({transferred, _, _}) -> true;
transfer(_) -> false.

%% ---- the lab ----

%% rtpengine's calls and the channels of each FreeSWITCH node
lab() ->
    {ok, Calls} = chappe_rtpengine:list(?RTPE),
    #{
        rtpe => length(Calls),
        fs1 => ?PIN:channels(fs1),
        fs2 => ?PIN:channels(fs2)
    }.

%% the lab once it is Base again, or after 20 s
left(Base) ->
    left(Base, lab(), 40).

left(Base, Base, _N) ->
    Base;
left(_Base, Now, 0) ->
    Now;
left(Base, _Now, N) ->
    timer:sleep(500),
    left(Base, lab(), N - 1).

%% the codec rtpengine receives from each side of its calls
codecs() ->
    {ok, Calls} = chappe_rtpengine:list(?RTPE),
    ?PIN:codecs(Calls).

%% A's stream as rtpengine receives it, forked as it is (codec => #{},
%% no transcoding) to a UDP socket here: the fork's offer and the first
%% 50 packets, {PayloadType, Seq, Timestamp}.
clock(B2b) ->
    #{session := S} = chappe_sip_b2b:info(B2b),
    {ok, Sock} = gen_udp:open(0, [binary, {active, false}]),
    {ok, Port} = inet:port(Sock),
    {ok, #{sdp := Offer, to_tag := Tag}} = chappe_sip_media:subscribe(S, #{
        party => caller, codec => #{}, holder => self()
    }),
    {ok, Answer} = chappe_rtpengine_sdp:fork_answer(
        Offer, {index, 0}, #{address => media_ip(), port => Port}
    ),
    ok = chappe_sip_media:subscribe_answer(S, #{to_tag => Tag, sdp => Answer}),
    Pkts = rtp(Sock, 50),
    ok = chappe_sip_media:unsubscribe(S, #{to_tag => Tag}),
    ok = gen_udp:close(Sock),
    #{offer => Offer, packets => Pkts}.

%% where rtpengine reaches this host (MRF_MEDIA_IP, which e2e.sh finds),
%% loopback without it
media_ip() ->
    case os:getenv("MRF_MEDIA_IP", "") of
        "" -> <<"127.0.0.1">>;
        Ip -> list_to_binary(Ip)
    end.

rtp(_Sock, 0) ->
    [];
rtp(Sock, N) ->
    case gen_udp:recv(Sock, 0, 3000) of
        {ok, {_, _, <<2:2, _:7, Pt:7, Seq:16, Ts:32, _/binary>>}} ->
            [{Pt, Seq, Ts} | rtp(Sock, N - 1)];
        {ok, _} ->
            rtp(Sock, N);
        {error, timeout} ->
            []
    end.

%% ---- what the phones heard ----

rec(R, Name) ->
    maps:get(rec, maps:get(Name, R)).

log(R, Name) ->
    maps:get(log, maps:get(Name, R)).

%% 3 s of a recording from 1 s after the far end is first heard, which
%% must be within EARLY_HEARD_MS of its start (early/3 with no action).
%% The cause of the flake this replaces: the window was 2 to 5 s of the
%% recording, which starts at the phone's own first media update, while
%% the far phone plays from its own call start; under load the far phone
%% started late and the window took its first second of silence, an Opus
%% path's most often.
early(Rec, Rate) ->
    early(Rec, Rate, ?EARLY_HEARD_MS + 4000).

%% early/2 with the window ending by End ms into the recording: a far end
%% first heard too late for a whole window by then fails, the window is
%% never cut short.
early(Rec, Rate, End) ->
    case ?HD:heard_at(Rec, Rate) of
        none ->
            {error, never_heard};
        At when At + 4000 > End ->
            {error, {heard_late, At, End}};
        At ->
            ct:log("the far end is first heard ~b ms into the recording", [
                At
            ]),
            Window = lists:sublist(
                Rec, (At + 1000) * Rate div 1000 + 1, 3 * Rate
            ),
            case length(Window) of
                N when N =:= 3 * Rate -> Window;
                N -> {error, {short_window, N}}
            end
    end.

%% the 3 s of a recording up to 2 s before its end: after every hold,
%% resume or move, while both phones are still in
tail(Rec, Rate) ->
    From = max(0, length(Rec) - 5 * Rate),
    lists:sublist(Rec, From + 1, 3 * Rate).

%% whether To heard From's band (its narrow band at 8 kHz) in Window of
%% its recording
hears(R, From, To, early) ->
    End = early_end(R, To),
    hears(R, From, To, fun(Rec, Rate) -> early(Rec, Rate, End) end);
hears(R, From, To, Window) ->
    #{From := #{opts := #{rate := RateFrom}}} = R,
    #{To := #{opts := #{rate := RateTo}, rec := Rec}} = R,
    {{From, To}, judge(RateFrom, RateTo, Window(Rec, RateTo))}.

%% How far into To's recording the early window may run: up to
%% ACTION_MARGIN_MS before the case's first action, else as early/2. The
%% actions are the phones' -A entries (from the first line of each pjsua
%% log) and a move to a phone (its INVITE in its log): every time is read
%% on the clock of the pjsua logs, where To's recording starts at its
%% first media update.
early_end(R, To) ->
    Starts = [
        T0 + At * 1000
     || _ := #{opts := #{actions := [{At, _} | _]}, log := L} <- R,
        {ok, T0} <- [stamp(L, <<>>)]
    ],
    Moves = [
        T
     || #{move_to := N} <- [maps:get(during, R)],
        {ok, T} <- [stamp(log(R, N), <<"Request msg INVITE">>)]
    ],
    case {Starts ++ Moves, stamp(log(R, To), <<"Audio updated, stream #0">>)} of
        {[], _} ->
            ?EARLY_HEARD_MS + 4000;
        {Acts, {ok, Rec0}} ->
            since(Rec0, lists:min(Acts)) - ?ACTION_MARGIN_MS;
        {_, error} ->
            0
    end.

%% the judge of a window (?PIN:judge/3), or why there is none
judge(_RateFrom, _RateTo, {error, _} = Err) -> Err;
judge(RateFrom, RateTo, Window) -> ?PIN:judge(RateFrom, RateTo, Window).

both_ways(R, Window) ->
    check([hears(R, a, b, Window), hears(R, b, a, Window)]).

check(Checks) ->
    ct:log("~p", [Checks]),
    [?assertEqual({W, ok}, {W, V}) || {W, V} <- Checks],
    ok.

%% each media update of the phones' calls is on Codec
same_codec(R, Names, Codec) ->
    Got = [{N, streams(log(R, N))} || N <- Names],
    ct:log("media updates ~ts", [
        lists:join("; ", [
            [atom_to_list(N), ": ", lists:join(" ", S)]
         || {N, S} <- Got
        ])
    ]),
    [?assertEqual({N, [Codec]}, {N, lists:usort(S)}) || {N, S} <- Got],
    ok.

%% the codec of each media update of a pjsua's call, in order
streams(Log) ->
    case
        re:run(Log, <<"Audio updated, stream #0: ([^ ]+) ">>, [
            global, {capture, all_but_first, binary}
        ])
    of
        {match, Ms} -> [string:uppercase(C) || [C] <- Ms];
        nomatch -> []
    end.

has(Bin, Part) ->
    binary:match(Bin, Part) =/= nomatch.
