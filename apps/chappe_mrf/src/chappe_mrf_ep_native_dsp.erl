%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Native endpoint DSP wiring (chappe_dsp tone/fax detection, ITU-T V.18
%% textphones, and Group 3 audio softfax) for chappe_mrf_ep_native.
-module(chappe_mrf_ep_native_dsp).

-export([
    ctl/4,
    cleanup/2,
    on_event/4,
    run_fax/4
]).

-define(FAX_DEFAULT_TIMEOUT, 180000).
-define(TICK_MS, 20).

%% Dispatch DSP control requests inside chappe_mrf_ep_native.
-spec ctl(term(), pid(), 8000 | 16000 | 48000, map()) -> {term(), map()}.
ctl({detect_tones, Profile}, Audio, Rate, Dsp) ->
    Dsp1 = stop_slot(tones, Audio, Dsp),
    Opts = #{owner => self(), rate => Rate, tag => chappe_dsp},
    case chappe_dsp:start_tone_detector(Profile, Opts) of
        {ok, W} ->
            ok = attach_rx(Audio, dsp_tones, W),
            {ok, Dsp1#{tones => W}};
        {error, _} = Err ->
            {Err, Dsp1}
    end;
ctl(stop_detect_tones, Audio, _Rate, Dsp) ->
    {ok, stop_slot(tones, Audio, Dsp)};
ctl({detect_fax, Opts}, Audio, Rate, Dsp) ->
    Dsp1 = stop_slot(fax, Audio, Dsp),
    Tone = maps:get(tone, Opts, cng),
    StartOpts = #{
        owner => self(),
        tone => Tone,
        rate => Rate,
        tag => chappe_dsp
    },
    case chappe_dsp:start_fax_detector(StartOpts) of
        {ok, W} ->
            ok = attach_rx(Audio, dsp_fax, W),
            TRef = maybe_fax_timer(Opts, W),
            {ok, Dsp1#{fax => {W, TRef}}};
        {error, _} = Err ->
            {Err, Dsp1}
    end;
ctl(stop_detect_fax, Audio, _Rate, Dsp) ->
    {ok, stop_slot(fax, Audio, Dsp)};
ctl({start_v18, Opts}, Audio, Rate, Dsp) ->
    Dsp1 = stop_slot(v18, Audio, Dsp),
    StartOpts = Opts#{owner => self(), rate => Rate, tag => chappe_dsp},
    case chappe_dsp:start_v18(StartOpts) of
        {ok, W} ->
            ok = attach_rx(Audio, dsp_v18, W),
            case start_tx_pump(Audio, W) of
                {ok, Pump} ->
                    {ok, Dsp1#{v18 => {W, Pump}}};
                {error, _} = Err ->
                    _ = chappe_audio_ep:remove_detector(Audio, dsp_v18),
                    _ = chappe_dsp:stop(W),
                    {Err, Dsp1}
            end;
        {error, _} = Err ->
            {Err, Dsp1}
    end;
ctl({send_v18, Text}, _Audio, _Rate, #{v18 := {W, _Pump}} = Dsp) ->
    {chappe_dsp:v18_send(W, Text), Dsp};
ctl({send_v18, _Text}, _Audio, _Rate, Dsp) ->
    {{error, v18_not_started}, Dsp};
ctl(stop_v18, Audio, _Rate, Dsp) ->
    {ok, stop_slot(v18, Audio, Dsp)};
ctl(dsp_audio, Audio, Rate, Dsp) ->
    {{ok, Audio, Rate}, Dsp}.

%% Handle a `{chappe_dsp, Worker, Ev}' message inside chappe_mrf_ep_native.
-spec on_event(term(), pid(), map(), fun((term()) -> ok)) -> map().
on_event({tone, Name, _Meta}, _Audio, Dsp, Notify) ->
    Notify({tone, Name}),
    Dsp;
on_event({fax_tone, _Kind, _Meta}, _Audio, Dsp, Notify) ->
    Notify({fax, detected}),
    Dsp;
on_event({v18_text, Bin}, _Audio, Dsp, Notify) ->
    Notify({v18_text, Bin}),
    Dsp;
on_event({fax_timeout, W}, Audio, #{fax := {W, _}} = Dsp, _Notify) ->
    stop_slot(fax, Audio, Dsp);
on_event(_Other, _Audio, Dsp, _Notify) ->
    Dsp.

%% Stop all active DSP workers owned by the endpoint on hangup or teardown.
-spec cleanup(pid() | undefined, map()) -> map().
cleanup(_Audio, Dsp) when map_size(Dsp) =:= 0 ->
    #{};
cleanup(Audio, Dsp) ->
    D1 = stop_slot(tones, Audio, Dsp),
    D2 = stop_slot(fax, Audio, D1),
    stop_slot(v18, Audio, D2).

%% Run a synchronous Group 3 G.711 audio softfax (`rx' or `tx') in the caller
%% process against a native endpoint's chappe_audio_ep worker.
-spec run_fax(pid(), rx | tx, iodata(), map()) ->
    {ok, map()} | {error, term()}.
run_fax(Ep, Dir, Path, Opts) ->
    case chappe_mrf_ep_native:ctl(Ep, {dsp, dsp_audio}) of
        {ok, Audio, Rate} ->
            do_run_fax(Ep, Audio, Rate, Dir, iolist_to_binary(Path), Opts);
        {error, _} = Err ->
            Err
    end.

%% ---- internal helpers ----

do_run_fax(Ep, Audio, Rate, Dir, Path, Opts) ->
    Mon = monitor(process, Ep),
    _ = chappe_mrf_ep_native:media(Ep, {subscribe_waiter, self()}),
    FaxOpts = Opts#{transport => audio, owner => self(), rate => Rate},
    StartRes =
        case Dir of
            rx -> chappe_dsp:start_rxfax(Path, FaxOpts);
            tx -> chappe_dsp:start_txfax(Path, FaxOpts)
        end,
    try
        case StartRes of
            {ok, W} ->
                run_fax_session(Ep, Audio, Mon, W, Opts);
            {error, _} = Err ->
                Err
        end
    after
        _ = chappe_mrf_ep_native:media(Ep, {unsubscribe_waiter, self()}),
        demonitor(Mon, [flush])
    end.

run_fax_session(Ep, Audio, Mon, W, Opts) ->
    ok = attach_rx(Audio, dsp_fax_io, W),
    case chappe_audio_ep:stream_start(Audio, #{rate => 8000}) of
        {ok, StreamRef} ->
            Timeout = maps:get(timeout, Opts, ?FAX_DEFAULT_TIMEOUT),
            Deadline = erlang:monotonic_time(millisecond) + Timeout,
            try
                fax_loop(Ep, Audio, StreamRef, Mon, W, Deadline)
            after
                _ = chappe_audio_ep:remove_detector(Audio, dsp_fax_io),
                _ = chappe_audio_ep:stream_end(Audio, StreamRef),
                _ = chappe_audio_ep:stop_play(Audio),
                _ = chappe_dsp:stop(W)
            end;
        {error, _} = Err ->
            _ = chappe_audio_ep:remove_detector(Audio, dsp_fax_io),
            _ = chappe_dsp:stop(W),
            Err
    end.

fax_loop(Ep, Audio, StreamRef, Mon, W, Deadline) ->
    Now = erlang:monotonic_time(millisecond),
    case Now >= Deadline of
        true ->
            {error, timeout};
        false ->
            case chappe_dsp:tx_pcm(W, 160) of
                {ok, Pcm} ->
                    _ = chappe_audio_ep:push_pcm(Audio, StreamRef, Pcm),
                    fax_wait_tick(Ep, Audio, StreamRef, Mon, W, Deadline);
                {error, _} = Err ->
                    Err
            end
    end.

fax_wait_tick(Ep, Audio, StreamRef, Mon, W, Deadline) ->
    receive
        {chappe_dsp, W, {fax_done, #{status := ok} = Res}} ->
            {ok, Res};
        {chappe_dsp, W, {fax_done, Res}} ->
            {error, Res};
        {chappe_dsp, W, {fax_phase_b, _}} ->
            fax_wait_tick(Ep, Audio, StreamRef, Mon, W, Deadline);
        {chappe_dsp, W, {fax_page, _}} ->
            fax_wait_tick(Ep, Audio, StreamRef, Mon, W, Deadline);
        {native_ep, Ep, hangup} ->
            {error, hangup};
        {'DOWN', Mon, process, Ep, _} ->
            {error, hangup}
    after ?TICK_MS ->
        fax_loop(Ep, Audio, StreamRef, Mon, W, Deadline)
    end.

start_tx_pump(Audio, W) ->
    case chappe_audio_ep:stream_start(Audio, #{rate => 8000}) of
        {ok, StreamRef} ->
            Pump = spawn(fun() -> v18_pump_loop(Audio, StreamRef, W) end),
            {ok, {Pump, StreamRef}};
        {error, _} = Err ->
            Err
    end.

v18_pump_loop(Audio, StreamRef, W) ->
    receive
        stop ->
            _ = chappe_audio_ep:stream_end(Audio, StreamRef),
            ok
    after ?TICK_MS ->
        case chappe_dsp:tx_pcm(W, 160) of
            {ok, Pcm} ->
                _ = chappe_audio_ep:push_pcm(Audio, StreamRef, Pcm),
                v18_pump_loop(Audio, StreamRef, W);
            {error, _} ->
                _ = chappe_audio_ep:stream_end(Audio, StreamRef),
                ok
        end
    end.

attach_rx(Audio, Name, Worker) ->
    Det = fun(Pcm, W) ->
        ok = chappe_dsp:rx_pcm(W, Pcm),
        {[], W}
    end,
    chappe_audio_ep:add_detector(Audio, Name, {Det, Worker}).

maybe_fax_timer(#{timeout := Secs}, W) when is_integer(Secs), Secs > 0 ->
    erlang:send_after(Secs * 1000, self(), {chappe_dsp, W, {fax_timeout, W}});
maybe_fax_timer(_, _) ->
    undefined.

stop_slot(tones, Audio, #{tones := W} = Dsp) ->
    safe_remove_det(Audio, dsp_tones),
    _ = chappe_dsp:stop(W),
    maps:remove(tones, Dsp);
stop_slot(fax, Audio, #{fax := {W, TRef}} = Dsp) ->
    _ = TRef =/= undefined andalso erlang:cancel_timer(TRef),
    safe_remove_det(Audio, dsp_fax),
    _ = chappe_dsp:stop(W),
    maps:remove(fax, Dsp);
stop_slot(v18, Audio, #{v18 := {W, {Pump, _Ref}}} = Dsp) ->
    safe_remove_det(Audio, dsp_v18),
    Pump ! stop,
    _ = chappe_dsp:stop(W),
    maps:remove(v18, Dsp);
stop_slot(_Slot, _Audio, Dsp) ->
    Dsp.

safe_remove_det(undefined, _Name) ->
    ok;
safe_remove_det(Audio, Name) ->
    try
        chappe_audio_ep:remove_detector(Audio, Name)
    catch
        exit:_ -> ok
    end.
