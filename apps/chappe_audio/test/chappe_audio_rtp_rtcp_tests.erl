%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_rtp_rtcp, the RTCP session of one receiver: where its
%% reports go, and what counts as RTP in its statistics.
-module(chappe_audio_rtp_rtcp_tests).

-include_lib("eunit/include/eunit.hrl").

-define(S, chappe_audio_rtp_rtcp).
-define(IP, {192, 0, 2, 1}).

%% RFC 3550 11: the port above the source's RTP port, unless there is none
dest_port_above_test() ->
    S = ?S:new(port, undefined, <<"c">>),
    ?assertEqual({?IP, 4001}, ?S:dest(S, {?IP, 4000}, undefined)),
    ?assertEqual({?IP, 4001}, ?S:dest(S, undefined, {?IP, 4000})),
    %% a source on the last port has no port above it: no report
    ?assertEqual(undefined, ?S:dest(S, {?IP, 65535}, undefined)),
    ?assertEqual(undefined, ?S:dest(S, undefined, {?IP, 65535})),
    ?assertEqual(undefined, ?S:dest(S, undefined, undefined)),
    %% the RTCP address of the SDP, or where RTCP came from, still do
    R = ?S:new(port, {?IP, 5000}, <<"c">>),
    ?assertEqual({?IP, 5000}, ?S:dest(R, {?IP, 65535}, undefined)),
    Heard = ?S:input(S, rr(), {?IP, 6000}),
    ?assertEqual({?IP, 6000}, ?S:dest(Heard, {?IP, 65535}, undefined)).

dest_mux_test() ->
    S = ?S:new(mux, undefined, <<"c">>),
    ?assertEqual({?IP, 65535}, ?S:dest(S, {?IP, 65535}, undefined)),
    ?assertEqual({?IP, 4000}, ?S:dest(S, undefined, {?IP, 4000})),
    ?assertEqual(undefined, ?S:dest(S, undefined, undefined)).

%% RFC 5761 4: a packet whose second octet is 192 to 223 is RTCP, so a
%% muxed PSFB (206), RTPFB (205) or XR (207) never counts as RTP
feedback_not_rtp_test() ->
    S0 = ?S:new(port, undefined, <<"c">>),
    Psfb = <<16#81, 206, 0, 2, 16#9999:32, 16#1234:32>>,
    Rtpfb = <<16#81, 205, 0, 2, 16#9998:32, 16#1234:32>>,
    Xr = <<16#80, 207, 0, 1, 16#9997:32>>,
    Rtp = <<16#80, 0, 0, 1, 0:32, 16#1234:32, 16#FF>>,
    S = lists:foldl(fun(P, A) -> ?S:rtp(A, P) end, S0, [Psfb, Rtpfb, Xr, Rtp]),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234, received := 1}]}, ?S:stats(S)
    ).

rr() ->
    <<16#80, 201, 0, 1, 16#1234:32>>.

%% RFC 3550 6.2.1: a straggler sent before the BYE and arriving after it
%% (at or below the highest sequence number at the BYE) counts against
%% the source's entry, its statistics kept
%% req: R3550-6.2.1-1
straggler_after_bye_test() ->
    S1 = heard([1, 2, 4], 0),
    S2 = ?S:input(S1, rr_bye(), {?IP, 6000}, 100000),
    S3 = ?S:rtp(S2, rtp(3), 110000),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234, received := 4, lost := 0}]},
        ?S:stats(S3)
    ).

