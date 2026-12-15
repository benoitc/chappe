%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Supervised DSP worker owning one isolated chappe_dsp_port OS process.
%%
%% Monitors its owner process and exits cleanly when the owner dies. All
%% asynchronous DSP notifications are delivered to the owner as
%% `{chappe_dsp, WorkerPid, Event}'.
-module(chappe_dsp_worker).
-behaviour(gen_server).

-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {
    port :: port() | undefined,
    kind :: atom(),
    rate = 8000 :: 8000 | 16000 | 48000,
    owner :: pid(),
    owner_mon :: reference(),
    tag = chappe_dsp :: atom(),
    pending = queue:new() :: queue:queue({gen_server:from(), atom()}),
    stats = #{rx_frames => 0, tx_frames => 0, events => 0} :: map()
}).
-type state() :: #state{}.

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

-spec init(map()) -> {ok, state()} | {stop, term()}.
init(#{owner := Owner, kind := Kind, init_cmd := InitCmd} = Opts) ->
    case chappe_dsp:port_path() of
        {ok, Bin} ->
            Port = open_port(
                {spawn_executable, Bin},
                [{packet, 4}, binary, exit_status, use_stdio]
            ),
            true = port_command(Port, InitCmd),
            case await_init(Port) of
                ok ->
                    {ok, #state{
                        port = Port,
                        kind = Kind,
                        rate = maps:get(rate, Opts, 8000),
                        owner = Owner,
                        owner_mon = monitor(process, Owner),
                        tag = maps:get(tag, Opts, chappe_dsp)
                    }};
                {error, Reason} ->
                    safe_close(Port),
                    {stop, Reason}
            end;
        {error, Reason} ->
            {stop, Reason}
    end.

await_init(Port) ->
    receive
        {Port, {data, Frame}} ->
            case chappe_dsp_proto:decode_event(Frame) of
                ok -> ok;
                {error, Msg} -> {error, Msg};
                Other -> {error, {unexpected_init_reply, Other}}
            end;
        {Port, {exit_status, Status}} ->
            {error, {port_exit, Status}}
    after 5000 ->
        {error, init_timeout}
    end.

-spec handle_call(term(), gen_server:from(), state()) ->
    {reply, term(), state()}
    | {noreply, state()}
    | {stop, normal, ok, state()}.
handle_call({tx_pcm, Samples}, From, #state{port = Port, pending = Q} = S) when
    Port =/= undefined
->
    true = port_command(Port, chappe_dsp_proto:encode_tx_pcm(Samples)),
    S1 = bump(tx_frames, S#state{pending = queue:in({From, tx_pcm}, Q)}),
    {noreply, S1};
handle_call({v18_send, Text}, From, #state{port = Port, pending = Q} = S) when
    Port =/= undefined
->
    true = port_command(Port, chappe_dsp_proto:encode_v18_put(Text)),
    {noreply, S#state{pending = queue:in({From, ack}, Q)}};
handle_call(info, _From, #state{kind = K, rate = R, stats = St} = S) ->
    {reply, #{kind => K, rate => R, stats => St}, S};
handle_call(stop, _From, S) ->
    {stop, normal, ok, stop_port(S)};
handle_call(_Req, _From, S) ->
    {reply, {error, port_closed}, S}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast({rx_pcm, Pcm, Rate}, #state{port = Port} = S) when
    Port =/= undefined
->
    Pcm8 = chappe_dsp_proto:to_8k(Rate, Pcm),
    send_pcm_chunks(Port, Pcm8),
    {noreply, bump(rx_frames, S)};
handle_cast({rx_pcm, Pcm}, #state{rate = Rate} = S) ->
    handle_cast({rx_pcm, Pcm, Rate}, S);
handle_cast({t38_rx, Seq, Ifp}, #state{port = Port} = S) when
    Port =/= undefined
->
    true = port_command(Port, chappe_dsp_proto:encode_t38_rx(Seq, Ifp)),
    {noreply, bump(rx_frames, S)};
handle_cast({t38_tick, Samples}, #state{port = Port} = S) when
    Port =/= undefined
->
    true = port_command(Port, chappe_dsp_proto:encode_t38_tick(Samples)),
    {noreply, S};
handle_cast(_Msg, S) ->
    {noreply, S}.

-spec handle_info(term(), state()) ->
    {noreply, state()} | {stop, normal | {port_exit, integer()}, state()}.
handle_info({Port, {data, Frame}}, #state{port = Port} = S) ->
    {noreply, on_port_event(chappe_dsp_proto:decode_event(Frame), S)};
handle_info({Port, {exit_status, 0}}, #state{port = Port} = S) ->
    S1 = fail_pending({error, port_closed}, S#state{port = undefined}),
    {stop, normal, S1};
handle_info({Port, {exit_status, Code}}, #state{port = Port} = S) ->
    S1 = fail_pending({error, {port_exit, Code}}, S#state{port = undefined}),
    notify(S1, {error, {port_exit, Code}}),
    {stop, normal, S1};
handle_info({'DOWN', Mon, process, _, _}, #state{owner_mon = Mon} = S) ->
    {stop, normal, stop_port(S)};
handle_info(_Msg, S) ->
    {noreply, S}.

-spec terminate(term(), state()) -> ok.
terminate(_Reason, S) ->
    _ = stop_port(S),
    ok.

%% ---- internal helpers ----

on_port_event({tx_pcm, Pcm}, S) ->
    reply_pending(tx_pcm, {ok, Pcm}, S);
on_port_event(ok, S) ->
    reply_pending(ack, ok, S);
on_port_event({error, Msg}, #state{pending = Q} = S) ->
    case queue:out(Q) of
        {{value, {From, _}}, Q1} ->
            gen_server:reply(From, {error, Msg}),
            S#state{pending = Q1};
        {empty, _} ->
            notify(S, {error, Msg}),
            bump(events, S)
    end;
on_port_event({tone, Name, Meta}, #state{kind = fax_tone} = S) ->
    notify(S, {fax_tone, fax_tone_atom(Name), Meta}),
    bump(events, S);
on_port_event({tone, Name, Meta}, S) ->
    notify(S, {tone, Name, Meta}),
    bump(events, S);
on_port_event(Event, S) ->
    notify(S, Event),
    bump(events, S).

fax_tone_atom(<<"cng">>) -> cng;
fax_tone_atom(<<"ced">>) -> ced;
fax_tone_atom(<<"preamble">>) -> preamble;
fax_tone_atom(<<"calling">>) -> calling;
fax_tone_atom(<<"bell_ans">>) -> bell_ans;
fax_tone_atom(_) -> unknown.

reply_pending(Expected, Reply, #state{pending = Q} = S) ->
    case queue:out(Q) of
        {{value, {From, Expected}}, Q1} ->
            gen_server:reply(From, Reply),
            S#state{pending = Q1};
        _ ->
            S
    end.

fail_pending(Err, #state{pending = Q} = S) ->
    _ = [gen_server:reply(From, Err) || {From, _} <- queue:to_list(Q)],
    S#state{pending = queue:new()}.

send_pcm_chunks(_Port, <<>>) ->
    ok;
send_pcm_chunks(Port, Bin) when byte_size(Bin) > 8192 ->
    <<Chunk:8192/binary, Rest/binary>> = Bin,
    true = port_command(Port, chappe_dsp_proto:encode_rx_pcm(Chunk)),
    send_pcm_chunks(Port, Rest);
send_pcm_chunks(Port, Bin) ->
    true = port_command(Port, chappe_dsp_proto:encode_rx_pcm(Bin)),
    ok.

stop_port(#state{port = undefined} = S) ->
    S;
stop_port(#state{port = Port} = S) ->
    try
        _ = port_command(Port, chappe_dsp_proto:encode_stop()),
        ok
    catch
        _:_ -> ok
    end,
    safe_close(Port),
    fail_pending({error, stopped}, S#state{port = undefined}).

safe_close(Port) ->
    try
        port_close(Port)
    catch
        _:_ -> ok
    end,
    ok.

notify(#state{owner = Owner, tag = Tag}, Event) ->
    Owner ! {Tag, self(), Event},
    ok.

bump(Key, #state{stats = St} = S) ->
    S#state{stats = St#{Key => maps:get(Key, St, 0) + 1}}.
