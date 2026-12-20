%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The RTCP session of one RTP receiver (chappe_audio_rtp), pure: the
%% receiver's SSRC and CNAME, its sources' reception statistics, what the
%% source's RTCP said, where the reports go, and the next report.
%% chappe_audio_rtp keeps the sockets, the SRTCP key and the timer;
%% chappe_audio_rtcp has the packets and the statistics of one source.
%%
%% The receiver and its sources are the members of the session, the
%% sources that sent RTP within 2*Td its senders (RFC 3550 6.2, 6.3.5,
%% A.7); at most 31 sources are kept, one RR's worth. A source silent for
%% 5*Td (at least 25 s) is timed out and removed from the member table
%% (6.3.5). A source that sends BYE is marked as gone (6.2.1): for
%% ?BYE_GRACE_US after it, a straggler that UDP reordered behind the BYE
%% (a sequence number at or below the highest one at the BYE) counts
%% against its entry, so its statistics do not start again, but it is
%% left out of the reports and of the member count. A newer sequence
%% number is the source sending again under the same SSRC: the mark ends
%% and the entry goes on (A.1). Past the grace the entry is removed, at
%% the next report, timeout check, or packet of that source.
%%
%% SSRC collisions and loops (RFC 3550 8.2): when an RTP or RTCP packet
%% carries our own SSRC, a first sighting from a source transport address
%% records the address in the bounded conflict table, queues an RTCP BYE
%% for the old SSRC (when we have sent at least one report, 6.3.7), and
%% picks a fresh random SSRC not present in the source table. A subsequent
%% collision with our SSRC from an address already in the conflict table
%% is treated as a loop of our own traffic and dropped without rotating
%% SSRCs or sending another BYE.
%%
%% The functions taking Now (microseconds, monotonic) are the pure core;
%% the others read the clock.
-module(chappe_audio_rtp_rtcp).

-export([new/3, mode/1, ssrc/1, avg_size/1]).
-export([rtp/2, rtp/3, rtp/4, rtp_in/5, input/3, input/4]).
-export([interval/1, timeout/2, report/2, report/3, take_bye/1, sent/2]).
-export([has_sent/1, dest/3, stats/1]).

-export_type([session/0, mode/0, addr/0]).

-type mode() :: mux | port.
-type addr() :: {inet:ip_address(), inet:port_number()}.
-type conflict_key() :: {rtp | rtcp, addr() | undefined}.

-record(session, {
    mode :: mode(),
    %% where the source's RTCP came from, and the RTCP address its SDP gave
    from :: addr() | undefined,
    remote :: addr() | undefined,
    ssrc :: chappe_audio_rtcp:ssrc(),
    cname :: binary(),
    sources = #{} :: #{chappe_audio_rtcp:ssrc() => chappe_audio_rtcp:src()},
    %% last RTP or RTCP packet time per source (monotonic microseconds)
    heard_at = #{} :: #{chappe_audio_rtcp:ssrc() => integer()},
    %% last RTP packet time per active sender (monotonic microseconds)
    rtp_at = #{} :: #{chappe_audio_rtcp:ssrc() => integer()},
    %% the sources that sent BYE: when (microseconds, monotonic), and
    %% their highest sequence number then (none before any RTP)
    byes = #{} :: #{
        chappe_audio_rtcp:ssrc() => {integer(), 0..65535 | undefined}
    },
    %% conflicting source transport addresses (RFC 3550 8.2), bounded
    conflicts = #{} :: #{conflict_key() => integer()},
    %% queued compound RTCP BYE packet for an old colliding SSRC
    pending_bye :: binary() | undefined,
    avg_size = 100.0 :: float(),
    initial = true :: boolean(),
    sent = 0 :: non_neg_integer(),
    received = 0 :: non_neg_integer(),
    collisions = 0 :: non_neg_integer(),
    loops = 0 :: non_neg_integer()
}).

-opaque session() :: #session{}.

