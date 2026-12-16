%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Bidirectional plain RTP/AVP media endpoint worker, one process per
%% endpoint under chappe_audio_ep_sup.
%%
%% Speaks PCMA, PCMU, L16/16000, or L16/48000 (10 ms packetization at 48 kHz
%% to stay under a 1500-byte MTU) plus RFC 4733 telephone-event. rtpengine
%% sits in front for SRTP, DTLS, ICE, and codec transcoding (ADR 0004/0018).
%%
%% Owner messages always have the shape {Tag, Ep, Event} (Tag defaults to
%% chappe_audio_ep): {dtmf, Digit}, {play_done, Ref, Reason},
%% {record_done, Ref, Info}, {detector, Name, Event}.
-module(chappe_audio_ep).
-behaviour(gen_server).

-export([
    start/1,
    start_link/1,
    stop/1,
    port/1,
    info/1,
    set_remote/2,
    play/2,
    play/3,
    stop_play/1,
    stream_start/1,
    stream_start/2,
    push_pcm/3,
    stream_end/2,
    send_dtmf/2,
    send_dtmf/3,
    record_start/2,
    record_stop/1,
    set_echo/2,
    set_mute/3,
    tap/2,
    untap/2,
    add_detector/3,
    remove_detector/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-export_type([opts/0, codec/0, rate/0]).

-define(TICK_MS, 20).
-define(SOCKET_ACTIVE, 64).
-define(MAX_RX_FRAMES, 5).

-type rate() :: chappe_audio_ep_rtp:rate().
-type codec() :: chappe_audio_ep_rtp:codec().
-type addr() :: chappe_audio_ep_rtp:addr().

-type opts() :: #{
    owner => pid(),
    ip => inet:ip_address(),
    ports => {inet:port_number(), inet:port_number()} | undefined,
    rate => rate(),
    codec => codec(),
    pt => 0..127,
    dtmf_pt => 0..127 | undefined,
    remote => addr() | undefined,
    tag => atom(),
    max_queue => pos_integer(),
    dtmf_max_queue => pos_integer()
}.

-record(state, {
    sock :: gen_udp:socket(),
    port :: inet:port_number(),
    owner :: pid(),
    owner_mon :: reference(),
    tag :: atom(),
    max_queue :: pos_integer(),
    fmt :: chappe_audio_ep_rtp:fmt(),
    net :: map(),
    media :: chappe_audio_ep_media:media(),
    dtmf :: #{rx := chappe_audio_dtmf:rx(), tx := chappe_audio_dtmf:tx()},
    flags :: map(),
    taps = #{} :: map(),
    detectors = #{} :: map(),
    stats = #{
        rx_packets => 0,
        tx_packets => 0,
        dtmf_rx => 0,
        dtmf_tx => 0,
        dropped => 0
    } :: map()
}).

-type state() :: #state{}.

%% ---- public API ----

-spec start(opts()) -> {ok, pid()} | {error, term()}.
start(Opts) when is_map(Opts) ->
    Owner = maps:get(owner, Opts, self()),
    case chappe_audio_ep_rtp:validate_opts(Opts#{owner => Owner}) of
        {ok, Valid} ->
            try
                supervisor:start_child(chappe_audio_ep_sup, [Valid])
            catch
                exit:{noproc, _} -> {error, not_started}
            end;
        {error, _} = Err ->
            Err
    end;
start(_) ->
    {error, badarg}.

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Valid) ->
    gen_server:start_link(?MODULE, Valid, []).

-spec stop(pid()) -> ok.
stop(Ep) ->
    try
        gen_server:call(Ep, stop, 5000)
    catch
        exit:_ -> ok
    end.

-spec port(pid()) -> inet:port_number().
port(Ep) -> gen_server:call(Ep, port, 5000).

-spec info(pid()) -> map().
info(Ep) -> gen_server:call(Ep, info, 5000).

