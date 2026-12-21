%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc What one conference leg does on its own: open its sockets (RTP, and
%% RTCP on the next port when it is not multiplexed), filter and take
%% what arrives, send its share of the mix and its RTCP. Anything that
%% looks at other legs stays in chappe_mix_conf.
-module(chappe_mix_leg).

-include("chappe_mix_leg.hrl").

-export([open/3, socks/1, close/1, info/1]).
-export([accepts_rtp/2, accepts_rtcp/2, take/3, pop/1, send/3, advance/2]).
-export([is_event/2, event_codes/1, takes_events/2, send_event/5]).
-export([set_remote/2]).
-export([speaks/1, hears/1, mute_direction/2, hears_from/2]).
-export([rtcp_send/4]).

-export_type([addr/0]).

-define(ACTIVE, 64).

-type addr() :: {inet:ip_address(), inet:port_number()}.

%% A leg with id Id. Defaults: ip, rate, law and depth of the conference,
%% and the SSRC it starts under. The rate decides the format: G.711 (the
%% leg's law, else the room's) at 8 kHz, L16 at 16 kHz, where a law is a
%% bad option; pt is the payload type of an L16 leg (default 96), a bad
%% option at 8 kHz, where the law's static type is used. A dtmf_pt on the
%% audio's payload type is a bad option at both: every packet would be
%% taken as audio.
-spec open(pos_integer(), map(), map()) -> {ok, #leg{}} | {error, term()}.
open(Id, Opts, #{rate := Rate} = Dfl) ->
    maybe
        {ok, Codec, Pt} ?= codec(Rate, Opts, Dfl),
        ok ?= own_dtmf_pt(Opts, Pt),
        open(Id, Opts, Dfl, Codec, Pt)
    end.

own_dtmf_pt(#{dtmf_pt := Pt}, Pt) -> {error, {bad_option, dtmf_pt}};
own_dtmf_pt(_Opts, _Pt) -> ok.

codec(Rate, #{law := _}, _Dfl) when Rate =/= 8000 ->
    {error, {bad_option, law}};
codec(Rate, Opts, _Dfl) when Rate =/= 8000 ->
    {ok, l16, maps:get(pt, Opts, chappe_mix_fmt:pt(l16))};
codec(8000, #{pt := _}, _Dfl) ->
    {error, {bad_option, pt}};
codec(8000, Opts, #{law := Law}) ->
    L = maps:get(law, Opts, Law),
    {ok, L, chappe_mix_fmt:pt(L)}.

open(Id, Opts, Dfl, Codec, Pt) ->
    #{ip := Ip, rate := Rate, depth := Depth, ssrc := Ssrc} = Dfl,
    Rtcp = maps:get(rtcp, Opts, mux),
    case open_socks(Rtcp, Ip) of
        {ok, Sock, RtcpSock} ->
            {ok, Port} = inet:port(Sock),
            {ok, #leg{
                id = Id,
                sock = Sock,
                port = Port,
                remote = maps:get(remote, Opts, undefined),
                rate = Rate,
                codec = Codec,
                pt = Pt,
                ptime = maps:get(ptime, Opts, 20),
                direction = initial_direction(Opts),
                injected = maps:get(injected, Opts, false),
                dtmf_pt = maps:get(dtmf_pt, Opts, undefined),
                %% no events list from the far end: the DTMF digits only
                %% (RFC 4733 2.5.1.1)
                dtmf_events = maps:get(dtmf_events, Opts, lists:seq(0, 15)),
                name = maps:get(name, Opts, undefined),
                ref = maps:get(ref, Opts, undefined),
                jbuf = chappe_mix_jbuf:new(
                    Depth,
                    chappe_mix_fmt:fill(Codec),
                    maps:get(prefill_shrink, Dfl, false),
                    #{
                        frame => chappe_mix_fmt:frame(Rate),
                        width => chappe_mix_fmt:width(Codec)
                    }
                ),
                plc = chappe_mix_plc:new(Codec, chappe_mix_fmt:frame(Rate)),
                sess = chappe_mix_session:new(
                    Ssrc, erlang:monotonic_time(), Rate
                ),
                rtcp = Rtcp,
                rtcp_sock = RtcpSock,
                rtcp_remote = maps:get(rtcp_remote, Opts, undefined),
                rtcp_port =
                    case Rtcp of
                        mux -> Port;
                        pair -> Port + 1
                    end
            }};
        {error, _} = Err ->
            Err
    end.

sock_opts(Ip) -> [binary, {ip, Ip}, {active, ?ACTIVE}].

open_socks(mux, Ip) ->
    case gen_udp:open(0, sock_opts(Ip)) of
        {ok, Sock} -> {ok, Sock, undefined};
        {error, _} = Err -> Err
    end;
open_socks(pair, Ip) ->
    open_pair(Ip, 32).

%% RTP on an even port, RTCP on the next one (RFC 3550 11): take ports
%% from the kernel until one is even and its neighbour is free.
open_pair(_Ip, 0) ->
    {error, no_port_pair};
open_pair(Ip, Tries) ->
    case gen_udp:open(0, sock_opts(Ip)) of
        {ok, Sock} ->
            {ok, Port} = inet:port(Sock),
            case
                Port rem 2 =:= 0 andalso gen_udp:open(Port + 1, sock_opts(Ip))
            of
                {ok, RtcpSock} ->
                    {ok, Sock, RtcpSock};
                _ ->
                    gen_udp:close(Sock),
                    open_pair(Ip, Tries - 1)
            end;
        {error, _} = Err ->
            Err
    end.

-spec socks(#leg{}) -> [gen_udp:socket()].
socks(#leg{sock = Sock, rtcp_sock = undefined}) -> [Sock];
socks(#leg{sock = Sock, rtcp_sock = RtcpSock}) -> [Sock, RtcpSock].

-spec close(#leg{}) -> ok.
close(L) ->
    [gen_udp:close(Sock) || Sock <- socks(L)],
    ok.

-spec info(#leg{}) -> map().
info(#leg{} = L) ->
    maps:merge(
        maps:merge(
            maps:merge(
                chappe_mix_jbuf:stats(L#leg.jbuf),
                chappe_mix_plc:stats(L#leg.plc)
            ),
            chappe_mix_session:info(L#leg.sess)
        ),
        #{
            id => L#leg.id,
            port => L#leg.port,
            remote => L#leg.remote,
            source => L#leg.source,
            rate => L#leg.rate,
            law => L#leg.codec,
            pt => L#leg.pt,
            ptime => L#leg.ptime,
            mute => not speaks(L),
            direction => L#leg.direction,
            gain => L#leg.gain,
            injected => L#leg.injected,
            nohear => L#leg.nohear,
            tx => L#leg.tx,
            bad => L#leg.bad,
            other_pt => L#leg.other_pt,
            dtmf_pt => L#leg.dtmf_pt,
            dtmf_events => L#leg.dtmf_events,
            events => L#leg.events,
            events_sent => L#leg.events_sent,
            filtered => L#leg.filtered,
            rtcp => L#leg.rtcp,
            rtcp_port => L#leg.rtcp_port,
            rtcp_remote => L#leg.rtcp_remote,
            in_csrcs => L#leg.in_csrcs,
            ref => L#leg.ref
        }
    ).

%% A new far end (and the leg options that come with it): the source
%% latches are reset, so its first packet is taken. A telephone-event on
%% the leg's own payload type is refused, as at open/3.
-spec set_remote(map(), #leg{}) -> #leg{} | {error, {bad_option, dtmf_pt}}.
set_remote(#{remote := Remote} = Opts, #leg{pt = Pt} = L) ->
    case own_dtmf_pt(Opts, Pt) of
        ok -> remote(Remote, Opts, L);
        {error, _} = Err -> Err
    end.

remote(Remote, Opts, L) ->
    {Rtcp, RtcpPort} =
        case {L#leg.rtcp, maps:get(rtcp, Opts, undefined)} of
            {pair, mux} -> {mux, L#leg.port};
            {Cur, _} -> {Cur, L#leg.rtcp_port}
        end,
    L#leg{
        remote = Remote,
        source = undefined,
        rtcp_source = undefined,
        rtcp = Rtcp,
        rtcp_port = RtcpPort,
        %% a source that said BYE is not the new far end's
        sess = chappe_mix_session:clear_bye(L#leg.sess),
        %% a new far end: an RTCP address only if it comes with it
        rtcp_remote = maps:get(rtcp_remote, Opts, undefined),
        dtmf_pt = maps:get(dtmf_pt, Opts, L#leg.dtmf_pt),
        dtmf_events = maps:get(dtmf_events, Opts, L#leg.dtmf_events)
    }.

%% Whether the room takes this leg's audio into the mix.
-spec speaks(#leg{}) -> boolean().
speaks(#leg{direction = D}) -> D =:= sendrecv orelse D =:= recvonly.

%% Whether the room sends this leg anything.
-spec hears(#leg{}) -> boolean().
hears(#leg{direction = D}) -> D =:= sendrecv orelse D =:= sendonly.

%% Whether this leg hears leg Id: it hears the room, Id is not itself and
%% it was not told not to.
-spec hears_from(pos_integer(), #leg{}) -> boolean().
hears_from(Id, #leg{id = Mine, nohear = No} = L) ->
    Id =/= Mine andalso hears(L) andalso not lists:member(Id, No).

%% The direction a leg opens with: mute => true mutes it on top.
initial_direction(Opts) ->
    D = maps:get(direction, Opts, sendrecv),
    case maps:get(mute, Opts, false) of
        true -> mute_direction(D, true);
        false -> D
    end.

%% Muting is the room no longer taking from the leg; unmuting gives that
%% back. What the room sends the leg does not change.
-spec mute_direction(sendrecv | sendonly | recvonly | inactive, boolean()) ->
    sendrecv | sendonly | recvonly | inactive.
mute_direction(sendrecv, true) -> sendonly;
mute_direction(recvonly, true) -> inactive;
mute_direction(sendonly, false) -> sendrecv;
mute_direction(inactive, false) -> recvonly;
mute_direction(D, _) -> D.

%% ---- in ----

%% Once a source address is latched, RTP from anywhere else is dropped
%% and counted, except from the far end itself: a symmetric peer (RFC
%% 4961) sends from where it receives, so the far end the caller set wins
%% over a first packet that came another way (a NAT path that changed
%% when rtpengine learnt this leg's address).
-spec accepts_rtp(addr(), #leg{}) -> {boolean(), #leg{}}.
accepts_rtp(From, #leg{source = Source, remote = Remote} = L) when
    Source =/= undefined, Source =/= From, Remote =/= From
->
    {false, L#leg{filtered = L#leg.filtered + 1}};
accepts_rtp(_From, L) ->
    {true, L}.

%% On a shared port RTCP must come from the latched source; on its own
%% port the first sender is latched the same way.
-spec accepts_rtcp(addr(), #leg{}) -> {boolean(), #leg{}}.
accepts_rtcp(From, #leg{rtcp = pair, rtcp_source = undefined} = L) ->
    {true, L#leg{rtcp_source = From}};
accepts_rtcp(From, #leg{rtcp = pair, rtcp_source = From} = L) ->
    {true, L};
accepts_rtcp(From, #leg{rtcp = mux, source = Src} = L) when
    Src =:= undefined; Src =:= From
->
    {true, L};
accepts_rtcp(_From, L) ->
    {false, L#leg{filtered = L#leg.filtered + 1}}.

%% A packet the session took: latch the addresses (the far end moves the
%% source latch to itself), buffer the audio by its timestamp, whatever
%% its size. An L16 payload of an odd length is not whole samples: it is
%% counted as bad and not played.
-spec take(chappe_mix_rtp:packet(), addr(), #leg{}) -> #leg{}.
take(
    #{pt := PT, ssrc := Ssrc, seq := Seq, ts := Ts, payload := P} = Pkt, From, L
) ->
    L1 = L#leg{
        source = latch_source(L, From),
        remote = latch(L#leg.remote, From)
    },
    case PT =:= L#leg.pt of
        true when byte_size(P) rem 2 =/= 0, L#leg.codec =:= l16 ->
            L1#leg{bad = L1#leg.bad + 1};
        true ->
            J = chappe_mix_jbuf:push(Ssrc, Seq, Ts, P, L1#leg.jbuf),
            L1#leg{
                jbuf = spurt(Pkt, J),
                in_csrcs = maps:get(csrcs, Pkt, [])
            };
        false when PT =:= L#leg.dtmf_pt ->
            %% telephone-event: never mixed, the conference forwards it;
            %% the audio it stands in for is a pause, not a loss
            (stand_in(Ssrc, Seq, L1))#leg{events = L1#leg.events + 1};
        false ->
            %% comfort noise, anything else we do not mix: the same
            (stand_in(Ssrc, Seq, L1))#leg{other_pt = L1#leg.other_pt + 1}
    end.

%% The buffer keeps its slot: when playout reaches it, the concealment
%% ends (chappe_mix_jbuf:pop_why/1 says pause).
stand_in(Ssrc, Seq, #leg{jbuf = J} = L) ->
    L#leg{jbuf = chappe_mix_jbuf:stand_in(Ssrc, Seq, J)}.

%% A packet with the marker bit starts a talk spurt (RFC 3551 4.1): its
%% frame plays as it came, never cross-faded from a concealment.
spurt(#{marker := true, ssrc := Ssrc, seq := Seq}, J) ->
    chappe_mix_jbuf:spurt(Ssrc, Seq, J);
spurt(_Pkt, J) ->
    J.

%% A telephone-event packet of this leg's (RFC 4733).
-spec is_event(chappe_mix_rtp:packet(), #leg{}) -> boolean().
is_event(#{pt := PT}, #leg{dtmf_pt = PT}) -> PT =/= undefined;
is_event(_P, _L) -> false.

%% The event codes in an event payload: one per 4-octet report.
-spec event_codes(binary()) -> [0..255].
event_codes(<<E, _:3/binary, Rest/binary>>) -> [E | event_codes(Rest)];
event_codes(_) -> [].

%% Whether this leg takes events with these codes: it negotiated the
%% payload, lists every code, and has a far end.
-spec takes_events([0..255], #leg{}) -> boolean().
takes_events(_Codes, #leg{dtmf_pt = undefined}) ->
    false;
takes_events(_Codes, #leg{remote = undefined}) ->
    false;
takes_events(Codes, #leg{dtmf_events = Events}) ->
    Codes =/= [] andalso
        lists:all(fun(C) -> lists:member(C, Events) end, Codes).

latch(undefined, From) -> From;
latch(Addr, _From) -> Addr.

latch_source(#leg{remote = From}, From) -> From;
latch_source(#leg{source = Source}, From) -> latch(Source, From).

%% ---- out ----

%% This tick's 20 ms frame from the jitter buffer, as its payload (G.711
%% code words or L16 samples), or none. The buffer makes 20 ms frames out
%% of packets of any size. On a tick whose frame is lost, a leg the room
%% takes from plays the concealment of the last one (chappe_mix_plc),
%% for three ticks at most; a leg it does not take from conceals
%% nothing.
-spec pop(#leg{}) -> {#leg{}, binary() | none}.
pop(#leg{jbuf = J0, plc = P0} = L) ->
    {Frame, J1} = chappe_mix_jbuf:pop_why(J0),
    case speaks(L) of
        true -> out(chappe_mix_plc:next(Frame, P0), J1, L);
        false -> out({plain(Frame), chappe_mix_plc:pause(P0)}, J1, L)
    end.

out({silence, P}, J, L) -> {L#leg{jbuf = J, plc = P}, none};
out({Payload, P}, J, L) -> {L#leg{jbuf = J, plc = P}, Payload}.

plain(lost) -> silence;
plain(pause) -> silence;
plain(wait) -> silence;
plain(dry) -> silence;
plain({start, Payload}) -> Payload;
plain(Payload) -> Payload.

%% Send a mixed frame, already encoded in the leg's format (none:
%% silence), naming Csrcs, if the far end is known. The conference does
%% not call it for a leg the room sends nothing (see hears/1).
-spec send(#leg{}, binary() | none, [non_neg_integer()]) -> #leg{}.
send(#leg{remote = undefined} = L, _Mixed, _Csrcs) ->
    L;
send(#leg{remote = {Ip, Port}} = L, Mixed, Csrcs) ->
    Payload =
        case Mixed of
            none -> silence(L);
            _ -> Mixed
        end,
    #{ts := Ts} = chappe_mix_session:header(L#leg.sess),
    send_payload(L#leg.rate, L, Ip, Port, Ts, Payload, Csrcs).

send_payload(48000, L, Ip, Port, Ts, <<P1:960/binary, P2/binary>>, Csrcs) ->
    L1 = send_one(L, Ip, Port, Ts, P1, Csrcs),
    send_one(L1, Ip, Port, (Ts + 480) band 16#FFFFFFFF, P2, Csrcs);
send_payload(_Rate, L, Ip, Port, Ts, Payload, Csrcs) ->
    send_one(L, Ip, Port, Ts, Payload, Csrcs).

send_one(#leg{sess = Sess} = L, Ip, Port, Ts, Payload, Csrcs) ->
    Hdr = chappe_mix_session:header(Sess),
    Pkt = chappe_mix_rtp:build(Hdr#{
        ts => Ts,
        pt => L#leg.pt,
        %% a packet every tick, no silence suppression: M stays 0
        %% (RFC 3551 4.1)
        marker => false,
        csrcs => Csrcs,
        payload => Payload
    }),
    _ = gen_udp:send(L#leg.sock, Ip, Port, Pkt),
    L#leg{
        tx = L#leg.tx + 1,
        sess = chappe_mix_session:sent(Sess, Csrcs, byte_size(Payload), Ts)
    }.

%% Forward one telephone-event packet on this leg: its payload as it
%% came, on this leg's payload type, timestamp Ts on this leg's clock,
%% the next sequence number of this leg's stream (RFC 4733 2.1).
-spec send_event(#leg{}, 0..16#FFFFFFFF, boolean(), binary(), [
    non_neg_integer()
]) -> #leg{}.
send_event(
    #leg{remote = {Ip, Port}, sess = Sess} = L, Ts, Marker, Payload, Csrcs
) ->
    Hdr = chappe_mix_session:header(Sess),
    Pkt = chappe_mix_rtp:build(Hdr#{
        ts => Ts,
        pt => L#leg.dtmf_pt,
        marker => Marker,
        csrcs => Csrcs,
        payload => Payload
    }),
    _ = gen_udp:send(L#leg.sock, Ip, Port, Pkt),
    L#leg{
        events_sent = L#leg.events_sent + 1,
        sess = chappe_mix_session:sent_event(Sess, byte_size(Payload))
    }.

-spec advance(#leg{}, non_neg_integer()) -> #leg{}.
advance(#leg{sess = Sess} = L, Step) ->
    L#leg{sess = chappe_mix_session:advance(Sess, Step)}.

%% A frame of the format's silence, at the room's rate.
silence(#leg{codec = Codec, rate = Rate}) ->
    binary:copy(
        <<(chappe_mix_fmt:fill(Codec))>>,
        chappe_mix_fmt:frame(Rate) * chappe_mix_fmt:width(Codec)
    ).

%% Send the leg's compound packet (see chappe_mix_session:report/5),
%% Extra last, if it has somewhere to go.
-spec rtcp_send(#leg{}, binary(), fun((boolean()) -> list()), list()) -> #leg{}.
rtcp_send(#leg{sess = Sess} = L, Cname, Chunks, Extra) ->
    case rtcp_dest(L) of
        undefined ->
            L;
        {Ip, Port} ->
            {Pkt, Sess1} = chappe_mix_session:report(
                Sess, Cname, Chunks, Extra, erlang:monotonic_time(microsecond)
            ),
            Sock =
                case L#leg.rtcp of
                    mux -> L#leg.sock;
                    pair -> L#leg.rtcp_sock
                end,
            _ = gen_udp:send(Sock, Ip, Port, Pkt),
            L#leg{sess = Sess1}
    end.

%% Reports go where signalling said (RFC 3605), else where the RTP goes
%% or to the port after it (RFC 3550 11), not to wherever the far end's
%% RTCP comes from.
rtcp_dest(#leg{rtcp_remote = {_, _} = To}) -> To;
rtcp_dest(#leg{rtcp = mux, remote = Remote}) -> Remote;
rtcp_dest(#leg{rtcp = pair, remote = {Ip, Port}}) -> {Ip, Port + 1};
rtcp_dest(#leg{}) -> undefined.
