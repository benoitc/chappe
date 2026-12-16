%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc FreeSWITCH endpoint process (chappe_mrf_endpoint backend `fs').
%%
%% Registers under its correlation id until FreeSWITCH connects its
%% outbound event socket (chappe_mrf_esl); starts a chappe_esl_call on
%% that connection, answers the channel, and relays events to its owner
%% as {chappe_mrf, Ep, Event} and to watchers as
%% {chappe_mrf_endpoint, Ep, Event}.
-module(chappe_mrf_ep_fs).
-behaviour(gen_statem).

-export([start_link/1]).
-export([callback_mode/0, init/1, waiting/3, ready/3, gone/3, terminate/3]).

-define(LINGER, 30000).
%% how long a gone endpoint waits for the outcome of its adoptions
-define(ADOPT_LINGER, 70000).
%% how long a file whose close was never seen must hold its size
-define(ORPHAN_SETTLE, 2000).

-record(state, {
    id :: binary(),
    call_ref :: binary() | undefined,
    owner :: pid(),
    owner_mon :: reference(),
    candidates = [] :: [{term(), binary()}],
    node :: term(),
    answer = true :: boolean(),
    linger = ?LINGER :: timeout(),
    call :: pid() | undefined,
    conn :: pid() | undefined,
    uuid :: binary() | undefined,
    dialog :: chappe_sip_dialog:dialog() | undefined,
    handed = false :: boolean(),
    leg :: chappe_sip_dialog:dialog() | undefined,
    watchers = #{} :: #{pid() => reference()},
    subscribed = [] :: [term()],
    events = [] :: [chappe_mrf_endpoint:event_spec()],
    recordings = #{} :: #{binary() => {binary(), map()}},
    adopting = 0 :: non_neg_integer(),
    held = false :: boolean()
}).
-type state() :: #state{}.

-spec start_link(map()) -> gen_statem:start_ret().
start_link(Args) ->
    gen_statem:start_link(?MODULE, Args, []).

%% gen_statem

callback_mode() -> state_functions.

-spec init(map()) -> {ok, waiting, state()} | {stop, term()}.
init(#{id := Id, owner := Owner} = Args) ->
    case chappe_mrf_registry:put({call, Id}, self()) of
        ok ->
            {ok, waiting, #state{
                id = Id,
                owner = Owner,
                owner_mon = monitor(process, Owner),
                candidates = maps:get(candidates, Args, []),
                answer = maps:get(answer, Args, true),
                linger = maps:get(linger, Args, ?LINGER),
                events = maps:get(events, Args, []),
                call_ref = maps:get(call_ref, Args, undefined)
            }};
        {error, exists} ->
            {stop, {already_registered, Id}}
    end.

waiting({call, From}, {attach, Conn, Channel}, Data) ->
    case start_call(Conn, Data#state.events, Data#state.call_ref) of
        {ok, Call} ->
            ok = chappe_mrf_registry:delete({call, Data#state.id}),
            Node = node_of(Channel, Data#state.candidates),
            Data1 = subscribe(Node, Data#state{
                call = Call,
                conn = Conn,
                node = Node,
                uuid = chappe_esl_call:uuid(Call)
            }),
            {keep_state, Data1, [
                {reply, From, ok}, {next_event, internal, answer}
            ]};
        {error, _} = Err ->
            {keep_state_and_data, [{reply, From, Err}]}
    end;
waiting(internal, answer, #state{answer = false} = Data) ->
    {next_state, ready, Data};
waiting(internal, answer, #state{call = Call} = Data) ->
    case chappe_esl_call:answer(Call) of
        ok -> {next_state, ready, Data};
        {error, Why} -> hungup(cause(Why), Data)
    end;
waiting({call, _From}, await, _Data) ->
    {keep_state_and_data, [postpone]};
waiting({call, _From}, call, _Data) ->
    {keep_state_and_data, [postpone]};
waiting({call, _From}, target, _Data) ->
    {keep_state_and_data, [postpone]};
waiting({call, _From}, {held, _}, _Data) ->
    {keep_state_and_data, [postpone]};
waiting(EventType, Msg, Data) ->
    common(EventType, Msg, waiting, Data).

ready({call, From}, await, #state{uuid = Uuid}) ->
    reply_ok(From, Uuid);
ready({call, From}, call, #state{call = Call}) ->
    reply_ok(From, Call);
ready({call, From}, target, #state{call = Call}) ->
    reply_ok(From, {fs, Call});
ready({call, From}, {held, {fs_exec, App}}, Data) ->
    ready({call, From}, {held, {exec, App}}, Data);
ready({call, From}, {held, Req}, #state{held = Held, call = Call} = Data) ->
    Ctx = #{
        target => {fs, Call},
        leg => call_leg(ready, Data),
        notify => fun(Ev) -> notify(Data, Ev) end
    },
    {Reply, Held1} = chappe_mrf_hold:request(Req, Held, Ctx),
    {keep_state, Data#state{held = Held1}, [{reply, From, Reply}]};
ready(info, {chappe_esl_call, Call, Msg}, #state{call = Call} = Data) ->
    call_msg(Msg, Data);
ready(info, {chappe_sip_b2b, music_to_peer, {ended, Why}}, Data) ->
    _ = Data#state.held andalso notify(Data, {unheld, Why}),
    {keep_state, Data#state{held = false}};
ready(EventType, Msg, Data) ->
    common(EventType, Msg, ready, Data).

gone({call, From}, await, _Data) ->
    hung_up(From);
gone({call, From}, call, _Data) ->
    hung_up(From);
gone({call, From}, target, _Data) ->
    hung_up(From);
gone({call, From}, {held, _}, _Data) ->
    hung_up(From);
gone(state_timeout, linger, #state{recordings = R, adopting = 0}) when
    map_size(R) =:= 0
->
    {stop, normal};
gone(state_timeout, linger, Data) ->
    Data1 = adopt_recordings(Data, false),
    {keep_state, Data1, [{state_timeout, ?ADOPT_LINGER, linger}]};
gone(info, {chappe_esl_call, _, {event, Ev}}, Data) ->
    case chappe_esl_event:name(Ev) of
        <<"RECORD_STOP">> -> {keep_state, record_stopped(Ev, Data)};
        _ -> keep_state_and_data
    end;
gone(info, {chappe_esl_call, _, _}, _Data) ->
    keep_state_and_data;
gone(info, {chappe_audio_store, _Job, {adopted, Key, Result}}, Data) ->
    adopted(Result, Key, Data),
    Data1 = Data#state{adopting = max(0, Data#state.adopting - 1)},
    case Data1 of
        #state{recordings = R, adopting = 0} when map_size(R) =:= 0 ->
            {stop, normal, Data1};
        _ ->
            {keep_state, Data1}
    end;
gone(EventType, Msg, Data) ->
    common(EventType, Msg, gone, Data).

%% in every state

common({call, From}, info, State, Data) ->
    {keep_state_and_data, [{reply, From, info_map(State, Data)}]};
common({call, From}, {watch, Pid}, _State, #state{watchers = W} = Data) ->
    {keep_state, Data#state{watchers = add_watcher(Pid, W)}, [
        {reply, From, ok}
    ]};
common({call, From}, {set_owner, Owner}, _State, Data) ->
    demonitor(Data#state.owner_mon, [flush]),
    Data1 = Data#state{owner = Owner, owner_mon = monitor(process, Owner)},
    {keep_state, Data1, [{reply, From, ok}]};
common({call, From}, {bridged, D}, _State, Data) ->
    {keep_state, Data#state{leg = D}, [{reply, From, ok}]};
common({call, From}, call_leg, State, Data) ->
    {keep_state_and_data, [{reply, From, call_leg(State, Data)}]};
common({call, From}, {set_dialog, D}, _State, Data) ->
    {keep_state, Data#state{dialog = D, handed = false}, [{reply, From, ok}]};
common({call, From}, handed, _State, #state{dialog = D, handed = H} = Data) ->
    handed_call(From, D, H, Data);
common({call, From}, destroy, _State, Data) ->
    teardown(Data),
    {stop_and_reply, normal, [{reply, From, ok}]};
common({call, From}, {recording, Req}, _State, Data) ->
    {Reply, Data1} = recording(Req, Data),
    {keep_state, Data1, [{reply, From, Reply}]};
common({call, From}, {attach, _, _}, _State, _Data) ->
    reply_err(From, attached);
common(info, {chappe_audio_store, _Job, {adopted, Key, Result}}, _State, Data) ->
    adopted(Result, Key, Data),
    keep_state_and_data;
common(info, {'DOWN', Mon, process, _, _}, _State, #state{owner_mon = Mon}) ->
    {stop, normal};
common(info, {'DOWN', Mon, process, Pid, _}, _State, #state{watchers = W} = D) ->
    {keep_state, D#state{watchers = drop_watcher(Pid, Mon, W)}};
common(info, {chappe_esl_node, Node, down}, State, #state{node = Node} = Data) ->
    notify(Data, {node_down, Node}),
    case State of
        gone -> {stop, normal};
        _ -> keep_state_and_data
    end;
common(
    info, {chappe_sip_dialog, D, destroy, _}, _State, #state{dialog = D} = Data
) ->
    {keep_state, Data#state{dialog = undefined}};
common({call, From}, _Unknown, _State, _Data) ->
    reply_err(From, unknown_call);
common(_EventType, _Msg, _State, _Data) ->
    keep_state_and_data.

reply_ok(From, Value) ->
    {keep_state_and_data, [{reply, From, {ok, Value}}]}.

reply_err(From, Reason) ->
    {keep_state_and_data, [{reply, From, {error, Reason}}]}.

add_watcher(Pid, W) ->
    case W of
        #{Pid := _} -> W;
        _ -> W#{Pid => monitor(process, Pid)}
    end.

drop_watcher(Pid, Mon, W) ->
    case W of
        #{Pid := Mon} -> maps:remove(Pid, W);
        _ -> W
    end.

handed_call(From, undefined, _H, _Data) ->
    reply_err(From, no_dialog);
handed_call(From, _D, true, _Data) ->
    reply_err(From, already_bridged);
handed_call(From, D, false, Data) ->
    {keep_state, Data#state{handed = true}, [{reply, From, {ok, D}}]}.

call_msg({dtmf, Digit}, Data) ->
    notify(Data, {dtmf, Digit}),
    tell(Data, {dtmf, Digit}),
    keep_state_and_data;
call_msg({tone, Tone}, Data) ->
    notify(Data, {tone, Tone}),
    keep_state_and_data;
call_msg({fax, detected}, Data) ->
    notify(Data, {fax, detected}),
    keep_state_and_data;
call_msg({hangup, Cause}, Data) ->
    hungup(Cause, Data);
call_msg(linger, _Data) ->
    keep_state_and_data;
call_msg(disconnect, _Data) ->
    keep_state_and_data;
call_msg(closed, Data) ->
    hungup(<<"CONNECTION_CLOSED">>, Data#state{call = undefined});
call_msg({event, Ev}, Data) ->
    Name = chappe_esl_event:name(Ev),
    Data1 =
        case Name of
            <<"RECORD_STOP">> -> record_stopped(Ev, Data);
            _ -> Data
        end,
    call_event(Name, Ev, Data1);
call_msg({complete, App, Ev}, Data) ->
    notify(Data, {complete, App, Ev}),
    tell(Data, {complete, App, Ev}),
    keep_state_and_data.

call_event(Name, Ev, Data) ->
    _ = Name =:= <<"CUSTOM">> andalso tell(Data, {event, Ev}),
    _ = [notify(Data, E) || E <- owner_events(Name, Ev, Data#state.events)],
    {keep_state, Data}.

owner_events(<<"PLAYBACK_START">>, Ev, Wanted) ->
    [{playback_start, file_of(Ev)} || lists:member(playback_start, Wanted)];
owner_events(<<"PLAYBACK_STOP">>, Ev, Wanted) ->
    Status = chappe_mrf_lib:to_bin(
        chappe_esl_event:header(<<"Playback-Status">>, Ev)
    ),
    [
        {playback_stop, file_of(Ev), Status}
     || lists:member(playback_stop, Wanted)
    ];
owner_events(<<"CUSTOM">>, Ev, Wanted) ->
    Sub = chappe_esl_event:header(<<"Event-Subclass">>, Ev),
    [{custom, Sub, Ev} || lists:member({custom, Sub}, Wanted)];
owner_events(Name, Ev, Wanted) ->
    [{channel, Name, Ev} || lists:member({channel, Name}, Wanted)].

file_of(Ev) ->
    chappe_mrf_lib:to_bin(
        chappe_esl_event:header(<<"Playback-File-Path">>, Ev)
    ).

esl_events(Events) ->
    lists:usort([esl_event(E) || E <- Events]).

esl_event(playback_start) -> <<"PLAYBACK_START">>;
esl_event(playback_stop) -> <<"PLAYBACK_STOP">>;
esl_event({custom, S}) -> {custom, S};
esl_event({channel, N}) -> N.

hung_up(From) ->
    {keep_state_and_data, [{reply, From, {error, hangup}}]}.

hungup(Cause, #state{linger = Linger} = Data) ->
    _ = Data#state.held andalso notify(Data, {unheld, hangup}),
    notify(Data, {hangup, Cause}),
    tell(Data, hangup),
    {next_state, gone, Data#state{held = false}, [
        {state_timeout, Linger, linger}
    ]}.

recording({track, Path, Ref, Meta}, #state{recordings = Recs} = Data) ->
    {ok, Data#state{recordings = Recs#{Path => {Ref, Meta}}}};
recording(_Req, Data) ->
    {{error, unknown}, Data}.

record_stopped(Ev, #state{recordings = Recs} = Data) ->
    Path = chappe_mrf_lib:to_bin(
        chappe_esl_event:header(<<"Record-File-Path">>, Ev)
    ),
    case maps:take(Path, Recs) of
        {{Ref, Meta}, Recs1} ->
            ok = adopt_one(Path, {Ref, Meta}, self(), #{}, Data),
            Data#state{recordings = Recs1, adopting = Data#state.adopting + 1};
        error ->
            Data
    end.

adopt_one(Path, {Ref, Meta}, Notify, Extra, Data) ->
    case chappe_mrf_store:adopt_async(Path, Ref, Meta, Notify, Extra) of
        {ok, _Job, _Key} -> ok;
        {error, Reason} -> notify(Data, {record_failed, Path, Reason})
    end.

adopt_recordings(#state{recordings = Recs} = Data, Stop) ->
    Notify =
        case Stop of
            true -> undefined;
            false -> self()
        end,
    maps:foreach(
        fun(Path, {Ref, Meta}) ->
            _ =
                Stop andalso is_pid(Data#state.call) andalso
                    chappe_esl_call:record_session_stop(
                        Data#state.call, Path, #{now => true}
                    ),
            Keep = #{keep => true, settle_ms => ?ORPHAN_SETTLE},
            adopt_one(Path, {Ref, Meta}, Notify, Keep, Data)
        end,
        Recs
    ),
    Data#state{
        recordings = #{}, adopting = Data#state.adopting + map_size(Recs)
    }.

adopted({ok, Id}, _Key, Data) ->
    notify(Data, {recorded, Id});
adopted({error, Reason}, Key, Data) ->
    notify(Data, {record_failed, Key, Reason}).

start_call(Conn, Events, CallRef) ->
    Opts =
        case CallRef of
            undefined -> #{owner => self()};
            _ -> #{owner => self(), ref => CallRef}
        end,
    case chappe_esl_call:start(Conn, Opts) of
        {ok, Call} ->
            case chappe_esl_call:subscribe(Call, esl_events(Events)) of
                ok ->
                    {ok, Call};
                {error, _} = Err ->
                    chappe_esl_call:stop(Call),
                    Err
            end;
        Err ->
            Err
    end.

teardown(#state{call = Call, uuid = Uuid} = Data) ->
    _ = is_pid(Call) andalso kill(Call, Uuid),
    case Data of
        #state{dialog = D, handed = false} when D =/= undefined ->
            chappe_mrf_lib:destroy_later(D);
        _ ->
            ok
    end.

kill(Call, Uuid) ->
    _ = chappe_esl_call:api(Call, [<<"uuid_kill ">>, Uuid]),
    chappe_esl_call:stop(Call).

terminate(_Reason, gone, _Data) ->
    ok;
terminate(_Reason, _State, Data) ->
    _ = adopt_recordings(Data, true),
    tell(Data, hangup).

%% helpers

notify(#state{owner = Owner}, Event) ->
    Owner ! {chappe_mrf, self(), Event},
    ok.

tell(#state{watchers = W}, Event) ->
    _ = [Pid ! {chappe_mrf_endpoint, self(), Event} || Pid <- maps:keys(W)],
    ok.

subscribe(undefined, Data) ->
    Data;
subscribe(Node, Data) ->
    try chappe_esl:node_subscribe(Node) of
        ok -> Data#state{subscribed = [Node]}
    catch
        _:_ -> Data
    end.

node_of(_Channel, []) ->
    undefined;
node_of(_Channel, [{Node, _}]) ->
    Node;
node_of(Channel, [{First, _} | _] = Candidates) ->
    Host = chappe_esl_event:header(<<"variable_sip_req_host">>, Channel),
    Port = chappe_esl_event:header(<<"variable_sip_req_port">>, Channel),
    Match = [
        Node
     || {Node, Uri} <- Candidates,
        {ok, #{host := H} = U} <- [chappe_sip_uri:parse(Uri)],
        H =:= Host,
        Port =:= undefined orelse
            integer_to_binary(maps:get(port, U, 5060)) =:= Port
    ],
    case Match of
        [Node | _] -> Node;
        [] -> First
    end.

call_leg(gone, _Data) ->
    {error, gone};
call_leg(_State, #state{leg = L}) when L =/= undefined -> {ok, L};
call_leg(_State, #state{dialog = D, handed = true}) when D =/= undefined ->
    {ok, D};
call_leg(_State, _Data) ->
    none.

info_map(State, Data) ->
    #{
        backend => fs,
        state => State,
        id => Data#state.id,
        call_ref => Data#state.call_ref,
        node => Data#state.node,
        uuid => Data#state.uuid,
        conn => Data#state.conn,
        owner => Data#state.owner,
        dialog => Data#state.dialog,
        bridged => Data#state.handed
    }.

cause(hangup) -> <<"NORMAL_CLEARING">>;
cause(closed) -> <<"CONNECTION_CLOSED">>;
cause(Other) when is_binary(Other) -> Other;
cause(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).