-spec set_remote(pid(), addr() | map()) -> ok | {error, term()}.
set_remote(Ep, {Ip, Port}) when is_tuple(Ip), is_integer(Port) ->
    set_remote(Ep, #{remote => {Ip, Port}});
set_remote(Ep, Opts) when is_map(Opts) ->
    gen_server:call(Ep, {ctl, {set_remote, Opts}}, 5000);
set_remote(_, _) ->
    {error, badarg}.

-spec play(pid(), chappe_audio_ep_media:source()) ->
    {ok, reference()} | {error, term()}.
play(Ep, Source) -> play(Ep, Source, #{}).

-spec play(
    pid(),
    chappe_audio_ep_media:source(),
    chappe_audio_ep_media:play_opts()
) -> {ok, reference()} | {error, term()}.
play(Ep, Source, Opts) ->
    gen_server:call(Ep, {media, {play, Source, Opts}}, 5000).

-spec stop_play(pid()) -> ok.
stop_play(Ep) -> gen_server:call(Ep, {media, stop_play}, 5000).

-spec stream_start(pid()) -> {ok, reference()} | {error, term()}.
stream_start(Ep) -> stream_start(Ep, #{}).

-spec stream_start(pid(), map()) -> {ok, reference()} | {error, term()}.
stream_start(Ep, Opts) ->
    gen_server:call(Ep, {media, {stream_start, Opts}}, 5000).

-spec push_pcm(pid(), reference(), binary()) -> ok | {error, term()}.
push_pcm(Ep, Ref, Chunk) ->
    gen_server:call(Ep, {media, {push_pcm, Ref, Chunk}}, 5000).

-spec stream_end(pid(), reference()) -> ok | {error, term()}.
stream_end(Ep, Ref) ->
    gen_server:call(Ep, {media, {stream_end, Ref}}, 5000).

-spec send_dtmf(pid(), iodata()) -> ok | {error, term()}.
send_dtmf(Ep, Digits) -> send_dtmf(Ep, Digits, #{}).

-spec send_dtmf(pid(), iodata(), chappe_audio_dtmf:tx_opts()) ->
    ok | {error, term()}.
send_dtmf(Ep, Digits, Opts) ->
    gen_server:call(Ep, {ctl, {send_dtmf, Digits, Opts}}, 5000).

-spec record_start(pid(), chappe_audio_ep_media:rec_opts()) ->
    {ok, reference()} | {error, term()}.
record_start(Ep, Opts) ->
    gen_server:call(Ep, {media, {record_start, Opts}}, 5000).

-spec record_stop(pid()) -> {ok, map()} | {error, term()}.
record_stop(Ep) -> gen_server:call(Ep, {media, record_stop}, 5000).

-spec set_echo(pid(), boolean()) -> ok | {error, badarg}.
set_echo(Ep, Bool) when is_boolean(Bool) ->
    gen_server:call(Ep, {ctl, {set_echo, Bool}}, 5000);
set_echo(_, _) ->
    {error, badarg}.

-spec set_mute(pid(), read | write, boolean()) -> ok | {error, badarg}.
set_mute(Ep, read, Bool) when is_boolean(Bool) ->
    gen_server:call(Ep, {ctl, {set_mute, read, Bool}}, 5000);
set_mute(Ep, write, Bool) when is_boolean(Bool) ->
    gen_server:call(Ep, {ctl, {set_mute, write, Bool}}, 5000);
set_mute(_, _, _) ->
    {error, badarg}.

-spec tap(pid(), pid() | map()) -> ok | {error, badarg}.
tap(Ep, Pid) when is_pid(Pid) -> tap(Ep, #{pid => Pid});
tap(Ep, #{pid := Pid} = Opts) when is_pid(Pid) ->
    gen_server:call(Ep, {ctl, {tap, Opts}}, 5000);
tap(_, _) ->
    {error, badarg}.

-spec untap(pid(), pid()) -> ok.
untap(Ep, Pid) when is_pid(Pid) ->
    gen_server:call(Ep, {ctl, {untap, Pid}}, 5000).

-spec add_detector(
    pid(), term(), {fun((binary(), term()) -> {[term()], term()}), term()}
) -> ok | {error, badarg}.
add_detector(Ep, Name, {Fun, Acc}) when is_function(Fun, 2) ->
    gen_server:call(Ep, {ctl, {add_detector, Name, {Fun, Acc}}}, 5000);
add_detector(_, _, _) ->
    {error, badarg}.

-spec remove_detector(pid(), term()) -> ok.
remove_detector(Ep, Name) ->
    gen_server:call(Ep, {ctl, {remove_detector, Name}}, 5000).

%% ---- gen_server ----

-spec init(map()) -> {ok, state()} | {stop, term()}.
init(#{
    owner := Owner,
    ip := Ip,
    ports := Ports,
    rate := Rate,
    codec := Codec,
    pt := Pt,
    dtmf_pt := DtmfPt,
    remote := Remote,
    tag := Tag,
    max_queue := MaxQ,
    dtmf_max_queue := DtmfMaxQ
}) ->
    case chappe_audio_ep_rtp:open_socket(Ip, Ports, ?SOCKET_ACTIVE) of
        {ok, Sock, Port} ->
            <<Ssrc:32, Seq:16, Ts:32>> = crypto:strong_rand_bytes(10),
            Net = #{
                remote => Remote,
                latched => undefined,
                ssrc => Ssrc,
                seq => Seq,
                ts => Ts,
                next_tick => erlang:monotonic_time(millisecond) + ?TICK_MS,
                tick_ref => erlang:send_after(?TICK_MS, self(), tick)
            },
            {ok, #state{
                sock = Sock,
                port = Port,
                owner = Owner,
                owner_mon = monitor(process, Owner),
                tag = Tag,
                max_queue = MaxQ,
                fmt = #{
                    rate => Rate, codec => Codec, pt => Pt, dtmf_pt => DtmfPt
                },
                net = Net,
                media = chappe_audio_ep_media:new(Rate),
                dtmf = #{
                    rx => chappe_audio_dtmf:rx_new(),
                    tx => chappe_audio_dtmf:tx_new(Rate, DtmfMaxQ)
                },
                flags = #{
                    echo => false,
                    mute_read => false,
                    mute_write => false,
                    rx_buf => <<>>
                }
            }};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(stop, _From, S) ->
    {stop, normal, ok, S};
