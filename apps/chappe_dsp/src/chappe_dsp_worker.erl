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

-define(DEFAULT_MAX_PENDING, 64).
-define(DEFAULT_MAX_MAILBOX, 512).
-define(DEFAULT_MAX_OWNER_QUEUE, 512).

-record(state, {
    port :: port() | undefined,
    kind :: atom(),
    rate = 8000 :: 8000 | 16000 | 48000,
    owner :: pid(),
    owner_mon :: reference(),
    tag = chappe_dsp :: atom(),
    max_pending = ?DEFAULT_MAX_PENDING :: pos_integer(),
    max_mailbox = ?DEFAULT_MAX_MAILBOX :: pos_integer(),
    max_owner_queue = ?DEFAULT_MAX_OWNER_QUEUE :: pos_integer(),
    pending = queue:new() :: queue:queue(
        {gen_server:from(), atom(), reference()}
    ),
    pending_len = 0 :: non_neg_integer(),
    abandoned = #{} :: #{reference() => true},
    stats = #{
        rx_frames => 0, tx_frames => 0, events => 0, dropped_rx => 0
    } :: map()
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
                    MaxMailbox = maps:get(
                        max_mailbox, Opts, ?DEFAULT_MAX_MAILBOX
                    ),
                    register_limit(MaxMailbox),
                    {ok, #state{
                        port = Port,
                        kind = Kind,
                        rate = maps:get(rate, Opts, 8000),
                        owner = Owner,
                        owner_mon = monitor(process, Owner),
                        tag = maps:get(tag, Opts, chappe_dsp),
                        max_pending = maps:get(
                            max_pending, Opts, ?DEFAULT_MAX_PENDING
                        ),
                        max_mailbox = MaxMailbox,
                        max_owner_queue = maps:get(
                            max_owner_queue, Opts, ?DEFAULT_MAX_OWNER_QUEUE
                        )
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
handle_call(
    {tx_pcm, Samples},
    From,
    #state{port = Port, pending_len = Len, max_pending = Max} = S
) when Port =/= undefined, Len < Max ->
    enqueue_call(
        From, tx_pcm, chappe_dsp_proto:encode_tx_pcm(Samples), tx_frames, S
    );
handle_call({tx_pcm, _Samples}, _From, #state{port = Port} = S) when
    Port =/= undefined
->
    {reply, {error, overloaded}, S};
handle_call(
    {v18_send, Text},
    From,
    #state{port = Port, pending_len = Len, max_pending = Max} = S
) when Port =/= undefined, Len < Max ->
    enqueue_call(
        From, ack, chappe_dsp_proto:encode_v18_put(Text), undefined, S
    );
handle_call({v18_send, _Text}, _From, #state{port = Port} = S) when
    Port =/= undefined
->
    {reply, {error, overloaded}, S};
handle_call(
    info,
    _From,
    #state{
        kind = K,
        rate = R,
        stats = St,
        pending_len = PLen,
        max_pending = MaxP,
        max_mailbox = MaxM
    } = S
) ->
    Info = #{
        kind => K,
        rate => R,
        pending => PLen,
        max_pending => MaxP,
        max_mailbox => MaxM,
        stats => St
    },
    {reply, Info, S};
handle_call(stop, _From, S) ->
    {stop, normal, ok, stop_port(S)};
handle_call(_Req, _From, S) ->
    {reply, {error, port_closed}, S}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast({rx_pcm, Pcm, Rate}, #state{port = Port} = S) when
    Port =/= undefined
->
    case mailbox_overloaded(S) of
        true ->
            {noreply, bump(dropped_rx, S)};
        false ->
            Pcm8 = chappe_dsp_proto:to_8k(Rate, Pcm),
            case send_pcm_chunks(Port, Pcm8) of
                ok -> {noreply, bump(rx_frames, S)};
                busy -> {noreply, bump(dropped_rx, S)}
            end
    end;
handle_cast({rx_pcm, Pcm}, #state{rate = Rate} = S) ->
    handle_cast({rx_pcm, Pcm, Rate}, S);
handle_cast({t38_rx, Seq, Ifp}, #state{port = Port} = S) when
    Port =/= undefined
->
    case
        not mailbox_overloaded(S) andalso
            try_port_cmd(Port, chappe_dsp_proto:encode_t38_rx(Seq, Ifp))
    of
        true -> {noreply, bump(rx_frames, S)};
        false -> {noreply, bump(dropped_rx, S)}
    end;
handle_cast({t38_tick, Samples}, #state{port = Port} = S) when
    Port =/= undefined
->
    case
        not mailbox_overloaded(S) andalso
            try_port_cmd(Port, chappe_dsp_proto:encode_t38_tick(Samples))
    of
        true -> {noreply, S};
        false -> {noreply, bump(dropped_rx, S)}
    end;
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
handle_info({'DOWN', Mon, process, _, _}, #state{abandoned = Ab} = S) ->
    {noreply, S#state{abandoned = Ab#{Mon => true}}};
handle_info(_Msg, S) ->
    {noreply, S}.

-spec terminate(term(), state()) -> ok.
terminate(_Reason, S) ->
    unregister_limit(),
    _ = stop_port(S),
    ok.

%% ---- internal helpers ----

on_port_event({tx_pcm, Pcm}, S) ->
    reply_pending(tx_pcm, {ok, Pcm}, S);
on_port_event(ok, S) ->
    reply_pending(ack, ok, S);
on_port_event({error, Msg}, #state{pending = Q, pending_len = Len} = S) ->
    case queue:out(Q) of
        {{value, {From, _, Mon}}, Q1} ->
            S1 = deliver_reply(From, Mon, {error, Msg}, S),
            S1#state{pending = Q1, pending_len = max(0, Len - 1)};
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

enqueue_call(
    {CallerPid, _} = From,
    Expected,
    Frame,
    StatKey,
    #state{port = Port, pending = Q, pending_len = Len} = S
) ->
    case try_port_cmd(Port, Frame) of
        true ->
            Mon = monitor(process, CallerPid),
            S1 = S#state{
                pending = queue:in({From, Expected, Mon}, Q),
                pending_len = Len + 1
            },
            S2 =
                case StatKey of
                    undefined -> S1;
                    Key -> bump(Key, S1)
                end,
            {noreply, S2};
        false ->
            {reply, {error, overloaded}, S}
    end.

reply_pending(
    Expected, Reply, #state{pending = Q, pending_len = Len} = S
) ->
    case queue:out(Q) of
        {{value, {From, Expected, Mon}}, Q1} ->
            S1 = deliver_reply(From, Mon, Reply, S),
            S1#state{pending = Q1, pending_len = max(0, Len - 1)};
        _ ->
            S
    end.

deliver_reply(From, Mon, Reply, #state{abandoned = Ab} = S) ->
    demonitor(Mon, [flush]),
    case maps:take(Mon, Ab) of
        {true, Ab1} ->
            S#state{abandoned = Ab1};
        error ->
            gen_server:reply(From, Reply),
            S
    end.

fail_pending(Err, #state{pending = Q, abandoned = Ab} = S) ->
    lists:foreach(
        fun({From, _, Mon}) ->
            demonitor(Mon, [flush]),
            case maps:is_key(Mon, Ab) of
                true -> ok;
                false -> gen_server:reply(From, Err)
            end
        end,
        queue:to_list(Q)
    ),
    S#state{pending = queue:new(), pending_len = 0, abandoned = #{}}.

send_pcm_chunks(_Port, <<>>) ->
    ok;
send_pcm_chunks(Port, Bin) when byte_size(Bin) > 8192 ->
    <<Chunk:8192/binary, Rest/binary>> = Bin,
    case try_port_cmd(Port, chappe_dsp_proto:encode_rx_pcm(Chunk)) of
        true -> send_pcm_chunks(Port, Rest);
        false -> busy
    end;
send_pcm_chunks(Port, Bin) ->
    case try_port_cmd(Port, chappe_dsp_proto:encode_rx_pcm(Bin)) of
        true -> ok;
        false -> busy
    end.

try_port_cmd(Port, Frame) ->
    try
        port_command(Port, Frame, [nosuspend])
    catch
        error:badarg -> false
    end.

mailbox_overloaded(#state{max_mailbox = Max}) ->
    case erlang:process_info(self(), message_queue_len) of
        {message_queue_len, QLen} -> QLen > Max;
        _ -> false
    end.

register_limit(MaxMailbox) ->
    try
        ets:insert(chappe_dsp_limits, {self(), MaxMailbox}),
        ok
    catch
        error:badarg -> ok
    end.

unregister_limit() ->
    try
        ets:delete(chappe_dsp_limits, self()),
        ok
    catch
        error:badarg -> ok
    end.

stop_port(#state{port = undefined} = S) ->
    S;
stop_port(#state{port = Port} = S) ->
    try
        _ = port_command(Port, chappe_dsp_proto:encode_stop(), [nosuspend]),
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

notify(#state{owner = Owner, tag = Tag, max_owner_queue = MaxQ}, Event) ->
    case node(Owner) =:= node() of
        true ->
            case erlang:process_info(Owner, message_queue_len) of
                {message_queue_len, QLen} when QLen < MaxQ ->
                    Owner ! {Tag, self(), Event},
                    ok;
                _ ->
                    ok
            end;
        false ->
            Owner ! {Tag, self(), Event},
            ok
    end.

bump(Key, #state{stats = St} = S) ->
    S#state{stats = St#{Key => maps:get(Key, St, 0) + 1}}.