%% the sources one RR reports on
-define(MAX_SOURCES, 31).
%% how long a source's entry outlives its BYE: the 5 s minimum report
%% interval (6.2); UDP reordering is far shorter
-define(BYE_GRACE_US, 5000000).
%% RFC 3550 6.3.5 timeout multipliers: M=5 for members, 2 for senders
-define(MEMBER_MULT, 5).
-define(SENDER_MULT, 2).
%% RFC 3550 8.2: conflict list entries expire after 10 report intervals
-define(CONFLICT_MULT, 10).
-define(MAX_CONFLICTS, 8).
-define(SSRC_DRAWS, 16).

%% A session in Mode, with the source's RTCP address from its SDP (or
%% undefined) and the receiver's CNAME.
-spec new(mode(), addr() | undefined, binary()) -> session().
new(Mode, Remote, Cname) ->
    #session{mode = Mode, remote = Remote, ssrc = new_ssrc(), cname = Cname}.

-spec mode(session()) -> mode().
mode(#session{mode = M}) -> M.

-spec ssrc(session()) -> chappe_audio_rtcp:ssrc().
ssrc(#session{ssrc = Ssrc}) -> Ssrc.

-spec avg_size(session()) -> float().
avg_size(#session{avg_size = Avg}) -> Avg.

%% An RTP packet of a source, in its statistics (A.1, A.8); arrival in
%% units of the 8000 Hz G.711 clock. RTCP and what does not parse count
%% for nothing.
-spec rtp(session(), binary()) -> session().
rtp(S, Packet) ->
    rtp(S, Packet, erlang:monotonic_time(microsecond)).

-spec rtp(session(), binary(), integer()) -> session().
rtp(S, Packet, Now) ->
    rtp(S, Packet, Now, 8000).

%% rtp/3 for a payload on a clock of Rate Hz (L16/16000: 16000), so the
%% jitter is in its timestamp units (RFC 3550 6.4.1).
-spec rtp(session(), binary(), integer(), pos_integer()) -> session().
rtp(S, Packet, Now, Rate) ->
    {_, S1} = rtp_in(S, Packet, Now, Rate, undefined),
    S1.

%% Like rtp/4, with the source transport address From for RFC 3550 8.2
%% collision resolution and loop detection. Returns {loop, S1} when the
%% packet is our own looped traffic and must be aborted.
-spec rtp_in(
    session(), binary(), integer(), pos_integer(), addr() | undefined
) ->
    {ok | loop, session()}.
rtp_in(S, Packet, Now, Rate, From) ->
    %% RFC 5761 4: SR to XR and the feedback types are RTCP, never RTP
    case chappe_audio_rtcp:is_rtcp(Packet) of
        true -> {ok, S};
        false -> rtp_stats(S, Packet, Now, Rate, From)
    end.

rtp_stats(
    S0,
    <<2:2, _:6, _M:1, _PT:7, Seq:16, Ts:32, Ssrc:32, _/binary>>,
    Now,
    Rate,
    From
) ->
    case check_collision({rtp, From}, Ssrc, Now, S0) of
        {loop, S1} ->
            {loop, S1};
        {ok, S1} ->
            S2 = resume(Ssrc, Seq, expire(Ssrc, Now, S1)),
            S3 = with_source(
                Ssrc,
                fun(Src) ->
                    chappe_audio_rtcp:src_rtp(Src, Seq, Ts, Now, Rate)
                end,
                Now,
                true,
                S2
            ),
            {ok, S3}
    end;
rtp_stats(S, _Packet, _Now, _Rate, _From) ->
    {ok, S}.

%% A compound packet of the source, plain, from From: SR, RR, SDES CNAME
%% and BYE are read and other packets ignored (6.1); one that does not
%% parse (A.2) is dropped.
-spec input(session(), binary(), addr()) -> session().
input(S, Packet, From) ->
    input(S, Packet, From, erlang:monotonic_time(microsecond)).

-spec input(session(), binary(), addr(), integer()) -> session().
input(S, Packet, From, Now) ->
    case chappe_audio_rtcp:parse(Packet) of
        {ok, Parts} ->
            Reporting = chappe_audio_rtcp:reporting_ssrcs(Parts),
            lists:foldl(
                fun(Part, A) -> part(Part, From, Now, A) end,
                S#session{
                    from = From,
                    received = S#session.received + 1,
                    avg_size = chappe_audio_rtcp:avg_size(
                        S#session.avg_size, byte_size(Packet), Reporting
                    )
                },
                Parts
            );
        {error, invalid} ->
            S
    end.

part(#{type := sr, ssrc := Ssrc, ntp := Ntp}, From, Now, S0) ->
    case check_collision({rtcp, From}, Ssrc, Now, S0) of
        {loop, S1} ->
            S1;
        {ok, S1} ->
            with_source(
                Ssrc,
                fun(Src) -> chappe_audio_rtcp:src_sr(Src, Ntp, Now) end,
                Now,
                false,
                expire(Ssrc, Now, S1)
            )
    end;
part(#{type := rr, ssrc := Ssrc}, From, Now, S0) ->
    case check_collision({rtcp, From}, Ssrc, Now, S0) of
        {loop, S1} ->
            S1;
        {ok, S1} ->
            touch_if_known(Ssrc, Now, expire(Ssrc, Now, S1))
    end;
part(#{type := sdes, chunks := Chunks}, From, Now, S) ->
    lists:foldl(
        fun(Chunk, A) -> sdes_chunk(Chunk, From, Now, A) end, S, Chunks
    );
part(#{type := bye, ssrcs := Ssrcs}, _From, Now, S) ->
    lists:foldl(fun(Ssrc, A) -> bye(Ssrc, Now, A) end, S, Ssrcs);
part(_Part, _From, _Now, S) ->
    S.

sdes_chunk({Ssrc, Items}, From, Now, S0) ->
    case check_collision({rtcp, From}, Ssrc, Now, S0) of
        {loop, S1} ->
            S1;
        {ok, S1} ->
            case lists:keyfind(cname, 1, Items) of
                {cname, C} ->
                    with_source(
                        Ssrc,
                        fun(Src) -> chappe_audio_rtcp:src_cname(Src, C) end,
                        Now,
                        false,
                        S1
                    );
                false ->
                    touch_if_known(Ssrc, Now, S1)
            end
    end.

touch_if_known(Ssrc, Now, #session{sources = Srcs, heard_at = Heard} = S) ->
    case is_map_key(Ssrc, Srcs) of
        true -> S#session{heard_at = Heard#{Ssrc => Now}};
        false -> S
    end.

%% a known source marked as gone at its first BYE; a BYE for a source
%% never heard creates nothing
bye(Ssrc, Now, #session{sources = Srcs, byes = Byes, rtp_at = RtpAt} = S) ->
    case Srcs of
        #{Ssrc := Src} when not is_map_key(Ssrc, Byes) ->
            S#session{
                byes = Byes#{Ssrc => {Now, highest(Src)}},
                rtp_at = maps:remove(Ssrc, RtpAt)
            };
        #{} ->
            S
    end.

highest(Src) ->
    case chappe_audio_rtcp:src_info(Src) of
        #{received := 0} -> undefined;
        #{highest := H} -> H band 16#FFFF
    end.

%% a marked source sending a sequence number newer than its highest at
%% the BYE (A.1, modulo 2^16) is back: the mark ends
resume(Ssrc, Seq, #session{byes = Byes} = S) ->
    case Byes of
        #{Ssrc := {_, High}} ->
            case newer(Seq, High) of
                true -> S#session{byes = maps:remove(Ssrc, Byes)};
                false -> S
            end;
        #{} ->
            S
    end.

%% Seq after High in sequence space; any packet when no RTP came before
newer(_Seq, undefined) ->
    true;
newer(Seq, High) ->
    D = (Seq - High) band 16#FFFF,
    D >= 1 andalso D < 16#8000.

%% the entry of a source whose BYE grace is over, removed
expire(Ssrc, Now, #session{byes = Byes} = S) ->
    case Byes of
        #{Ssrc := {At, _}} when Now - At >= ?BYE_GRACE_US ->
            drop_source(Ssrc, S);
        #{} ->
            S
    end.

drop_source(
    Ssrc,
    #session{
        sources = Srcs, byes = Byes, heard_at = Heard, rtp_at = RtpAt
    } = S
) ->
    S#session{
        sources = maps:remove(Ssrc, Srcs),
        byes = maps:remove(Ssrc, Byes),
        heard_at = maps:remove(Ssrc, Heard),
        rtp_at = maps:remove(Ssrc, RtpAt)
    }.

%% RFC 3550 6.3.5: time out BYE-marked sources past grace, members silent
%% for 5*Td (at least 25 s), senders silent for 2*Td (at least 10 s), and
%% stale conflict entries past 10*Td (8.2).
-spec timeout(session(), integer()) -> session().
timeout(S0, Now) ->
    expire_all(Now, S0).

expire_all(Now, S0) ->
    S1 = maps:fold(
        fun(Ssrc, _, A) -> expire(Ssrc, Now, A) end, S0, S0#session.byes
    ),
    TdUs = td_us(S1),
    MemberCut = ?MEMBER_MULT * TdUs,
    SenderCut = ?SENDER_MULT * TdUs,
    ConflictCut = ?CONFLICT_MULT * TdUs,
    S2 = maps:fold(
        fun(Ssrc, _Src, A) ->
            case is_map_key(Ssrc, A#session.byes) of
                true ->
                    A;
                false ->
                    Last = maps:get(Ssrc, A#session.heard_at, Now),
                    case Now - Last >= MemberCut of
                        true -> drop_source(Ssrc, A);
                        false -> A
                    end
            end
        end,
        S1,
        S1#session.sources
    ),
    RtpAt1 = maps:filter(
        fun(_Ssrc, At) -> Now - At < SenderCut end,
        S2#session.rtp_at
    ),
    Conflicts1 = maps:filter(
        fun(_Key, At) -> Now - At < ConflictCut end,
        S2#session.conflicts
    ),
    S2#session{rtp_at = RtpAt1, conflicts = Conflicts1}.

td_us(#session{
    sources = Srcs, byes = Byes, rtp_at = RtpAt, avg_size = Avg
}) ->
    Active = max(0, map_size(Srcs) - map_size(Byes)),
    Senders = active_senders(RtpAt, Byes),
    chappe_audio_rtcp:td_ms(max(2, Active + 1), Senders, false, Avg, false) *
        1000.

%% RFC 3550 8.2: collision resolution and loop detection against our own SSRC
check_collision(Key, Ssrc, Now, #session{ssrc = Ssrc} = S) ->
    case maps:is_key(Key, S#session.conflicts) of
        true ->
            {loop, S#session{
                conflicts = (S#session.conflicts)#{Key => Now},
                loops = S#session.loops + 1
            }};
        false ->
            Conflicts1 = put_conflict(Key, Now, S#session.conflicts),
            Bye =
                case has_sent(S) of
                    true -> build_bye(Ssrc, S#session.cname);
                    false -> S#session.pending_bye
                end,
            NewSsrc = pick_ssrc(Ssrc, S#session.sources),
            {ok, S#session{
                ssrc = NewSsrc,
                conflicts = Conflicts1,
                pending_bye = Bye,
                collisions = S#session.collisions + 1
            }}
    end;
check_collision(_Key, _Ssrc, _Now, S) ->
    {ok, S}.

put_conflict(Key, Now, Conflicts) when map_size(Conflicts) < ?MAX_CONFLICTS ->
    Conflicts#{Key => Now};
put_conflict(Key, Now, Conflicts) ->
    {Oldest, _} = lists:foldl(
        fun
            ({K, T}, undefined) -> {K, T};
            ({K, T}, {_, Best}) when T < Best -> {K, T};
            (_, Acc) -> Acc
        end,
        undefined,
        maps:to_list(Conflicts)
    ),
    (maps:remove(Oldest, Conflicts))#{Key => Now}.

build_bye(Ssrc, Cname) ->
    chappe_audio_rtcp:build([
        #{type => rr, ssrc => Ssrc, blocks => []},
        #{type => sdes, chunks => [{Ssrc, [{cname, Cname}]}]},
        #{type => bye, ssrcs => [Ssrc]}
    ]).

%% RFC 3550 8.2: a new candidate SSRC must not equal Old or any known source
pick_ssrc(Old, Srcs) ->
    pick_ssrc(Old, Srcs, ?SSRC_DRAWS).

pick_ssrc(Old, Srcs, 0) ->
    step_ssrc((Old + 1) band 16#FFFFFFFF, Old, Srcs);
pick_ssrc(Old, Srcs, Left) ->
    Cand = new_ssrc(),
    case Cand =:= Old orelse is_map_key(Cand, Srcs) of
        true -> pick_ssrc(Old, Srcs, Left - 1);
        false -> Cand
    end.

step_ssrc(Cand, Old, Srcs) ->
    case Cand =:= Old orelse is_map_key(Cand, Srcs) of
        true -> step_ssrc((Cand + 1) band 16#FFFFFFFF, Old, Srcs);
        false -> Cand
    end.

%% a source's statistics updated, a new one only while there is room
with_source(
    Ssrc,
    Fun,
    Now,
    IsRtp,
    #session{sources = Srcs, heard_at = Heard, rtp_at = RtpAt} = S
) ->
    case Srcs of
        #{Ssrc := Src} ->
            S#session{
                sources = Srcs#{Ssrc := Fun(Src)},
                heard_at = Heard#{Ssrc => Now},
                rtp_at = maybe_rtp(IsRtp, Ssrc, Now, RtpAt)
            };
        #{} when map_size(Srcs) < ?MAX_SOURCES ->
            S#session{
                sources = Srcs#{Ssrc => Fun(chappe_audio_rtcp:src_new(Ssrc))},
                heard_at = Heard#{Ssrc => Now},
                rtp_at = maybe_rtp(IsRtp, Ssrc, Now, RtpAt)
            };
        #{} ->
            S
    end.

maybe_rtp(true, Ssrc, Now, RtpAt) -> RtpAt#{Ssrc => Now};
maybe_rtp(false, _Ssrc, _Now, RtpAt) -> RtpAt.

new_ssrc() ->
    <<Ssrc:32>> = crypto:strong_rand_bytes(4),
    Ssrc.

active_senders(RtpAt, Byes) ->
    maps:fold(
        fun(Ssrc, _, Acc) ->
            case is_map_key(Ssrc, Byes) of
                true -> Acc;
                false -> Acc + 1
            end
        end,
        0,
        RtpAt
    ).

%% The time to the next report in ms (6.2, A.7).
-spec interval(session()) -> pos_integer().
interval(#session{
    sources = Srcs,
    byes = Byes,
    rtp_at = RtpAt,
    avg_size = Avg,
    initial = Initial
}) ->
    %% a source that sent BYE is no longer a member
    N = max(0, map_size(Srcs) - map_size(Byes)),
    Senders = active_senders(RtpAt, Byes),
    chappe_audio_rtcp:interval(max(2, N + 1), Senders, false, Avg, Initial).

%% Take any queued RTCP BYE packet generated by an SSRC collision (8.2).
-spec take_bye(session()) -> {binary() | undefined, session()}.
take_bye(#session{pending_bye = Bye} = S) ->
    {Bye, S#session{pending_bye = undefined}}.

%% The next compound packet, plain: an RR with a block per source heard
%% since the last one (an empty RR when none was, 6.4.2), SDES with the
%% CNAME (6.1), and with Bye a BYE (6.3.7). A source that sent BYE has
%% no block (6.2.1).
-spec report(session(), boolean()) -> {binary(), session()}.
report(S, Bye) ->
    report(S, Bye, erlang:monotonic_time(microsecond)).

-spec report(session(), boolean(), integer()) -> {binary(), session()}.
report(S0, Bye, Now) ->
    #session{sources = Srcs, byes = Byes, ssrc = Me, cname = Cname} =
        S = expire_all(Now, S0),
    {Blocks, Srcs1} = maps:fold(
        fun(Ssrc, Src, {Bs, Acc}) ->
            case
                chappe_audio_rtcp:src_heard(Src) andalso
                    not is_map_key(Ssrc, Byes)
            of
                true ->
                    {B, Src1} = chappe_audio_rtcp:block(Src, Now),
                    {[B | Bs], Acc#{Ssrc := Src1}};
                false ->
                    {Bs, Acc}
            end
        end,
        {[], Srcs},
        Srcs
    ),
    Parts =
        [
            #{type => rr, ssrc => Me, blocks => lists:reverse(Blocks)},
            #{type => sdes, chunks => [{Me, [{cname, Cname}]}]}
        ] ++ [#{type => bye, ssrcs => [Me]} || Bye],
    {chappe_audio_rtcp:build(Parts), S#session{sources = Srcs1}}.

%% A packet of Size octets went out.
-spec sent(session(), non_neg_integer()) -> session().
sent(#session{sent = N, avg_size = Avg} = S, Size) ->
    S#session{
        initial = false,
        sent = N + 1,
        avg_size = chappe_audio_rtcp:avg_size(Avg, Size)
    }.

%% Whether a report went out: a BYE needs one first (6.3.7).
-spec has_sent(session()) -> boolean().
has_sent(#session{sent = N}) -> N > 0.

%% Where reports go, given the RTP source latched and the remote address
%% of its SDP: where the source's RTCP came from; else its RTP address
%% (mux) or the port above it (port, 11), or the RTCP address its SDP
%% gave; else remote. A source on port 65535 has no port above it, and
%% so no report.
-spec dest(session(), addr() | undefined, addr() | undefined) ->
    addr() | undefined.
dest(#session{from = {_, _} = F}, _Latched, _Remote) -> F;
dest(#session{mode = mux}, {_, _} = L, _Remote) -> L;
dest(#session{mode = mux}, undefined, Remote) -> Remote;
dest(#session{mode = port, remote = {_, _} = R}, _Latched, _Remote) -> R;
dest(#session{mode = port}, {Ip, P}, _Remote) -> above(Ip, P);
dest(#session{mode = port}, undefined, {Ip, P}) -> above(Ip, P);
dest(#session{}, _Latched, _Remote) -> undefined.

%% a source on the last port has no port above it: no report goes
above(Ip, P) when P < 65535 -> {Ip, P + 1};
above(_Ip, _P) -> undefined.

%% What stats/1 of the receiver adds.
-spec stats(session()) ->
    #{
        rtcp_sent := non_neg_integer(),
        rtcp_received := non_neg_integer(),
        collisions := non_neg_integer(),
        loops := non_neg_integer(),
        sources := [map()]
    }.
stats(#session{
    sent = Sent,
    received = Received,
    collisions = Collisions,
    loops = Loops,
    sources = Srcs
}) ->
    #{
        rtcp_sent => Sent,
        rtcp_received => Received,
        collisions => Collisions,
        loops => Loops,
        sources => [
            chappe_audio_rtcp:src_info(Src)
         || {_, Src} <- lists:sort(maps:to_list(Srcs))
        ]
    }.