handle_call(port, _From, #state{port = P} = S) ->
    {reply, P, S};
handle_call(info, _From, S) ->
    Info = chappe_audio_ep_rtp:build_info(
        S#state.port,
        S#state.fmt,
        S#state.net,
        S#state.media,
        S#state.flags,
        S#state.stats
    ),
    #{tx := DtmfTx} = S#state.dtmf,
    {reply, Info#{dtmf_queue_len => chappe_audio_dtmf:tx_queue_len(DtmfTx)}, S};
handle_call({media, Cmd}, _From, S) ->
    {Reply, S1} = handle_media(Cmd, S),
    {reply, Reply, S1};
handle_call({ctl, Cmd}, _From, S) ->
    {Reply, S1} = handle_ctl(Cmd, S),
    {reply, Reply, S1};
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(_Msg, S) -> {noreply, S}.

handle_info({udp, Sock, Ip, Port, Bin}, #state{sock = Sock} = S) ->
    {noreply, handle_udp({Ip, Port}, Bin, S)};
handle_info({udp_passive, Sock}, #state{sock = Sock} = S) ->
    _ = inet:setopts(Sock, [{active, ?SOCKET_ACTIVE}]),
    {noreply, S};
handle_info(tick, S) ->
    {noreply, on_tick(S)};
handle_info({'DOWN', Mon, process, _Pid, _Why}, #state{owner_mon = Mon} = S) ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, Pid, _Why}, #state{taps = Taps} = S) ->
    Taps1 =
        case maps:find(Pid, Taps) of
            {ok, #{mon := Mon}} -> maps:remove(Pid, Taps);
            _ -> Taps
        end,
    {noreply, S#state{taps = Taps1}};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #state{sock = Sock, media = M, net = #{tick_ref := TRef}}) ->
    _ = erlang:cancel_timer(TRef),
    {_, _} = chappe_audio_ep_media:rec_stop(terminated, M),
    _ = gen_udp:close(Sock),
    ok.

%% ---- call dispatch ----

handle_media({play, Source, Opts}, S) ->
    start_playback(
        fun(Ref, M) ->
            chappe_audio_ep_media:play_start(Ref, Source, Opts, M)
        end,
        S
    );
handle_media({stream_start, Opts}, S) ->
    start_playback(
        fun(Ref, M) -> chappe_audio_ep_media:stream_start(Ref, Opts, M) end, S
    );
handle_media(stop_play, #state{media = M} = S) ->
    {Ev, M1} = chappe_audio_ep_media:play_stop(stopped, M),
    maybe_notify(Ev, S),
    {ok, S#state{media = M1}};
handle_media({push_pcm, Ref, Chunk}, S) ->
    update_media(
        fun(M) -> chappe_audio_ep_media:stream_push(Ref, Chunk, M) end, S
    );
handle_media({stream_end, Ref}, S) ->
    update_media(fun(M) -> chappe_audio_ep_media:stream_end(Ref, M) end, S);
handle_media({record_start, Opts}, #state{media = M} = S) ->
    Ref = make_ref(),
    case chappe_audio_ep_media:rec_start(Ref, Opts, M) of
        {ok, M1} -> {{ok, Ref}, S#state{media = M1}};
        {error, _} = Err -> {Err, S}
    end;
handle_media(record_stop, #state{media = M} = S) ->
    {Res, M1} = chappe_audio_ep_media:rec_stop(stopped, M),
    {Res, S#state{media = M1}}.

start_playback(StartFun, #state{media = M} = S) ->
    Ref = make_ref(),
    case StartFun(Ref, M) of
        {ok, Replaced, M1} ->
            maybe_notify(Replaced, S),
            {{ok, Ref}, S#state{media = M1}};
        {error, _} = Err ->
            {Err, S}
    end.

update_media(UpdateFun, #state{media = M} = S) ->
    case UpdateFun(M) of
        {ok, M1} -> {ok, S#state{media = M1}};
        {error, _} = Err -> {Err, S}
    end.

handle_ctl({set_remote, Opts}, #state{fmt = Fmt, net = Net} = S) ->
    case chappe_audio_ep_rtp:apply_remote(Opts, Fmt, Net) of
        {ok, Fmt1, Net1} -> {ok, S#state{fmt = Fmt1, net = Net1}};
        {error, _} = Err -> {Err, S}
    end;
handle_ctl(
    {send_dtmf, _Digits, _Opts}, #state{fmt = #{dtmf_pt := undefined}} = S
) ->
    {{error, dtmf_disabled}, S};
handle_ctl({send_dtmf, Digits, Opts}, #state{dtmf = #{tx := Tx} = D} = S) ->
    case chappe_audio_dtmf:tx_enqueue(Digits, Opts, Tx) of
        {ok, Tx1} -> {ok, S#state{dtmf = D#{tx => Tx1}}};
        {error, _} = Err -> {Err, S}
    end;
handle_ctl({set_echo, Bool}, #state{flags = F} = S) ->
    {ok, S#state{flags = F#{echo => Bool}}};
handle_ctl({set_mute, read, Bool}, #state{flags = F} = S) ->
    {ok, S#state{flags = F#{mute_read => Bool}}};
handle_ctl({set_mute, write, Bool}, #state{flags = F} = S) ->
    {ok, S#state{flags = F#{mute_write => Bool}}};
handle_ctl(
    {tap, #{pid := Pid} = Opts}, #state{taps = Taps, max_queue = DefMax} = S
) ->
    Dir = maps:get(dir, Opts, read),
    MaxQ = maps:get(max_queue, Opts, DefMax),
    case
        (Dir =:= read orelse Dir =:= write orelse Dir =:= both) andalso
            is_integer(MaxQ) andalso MaxQ > 0
    of
        true ->
            Taps1 = remove_tap_pid(Pid, Taps),
            Entry = #{
                mon => monitor(process, Pid), dir => Dir, max_queue => MaxQ
            },
            {ok, S#state{taps = Taps1#{Pid => Entry}}};
        false ->
            {{error, badarg}, S}
    end;
handle_ctl({untap, Pid}, #state{taps = Taps} = S) ->
    {ok, S#state{taps = remove_tap_pid(Pid, Taps)}};
handle_ctl({add_detector, Name, Det}, #state{detectors = Dets} = S) ->
    {ok, S#state{detectors = Dets#{Name => Det}}};
handle_ctl({remove_detector, Name}, #state{detectors = Dets} = S) ->
    {ok, S#state{detectors = maps:remove(Name, Dets)}}.

%% ---- UDP RX & 20 ms tick ----

handle_udp(Src, Bin, #state{net = Net} = S) ->
    case chappe_audio_ep_rtp:check_source(Src, Net) of
        {ok, Net1} -> dispatch_rtp(Bin, S#state{net = Net1});
        drop -> bump(dropped, S)
    end.

dispatch_rtp(Bin, #state{fmt = #{pt := MediaPt, dtmf_pt := DtmfPt}} = S) ->
    case chappe_audio_ep_rtp:parse_rtp(Bin) of
        {ok, MediaPt, _Ts, Payload} ->
            on_media_rx(Payload, bump(rx_packets, S));
        {ok, DtmfPt, Ts, Payload} when DtmfPt =/= undefined ->
            on_dtmf_rx(Ts, Payload, bump(rx_packets, S));
        _ ->
            bump(dropped, S)
    end.

on_media_rx(_Payload, #state{flags = #{mute_read := true}} = S) ->
    S;
on_media_rx(
    Payload,
    #state{fmt = #{codec := Codec, rate := Rate}, flags = #{rx_buf := Buf} = F} =
        S
) ->
    case chappe_audio_ep_rtp:decode_payload(Codec, Payload) of
        {ok, Pcm} ->
            MaxBytes = (Rate div 50) * 2 * ?MAX_RX_FRAMES,
            Buf1 = chappe_audio_ep_rtp:trim_buf(
                <<Buf/binary, Pcm/binary>>, MaxBytes
            ),
            S#state{flags = F#{rx_buf => Buf1}};
        error ->
            bump(dropped, S)
    end.

on_dtmf_rx(Ts, Payload, #state{dtmf = #{rx := Rx} = D, media = M} = S) ->
    case chappe_audio_dtmf:rx_packet(Ts, Payload, Rx) of
        {none, Rx1} ->
            S#state{dtmf = D#{rx => Rx1}};
        {{digit, Digit}, Rx1} ->
            notify({dtmf, Digit}, S),
            {Ev, M1} = chappe_audio_ep_media:play_barge_in(M),
            maybe_notify(Ev, S),
            bump(dtmf_rx, S#state{dtmf = D#{rx => Rx1}, media = M1})
    end.

on_tick(#state{net = #{next_tick := Target} = Net, fmt = #{rate := Rate}} = S0) ->
    Next = Target + ?TICK_MS,
    TRef = erlang:send_after(
        max(1, Next - erlang:monotonic_time(millisecond)), self(), tick
    ),
    S1 = S0#state{net = Net#{next_tick => Next, tick_ref => TRef}},
    FrameBytes = (Rate div 50) * 2,
    {RxPcm, Flags1} = chappe_audio_ep_rtp:take_rx_frame(
        FrameBytes, S1#state.flags
    ),
    Dets1 = chappe_audio_ep_rtp:run_detectors(
        RxPcm, S1#state.detectors, fun(Ev) -> notify(Ev, S1) end
    ),
    S2 = S1#state{flags = Flags1, detectors = Dets1},
    {TxPcm, PlayEv, S3} = produce_tx(RxPcm, FrameBytes, S2),
    ok = chappe_audio_ep_rtp:deliver_taps(
        S3#state.taps, S3#state.tag, self(), RxPcm, TxPcm
    ),
    S4 = send_tick(TxPcm, step_recording(RxPcm, TxPcm, S3)),
    maybe_notify(PlayEv, S4),
    S4.

produce_tx(RxPcm, FrameBytes, #state{media = M, flags = #{echo := Echo}} = S) ->
    case chappe_audio_ep_media:play_next(M) of
        idle when Echo ->
            {RxPcm, none, S};
        idle ->
            {chappe_audio_pcm:silence(FrameBytes div 2), none, S};
        {frame, Frame, M1} ->
            {Frame, none, S#state{media = M1}};
        {frame_done, Frame, Ev, M1} ->
            {Frame, Ev, S#state{media = M1}};
        {done, Ev, M1} ->
            {chappe_audio_pcm:silence(FrameBytes div 2), Ev, S#state{
                media = M1
            }}
    end.

step_recording(RxPcm, TxPcm, #state{media = M} = S) ->
    case chappe_audio_ep_media:rec_tick(RxPcm, TxPcm, M) of
        {ok, M1} ->
            S#state{media = M1};
        {done, Ev, M1} ->
            notify(Ev, S),
            S#state{media = M1}
    end.

send_tick(_TxPcm, #state{flags = #{mute_write := true}} = S) ->
    advance_ts(S);
send_tick(
    TxPcm,
    #state{
        sock = Sock,
        fmt = #{dtmf_pt := DtmfPt} = Fmt,
        net = #{remote := Remote, latched := Latched, ts := Ts} = Net,
        dtmf = #{tx := DtmfTx} = D
    } = S
) ->
    Dest = maps:get(remote, Net, undefined),
    Addr =
        case Dest of
            undefined -> Latched;
            _ -> Remote
        end,
    case {Addr, chappe_audio_dtmf:tx_step(Ts, DtmfTx)} of
        {undefined, {_, DtmfTx1}} ->
            advance_ts(S#state{dtmf = D#{tx => DtmfTx1}});
        {To, {{packet, StartTs, MBit, Payload}, DtmfTx1}} ->
            Net1 = chappe_audio_ep_rtp:send_dtmf(
                Sock, To, DtmfPt, StartTs, MBit, {Payload, Net}
            ),
            S1 = bump(
                dtmf_tx,
                bump(tx_packets, S#state{net = Net1, dtmf = D#{tx => DtmfTx1}})
            ),
            advance_ts(S1);
        {To, {none, DtmfTx1}} ->
            {Sent, Net1} = chappe_audio_ep_rtp:send_audio(
                Sock, To, TxPcm, Fmt, Net
            ),
            bump_by(tx_packets, Sent, S#state{
                net = Net1, dtmf = D#{tx => DtmfTx1}
            })
    end.

advance_ts(#state{fmt = #{rate := Rate}, net = #{ts := Ts} = N} = S) ->
    S#state{net = N#{ts => (Ts + (Rate div 50)) band 16#FFFFFFFF}}.

remove_tap_pid(Pid, Taps) ->
    case maps:take(Pid, Taps) of
        {#{mon := Mon}, Rest} ->
            demonitor(Mon, [flush]),
            Rest;
        error ->
            Taps
    end.

maybe_notify(none, _S) -> ok;
maybe_notify(Ev, S) -> notify(Ev, S).

notify(Ev, #state{owner = Owner, tag = Tag, max_queue = MaxQ}) ->
    chappe_audio_ep_rtp:bounded_send(Owner, MaxQ, {Tag, self(), Ev}).

bump(Key, S) -> bump_by(Key, 1, S).

bump_by(Key, N, #state{stats = Stats} = S) ->
    S#state{stats = Stats#{Key => maps:get(Key, Stats, 0) + N}}.