%% RFC 3550 6.2.1: a source that sent BYE has left, the next RR has no
%% block for it, even with a straggler heard
%% req: R3550-6.2.1-1
bye_not_reported_test() ->
    S1 = ?S:input(heard([1, 3], 0), rr_bye(), {?IP, 6000}, 100000),
    S2 = ?S:rtp(S1, rtp(2), 110000),
    {Bin, _} = ?S:report(S2, false, 200000),
    ?assertMatch(
        {ok, [#{type := rr, blocks := []} | _]}, chappe_audio_rtcp:parse(Bin)
    ).

%% RFC 3550 6.2.1: past the grace the entry is deleted, and a packet from
%% that SSRC starts a new one
%% req: R3550-6.2.1-1
new_entry_after_grace_test() ->
    S1 = ?S:input(heard([1, 2, 3], 0), rr_bye(), {?IP, 6000}, 100000),
    S2 = ?S:rtp(S1, rtp(2), 100000 + 5000000),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234, received := 1}]}, ?S:stats(S2)
    ),
    {Bin, _} = ?S:report(S2, false, 100000 + 5000000),
    ?assertMatch(
        {ok, [#{type := rr, blocks := [#{ssrc := 16#1234}]} | _]},
        chappe_audio_rtcp:parse(Bin)
    ),
    %% a report past the grace removes the entry with no packet
    S3 = ?S:input(heard([1], 0), rr_bye(), {?IP, 6000}, 100000),
    {_, S4} = ?S:report(S3, false, 100000 + 5000000),
    ?assertMatch(#{sources := []}, ?S:stats(S4)).

%% RFC 3550 6.2.1, A.1: a packet newer than the highest sequence number
%% at the BYE is the source sending again under the same SSRC, not a
%% straggler: the mark ends and the source, its entry continued, is in
%% the next report
%% req: R3550-6.2.1-1
resume_after_bye_test() ->
    S1 = ?S:input(heard([1, 2, 3], 0), rr_bye(), {?IP, 6000}, 100000),
    S2 = ?S:rtp(S1, rtp(4), 110000),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234, received := 4, lost := 0}]},
        ?S:stats(S2)
    ),
    {Bin, _} = ?S:report(S2, false, 200000),
    ?assertMatch(
        {ok, [#{type := rr, blocks := [#{ssrc := 16#1234}]} | _]},
        chappe_audio_rtcp:parse(Bin)
    ).

%% The comparison wraps (A.1): with 65535 the highest at the BYE, 0 is
%% newer and 65530 a straggler; with 10, 65530 is older across the wrap
%% req: R3550-6.2.1-1
resume_wrap_test() ->
    S1 = ?S:input(heard([65534, 65535], 0), rr_bye(), {?IP, 6000}, 100000),
    ?assertEqual([], blocks(?S:rtp(S1, rtp(65530), 110000))),
    ?assertEqual([], blocks(?S:rtp(S1, rtp(65535), 110000))),
    ?assertMatch([#{ssrc := 16#1234}], blocks(?S:rtp(S1, rtp(0), 110000))),
    W = ?S:input(heard([9, 10], 0), rr_bye(), {?IP, 6000}, 100000),
    ?assertEqual([], blocks(?S:rtp(W, rtp(65530), 110000))),
    ?assertMatch([#{ssrc := 16#1234}], blocks(?S:rtp(W, rtp(11), 110000))).

%% the report blocks of the next RR
blocks(S) ->
    {Bin, _} = ?S:report(S, false, 200000),
    {ok, [#{type := rr, blocks := Blocks} | _]} = chappe_audio_rtcp:parse(Bin),
    Blocks.

%% a session that heard the source's packets Seqs at Now
heard(Seqs, Now) ->
    S0 = ?S:new(port, undefined, <<"c">>),
    lists:foldl(fun(Seq, A) -> ?S:rtp(A, rtp(Seq), Now) end, S0, Seqs).

rtp(Seq) ->
    <<16#80, 0, Seq:16, ((Seq * 160) band 16#FFFFFFFF):32, 16#1234:32, 16#FF>>.

%% an RR of the source and its BYE
rr_bye() ->
    <<16#80, 201, 0, 1, 16#1234:32, 16#81, 203, 0, 1, 16#1234:32>>.

rtp_ssrc(Ssrc, Seq) ->
    <<16#80, 0, Seq:16, ((Seq * 160) band 16#FFFFFFFF):32, Ssrc:32, 16#FF>>.

%% RFC 3550 6.3.5: silent sources are timed out after 5*Td (at least 25 s),
%% while sources heard via RTP or RTCP within 5*Td stay in the table;
%% expiring silent sources also frees slots up to MAX_SOURCES (31).
%% req: R3550-6.3.5-1
source_timeout_test() ->
    S0 = ?S:new(port, undefined, <<"c">>),
    S1 = ?S:rtp(S0, rtp_ssrc(16#1234, 1), 0),
    S2 = ?S:rtp(S1, rtp_ssrc(16#5678, 1), 0),
    %% Keep 16#5678 alive with RTCP RR at 15 s (no RTP)
    RrKeep = <<16#80, 201, 0, 1, 16#5678:32>>,
    S3 = ?S:input(S2, RrKeep, {?IP, 6000}, 15000000),
    %% Just before 5*Td (25 s): both remain
    S4 = ?S:timeout(S3, 24999999),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234}, #{ssrc := 16#5678}]}, ?S:stats(S4)
    ),
    %% At 25 s: silent 16#1234 times out, RTCP-active 16#5678 stays
    {_, S5} = ?S:report(S4, false, 25000000),
    ?assertMatch(#{sources := [#{ssrc := 16#5678}]}, ?S:stats(S5)),
    %% 25 s after 16#5678's last RTCP (at 40 s): 16#5678 also times out
    S6 = ?S:timeout(S5, 40000000),
    ?assertMatch(#{sources := []}, ?S:stats(S6)),
    %% Reclaiming all 31 slots lets a new source enter after timeout
    Full = lists:foldl(
        fun(I, A) -> ?S:rtp(A, rtp_ssrc(1000 + I, 1), 0) end,
        ?S:new(port, undefined, <<"c">>),
        lists:seq(1, 31)
    ),
    ?assertEqual(31, length(maps:get(sources, ?S:stats(Full)))),
    FullDrop = ?S:rtp(Full, rtp_ssrc(9999, 1), 1000000),
    ?assertEqual(31, length(maps:get(sources, ?S:stats(FullDrop)))),
    %% With 32 members and avg_size=100, Td=6.4 s (5*Td=32 s) while all 31
    %% are active senders; at 26 s senders time out (2*Td=12.8 s) leaving 0
    %% senders, so Td=100*32/375=8.533 s (5*Td=42.667 s, RFC 3550 A.7).
    StillFull = ?S:timeout(FullDrop, 26000000),
    ?assertEqual(31, length(maps:get(sources, ?S:stats(StillFull)))),
    Cleared = ?S:timeout(StillFull, 43000000),
    ?assertEqual([], maps:get(sources, ?S:stats(Cleared))),
    Added = ?S:rtp(Cleared, rtp_ssrc(9999, 1), 43000000),
    ?assertMatch(#{sources := [#{ssrc := 9999}]}, ?S:stats(Added)).

%% RFC 3550 8.2: collision on RTP or RTCP queues an RTCP BYE for the old
%% SSRC (once a report was sent) and picks a distinct random SSRC; a
%% repeated collision from the same transport address is detected as a
%% loop and dropped without rotating SSRCs or flooding BYEs.
%% req: R3550-8.2-1
ssrc_collision_bye_and_loop_test() ->
    S0 = ?S:new(mux, undefined, <<"me@test">>),
    Me0 = ?S:ssrc(S0),
    %% Before any report went out: collision switches SSRC without BYE (6.3.7)
    {ok, Pre} = ?S:rtp_in(S0, rtp_ssrc(Me0, 1), 0, 8000, {?IP, 4000}),
    ?assertNotEqual(Me0, ?S:ssrc(Pre)),
    ?assertMatch({undefined, _}, ?S:take_bye(Pre)),
    %% After sending a report: collision queues BYE for old SSRC
    {Bin0, R0} = ?S:report(?S:new(mux, undefined, <<"me@test">>), false, 0),
    S1 = ?S:sent(R0, byte_size(Bin0)),
    Me1 = ?S:ssrc(S1),
    {ok, S2} = ?S:rtp_in(S1, rtp_ssrc(Me1, 1), 100000, 8000, {?IP, 4000}),
    Me2 = ?S:ssrc(S2),
    ?assertNotEqual(Me1, Me2),
    {ByeBin, S3} = ?S:take_bye(S2),
    ?assertNotEqual(undefined, ByeBin),
    ?assertMatch(
        {ok, [
            #{type := rr, ssrc := Me1, blocks := []},
            #{type := sdes, chunks := [{Me1, [{cname, <<"me@test">>}]}]},
            #{type := bye, ssrcs := [Me1]}
        ]},
        chappe_audio_rtcp:parse(ByeBin)
    ),
    ?assertMatch(
        #{collisions := 1, loops := 0, sources := [#{ssrc := Me1}]},
        ?S:stats(S3)
    ),
    %% Own loop from same RTP address: aborted, SSRC unchanged, no BYE
    {loop, S4} = ?S:rtp_in(S3, rtp_ssrc(Me2, 2), 200000, 8000, {?IP, 4000}),
    ?assertEqual(Me2, ?S:ssrc(S4)),
    ?assertMatch({undefined, _}, ?S:take_bye(S4)),
    ?assertMatch(#{collisions := 1, loops := 1}, ?S:stats(S4)),
    %% RTCP RR collision from RTCP address: BYE queued and SSRC rotated
    RrCol = <<16#80, 201, 0, 1, Me2:32>>,
    S5 = ?S:input(S4, RrCol, {?IP, 4001}, 300000),
    Me3 = ?S:ssrc(S5),
    ?assertNotEqual(Me2, Me3),
    {ByeBin2, S6} = ?S:take_bye(S5),
    ?assertMatch(
        {ok, [_, _, #{type := bye, ssrcs := [Me2]}]},
        chappe_audio_rtcp:parse(ByeBin2)
    ),
    %% Repeated RTCP collision from same RTCP address: loop, no BYE/churn
    RrLoop = <<16#80, 201, 0, 1, Me3:32>>,
    S7 = ?S:input(S6, RrLoop, {?IP, 4001}, 400000),
    ?assertEqual(Me3, ?S:ssrc(S7)),
    ?assertMatch({undefined, _}, ?S:take_bye(S7)),
    ?assertMatch(#{collisions := 2, loops := 2}, ?S:stats(S7)).

%% RFC 7160 4.3 + RFC 8108 5.3.1: a compound RTCP packet carrying two SRs
%% from distinct SSRCs updates LSR/DLSR for both sources and divides
%% packet_size by the count of distinct reporting SSRCs (2) when updating
%% avg_rtcp_size; stacked RRs from a single SSRC still divide by 1.
%% req: R7160-02 R8108-01
multi_sr_compound_and_avg_size_test() ->
    S0 = ?S:new(port, undefined, <<"c">>),
    S1 = ?S:rtp(S0, rtp_ssrc(16#1234, 1), 0),
    S2 = ?S:rtp(S1, rtp_ssrc(16#5678, 1), 0),
    Ntp1 = 16#B44DB70520000000,
    Ntp2 = 16#C55EC81640000000,
    Compound = chappe_audio_rtcp:build([
        #{
            type => sr,
            ssrc => 16#1234,
            ntp => Ntp1,
            ts => 160,
            packets => 1,
            octets => 160,
            blocks => []
        },
        #{
            type => sr,
            ssrc => 16#5678,
            ntp => Ntp2,
            ts => 320,
            packets => 1,
            octets => 320,
            blocks => []
        },
        #{
            type => sdes,
            chunks => [
                {16#1234, [{cname, <<"one">>}]},
                {16#5678, [{cname, <<"two">>}]}
            ]
        }
    ]),
    Avg0 = ?S:avg_size(S2),
    S3 = ?S:input(S2, Compound, {?IP, 6000}, 1000000),
    Expected2 = (byte_size(Compound) + 28) / 2 / 16 + Avg0 * 15 / 16,
    ?assert(abs(?S:avg_size(S3) - Expected2) < 1.0e-6),
    {Rep, _} = ?S:report(S3, false, 2000000),
    {ok, [#{type := rr, blocks := Blocks} | _]} = chappe_audio_rtcp:parse(Rep),
    BySsrc = maps:from_list([{Ssrc, B} || #{ssrc := Ssrc} = B <- Blocks]),
    ?assertMatch(
        #{lsr := 16#B7052000, dlsr := 65536}, maps:get(16#1234, BySsrc)
    ),
    ?assertMatch(
        #{lsr := 16#C8164000, dlsr := 65536}, maps:get(16#5678, BySsrc)
    ),
    %% Stacked RRs from one SSRC count as 1 reporting SSRC, not 2
    Stacked = chappe_audio_rtcp:build([
        #{type => rr, ssrc => 16#1234, blocks => []},
        #{type => rr, ssrc => 16#1234, blocks => []},
        #{type => sdes, chunks => [{16#1234, [{cname, <<"one">>}]}]}
    ]),
    Avg3 = ?S:avg_size(S3),
    S4 = ?S:input(S3, Stacked, {?IP, 6000}, 2000000),
    Expected1 = (byte_size(Stacked) + 28) / 16 + Avg3 * 15 / 16,
    ?assert(abs(?S:avg_size(S4) - Expected1) < 1.0e-6).

%% RFC 7160 4.3: RTP packets switching clock rates (8000 -> 16000 -> 8000)
%% on the same SSRC do not spike jitter when timestamps follow RFC 7160.
%% req: R7160-01
clock_rate_switch_jitter_test() ->
    Table4 = [
        {1, 8000, 0, 100000},
        {2, 8000, 160, 120000},
        {3, 8000, 320, 140000},
        {4, 8000, 480, 160000},
        {5, 16000, 640, 180000},
        {6, 16000, 960, 200000},
        {7, 16000, 1280, 220000},
        {8, 8000, 1600, 240000},
        {9, 8000, 1760, 260000}
    ],
    S = lists:foldl(
        fun({Seq, Rate, Ts, Us}, Acc) ->
            Pkt = <<16#80, 96, Seq:16, Ts:32, 16#1234:32, 0>>,
            ?S:rtp(Acc, Pkt, Us, Rate)
        end,
        ?S:new(port, undefined, <<"c">>),
        Table4
    ),
    ?assertMatch(
        #{sources := [#{ssrc := 16#1234, jitter := 0}]}, ?S:stats(S)
    ).
