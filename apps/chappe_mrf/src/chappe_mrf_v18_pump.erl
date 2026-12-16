%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Supervised 20 ms V.18 TX PCM pump for a native MRF endpoint.
%%
%% Runs as a temporary child of `chappe_mrf_v18_pump_sup', monitors its
%% owning endpoint (`Owner'), the `chappe_audio_ep' worker (`Audio'), and the
%% `chappe_dsp' V.18 worker (`Worker'), and ends the audio stream cleanly on
%% explicit stop, DSP EOF/error, or exit of any monitored process.
-module(chappe_mrf_v18_pump).
-behaviour(gen_server).

-export([start_link/4, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TICK_MS, 20).

-record(state, {
    owner_mon :: reference(),
    audio :: pid(),
    audio_mon :: reference(),
    stream_ref :: reference(),
    worker :: pid(),
    worker_mon :: reference(),
    timer :: reference() | undefined
}).
-type state() :: #state{}.

-spec start_link(pid(), pid(), reference(), pid()) ->
    {ok, pid()} | {error, term()}.
start_link(Owner, Audio, StreamRef, Worker) ->
    gen_server:start_link(?MODULE, {Owner, Audio, StreamRef, Worker}, []).

-spec stop(pid()) -> ok.
stop(Pid) when is_pid(Pid) ->
    try
        gen_server:stop(Pid, normal, 2000)
    catch
        exit:_ -> ok
    end.

-spec init({pid(), pid(), reference(), pid()}) -> {ok, state()}.
init({Owner, Audio, StreamRef, Worker}) ->
    S = #state{
        owner_mon = monitor(process, Owner),
        audio = Audio,
        audio_mon = monitor(process, Audio),
        stream_ref = StreamRef,
        worker = Worker,
        worker_mon = monitor(process, Worker)
    },
    {ok, arm(S)}.

handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(stop, S) ->
    {stop, normal, S};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({timeout, TRef, tick}, #state{timer = TRef} = S) ->
    case chappe_dsp:tx_pcm(S#state.worker, 160) of
        {ok, Pcm} ->
            _ = push_pcm(S#state.audio, S#state.stream_ref, Pcm),
            {noreply, arm(S#state{timer = undefined})};
        {error, _} ->
            {stop, normal, S#state{timer = undefined}}
    end;
handle_info({'DOWN', Mon, process, _Pid, _Reason}, #state{owner_mon = Mon} = S) ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _Pid, _Reason}, #state{audio_mon = Mon} = S) ->
    {stop, normal, S};
handle_info(
    {'DOWN', Mon, process, _Pid, _Reason}, #state{worker_mon = Mon} = S
) ->
    {stop, normal, S};
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, #state{audio = Audio, stream_ref = Ref, timer = TRef}) ->
    _ = is_reference(TRef) andalso erlang:cancel_timer(TRef),
    _ = end_stream(Audio, Ref),
    ok.

%% ---- internal ----

arm(S) ->
    S#state{timer = erlang:start_timer(?TICK_MS, self(), tick)}.

push_pcm(Audio, Ref, Pcm) ->
    try
        chappe_audio_ep:push_pcm(Audio, Ref, Pcm)
    catch
        exit:_ -> ok
    end.

end_stream(Audio, Ref) ->
    try
        chappe_audio_ep:stream_end(Audio, Ref)
    catch
        exit:_ -> ok
    end.
