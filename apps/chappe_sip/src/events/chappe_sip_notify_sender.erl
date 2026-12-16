%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Per-watcher ordered NOTIFY sender, supervised as a temporary child of
%% chappe_sip_notify_sender_sup.
%%
%% Keeps at most one dialog NOTIFY in flight at a time so notifications stay
%% ordered per subscription without blocking the notifier or focus owner.
%% Monitors both its owner and the subscription dialog, terminating normally
%% and aborting any active runner if either goes away.
%%
%% Two queueing modes are supported:
%%   - `full' (presence, MWI): every NOTIFY carries full resource state, so a
%%     new active/pending spec replaces any queued non-terminated spec,
%%     keeping pending depth at most 1 without losing the latest state.
%%   - `ordered' (RFC 4575 conference-info partials): specs are buffered in
%%     a bounded FIFO queue (`max_queue', default `notify_sender_max_queue');
%%     excess active updates return `{error, overloaded}' so the focus can
%%     fall back to a full document rather than skipping a version.
-module(chappe_sip_notify_sender).
-behaviour(gen_server).

-export([start_link/3, send/2, finish/1, stop/1, stats/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-type item() :: {notify, map()} | finish.

-record(state, {
    owner :: pid(),
    owner_mon :: reference(),
    dialog :: chappe_sip_dialog:dialog(),
    dialog_mon :: reference(),
    mode :: full | ordered,
    max_queue :: pos_integer(),
    timeout_ms :: pos_integer(),
    queue = queue:new() :: queue:queue(item()),
    queue_len = 0 :: non_neg_integer(),
    in_flight :: undefined | {pid(), reference(), reference(), item()},
    ending = false :: boolean(),
    overloaded = 0 :: non_neg_integer(),
    coalesced = 0 :: non_neg_integer()
}).
-type state() :: #state{}.

-spec start_link(pid(), chappe_sip_dialog:dialog(), map()) ->
    {ok, pid()} | {error, term()}.
start_link(Owner, Dialog, Opts) ->
    gen_server:start_link(?MODULE, {Owner, Dialog, Opts}, []).

-spec send(pid(), map()) -> ok | {error, overloaded | ending | gone}.
send(Sender, Spec) when is_pid(Sender), is_map(Spec) ->
    call(Sender, {notify, Spec}).

-spec finish(pid()) -> ok.
finish(Sender) when is_pid(Sender) ->
    gen_server:cast(Sender, finish).

-spec stop(pid()) -> ok.
stop(Sender) when is_pid(Sender) ->
    gen_server:cast(Sender, stop).

-spec stats(pid()) -> map() | {error, gone}.
stats(Sender) when is_pid(Sender) ->
    call(Sender, stats).

%% ---- gen_server ----

-spec init({pid(), chappe_sip_dialog:dialog(), map()}) ->
    {ok, state()} | {stop, term()}.
init({Owner, Dialog, Opts}) ->
    case validate_opts(Opts) of
        {ok, Mode, MaxQueue, TimeoutMs} ->
            {ok, #state{
                owner = Owner,
                owner_mon = monitor(process, Owner),
                dialog = Dialog,
                dialog_mon = chappe_sip_dialog:monitor(Dialog),
                mode = Mode,
                max_queue = MaxQueue,
                timeout_ms = TimeoutMs
            }};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(stats, _From, S) ->
    Info = #{
        mode => S#state.mode,
        pending => S#state.queue_len,
        max_queue => S#state.max_queue,
        in_flight => S#state.in_flight =/= undefined,
        ending => S#state.ending,
        overloaded => S#state.overloaded,
        coalesced => S#state.coalesced
    },
    {reply, Info, S};
handle_call({notify, _Spec}, _From, #state{ending = true} = S) ->
    {reply, {error, ending}, S};
handle_call({notify, Spec}, _From, #state{in_flight = undefined} = S) ->
    S1 = S#state{ending = is_terminated(Spec)},
    {reply, ok, start_item({notify, Spec}, S1)};
handle_call({notify, Spec}, _From, S) ->
    enqueue_notify(Spec, S);
handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast(finish, #state{ending = true} = S) ->
    {noreply, S};
handle_cast(finish, #state{in_flight = undefined} = S) ->
    {noreply, start_item(finish, clear_queue(S#state{ending = true}))};
handle_cast(finish, S) ->
    {noreply, S#state{
        queue = queue:from_list([finish]),
        queue_len = 1,
        ending = true
    }};
handle_cast(stop, S) ->
    {stop, normal, stop_runner(clear_queue(S))};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info(
    {'DOWN', Mon, process, _Pid, _Reason}, #state{owner_mon = Mon} = S
) ->
    {stop, normal, stop_runner(clear_queue(S))};
handle_info(
    {'DOWN', Mon, process, _Pid, _Reason}, #state{dialog_mon = Mon} = S
) ->
    {stop, normal, stop_runner(clear_queue(S))};
handle_info(
    {'DOWN', Mon, process, Pid, _Reason},
    #state{in_flight = {Pid, Mon, TRef, Item}} = S
) ->
    _ = erlang:cancel_timer(TRef),
    runner_done(Item, S#state{in_flight = undefined});
handle_info(
    {timeout, TRef, runner},
    #state{in_flight = {Pid, Mon, TRef, Item}} = S
) ->
    kill_runner(Pid, Mon),
    runner_done(Item, S#state{in_flight = undefined});
handle_info(_Info, S) ->
    {noreply, S}.

terminate(_Reason, S) ->
    _ = stop_runner(S),
    ok.

%% ---- internal ----

enqueue_notify(Spec, #state{mode = full} = S) ->
    Term = is_terminated(Spec),
    Bumped =
        case S#state.queue_len > 0 andalso not Term of
            true -> S#state.coalesced + 1;
            false -> S#state.coalesced
        end,
    {reply, ok, S#state{
        queue = queue:from_list([{notify, Spec}]),
        queue_len = 1,
        ending = Term,
        coalesced = Bumped
    }};
enqueue_notify(Spec, #state{mode = ordered} = S) ->
    case is_terminated(Spec) of
        true ->
            {reply, ok, S#state{
                queue = queue:from_list([{notify, Spec}]),
                queue_len = 1,
                ending = true
            }};
        false when S#state.queue_len >= S#state.max_queue ->
            {reply, {error, overloaded}, S#state{
                overloaded = S#state.overloaded + 1
            }};
        false ->
            {reply, ok, S#state{
                queue = queue:in({notify, Spec}, S#state.queue),
                queue_len = S#state.queue_len + 1
            }}
    end.

runner_done(finish, S) ->
    {stop, normal, clear_queue(S)};
runner_done({notify, #{state := {terminated, _}}}, S) ->
    {stop, normal, clear_queue(S)};
runner_done(_Item, #state{queue = Q, queue_len = Len} = S) when Len > 0 ->
    {{value, Next}, Rest} = queue:out(Q),
    {noreply, start_item(Next, S#state{queue = Rest, queue_len = Len - 1})};
runner_done(_Item, #state{ending = true} = S) ->
    {stop, normal, S};
runner_done(_Item, S) ->
    {noreply, S}.

start_item(Item, #state{dialog = Dialog, timeout_ms = TimeoutMs} = S) ->
    {Pid, Mon} = spawn_monitor(fun() -> run_item(Dialog, Item) end),
    TRef = erlang:start_timer(TimeoutMs, self(), runner),
    S#state{in_flight = {Pid, Mon, TRef, Item}}.

run_item(Dialog, {notify, Spec}) ->
    try
        _ = chappe_sip_dialog:notify(Dialog, Spec),
        ok
    catch
        exit:_ -> ok
    end;
run_item(Dialog, finish) ->
    try
        _ = chappe_sip_dialog:destroy(Dialog),
        ok
    catch
        exit:_ -> ok
    end.

stop_runner(#state{in_flight = undefined} = S) ->
    S;
stop_runner(#state{in_flight = {Pid, Mon, TRef, _Item}} = S) ->
    _ = erlang:cancel_timer(TRef),
    kill_runner(Pid, Mon),
    S#state{in_flight = undefined}.

kill_runner(Pid, Mon) ->
    demonitor(Mon, [flush]),
    exit(Pid, kill),
    ok.

clear_queue(S) ->
    S#state{queue = queue:new(), queue_len = 0}.

is_terminated(#{state := {terminated, _}}) -> true;
is_terminated(_) -> false.

validate_opts(Opts) ->
    Mode = maps:get(mode, Opts, ordered),
    MaxQueue = maps:get(
        max_queue, Opts, chappe_sip_config:get(notify_sender_max_queue)
    ),
    TimeoutMs = maps:get(
        timeout_ms, Opts, chappe_sip_config:get(notify_sender_timeout_ms)
    ),
    case
        {
            Mode =:= full orelse Mode =:= ordered,
            is_integer(MaxQueue) andalso MaxQueue > 0,
            is_integer(TimeoutMs) andalso TimeoutMs > 0
        }
    of
        {false, _, _} -> {error, {bad_option, mode}};
        {_, false, _} -> {error, {bad_option, max_queue}};
        {_, _, false} -> {error, {bad_option, timeout_ms}};
        {true, true, true} -> {ok, Mode, MaxQueue, TimeoutMs}
    end.

call(Sender, Req) ->
    try
        gen_server:call(Sender, Req)
    catch
        exit:{noproc, _} -> {error, gone};
        exit:{normal, _} -> {error, gone};
        exit:{shutdown, _} -> {error, gone};
        exit:{{nodedown, _}, _} -> {error, gone}
    end.
