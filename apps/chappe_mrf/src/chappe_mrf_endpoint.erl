%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc One FreeSWITCH channel under chappe_mrf's control (an endpoint).
%%
%% It is registered under its correlation id until FreeSWITCH connects
%% the channel's outbound socket (chappe_mrf_esl); it then starts a
%% chappe_esl_call on that connection, answers the channel, and turns
%% the call's messages into {chappe_mrf, Ep, Event} for its owner:
%%
%%   {dtmf, Digit}       a DTMF digit from the channel
%%   {hangup, Cause}     the channel hung up (or its socket closed)
%%   {node_down, Node}   the FreeSWITCH node went down
%%   {tone, Name}        a tone of detect_tones/2 was heard
%%   {fax, detected}     detect_fax/1,2 heard a fax tone
%%   {complete, App, Ev} an application nobody waited for ended (one
%%                       run with wait => false, or the dialplan's)
%%   {unheld, Why}       the hold of chappe_mrf:hold/2 ended other than
%%                       by unhold/1: {exec, App} (an application that
%%                       puts media on the channel sent while held),
%%                       stopped (stop_play/1,2), hangup, or what the
%%                       call says ended the music: moved, conference,
%%                       replaced (chappe_mrf_hold)
%%   {recorded, Id}      a session recording started with store =>
%%                       default ended with the channel and is in the
%%                       recording store under Id
%%   {record_failed, Path, Reason}  it could not be adopted
%%
%% and, when the owner asked with events => [...] at start (the call
%% subscribes to them on the channel's socket):
%%
%%   {playback_start, File}          playback_start
%%   {playback_stop, File, Status}   playback_stop (Status: the binary
%%                                   "done" or "break")
%%   {custom, Subclass, Ev}          {custom, Subclass}
%%   {channel, Name, Ev}             {channel, Name}: any other event
%%
%% Commands run in the caller's process on the chappe_esl_call (call/1),
%% so a long playback blocks the caller, not the endpoint: DTMF keeps
%% flowing to the owner meanwhile.
%%
%% The endpoint keeps the hold of chappe_mrf:hold/2: rtpengine plays the
%% music to the caller (chappe_sip_b2b:music_to_peer/2 on the endpoint's
%% leg) and FreeSWITCH is told nothing. A command that plays or records
%% asks for the call with exec_call/2, which stops the music first
%% (chappe_mrf_hold).
%%
%% Watchers (a conference) get {chappe_mrf_endpoint, Ep, Event}: hangup,
%% {event, Ev} for the channel's CUSTOM events (conference::maintenance),
%% {complete, App, Ev} for an application nobody waited for, {dtmf, Digit}.
%%
%% An endpoint made by create_endpoint also owns the INVITE dialog to
%% FreeSWITCH until bridge/2 hands it to a call (handed/1).
%%
%% When the owner exits, the endpoint stops: chappe_esl_call then stops
%% the forks and recordings it started and kills the channel, and the
%% dialog, if still ours, is torn down with it.
-module(chappe_mrf_endpoint).
-behaviour(gen_statem).

-export([start/1, start_link/1]).
-export([attach/3, await/2, call/1, info/1, watch/2, set_dialog/2]).
-export([bridged/2, mark_call/2]).
-export([handed/1, destroy/1, check_events/1, set_owner/2]).
-export([track_recording/4]).
-export([hold/2, unhold/1, exec_call/2, stop_call/2]).
-export([callback_mode/0, init/1, waiting/3, ready/3, gone/3, terminate/3]).

-export_type([endpoint/0]).

-type endpoint() :: pid().

-define(LINGER, 30000).
%% how long a gone endpoint waits for the outcome of its adoptions
-define(ADOPT_LINGER, 70000).
%% how long a file whose close was never seen must hold its size
-define(ORPHAN_SETTLE, 2000).

-record(state, {
    id :: binary(),
    %% the call it serves (call_ref at start): X-Chappe-Call on its INVITE,
    %% and the ref of its chappe_esl_call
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
    %% the call leg that is the channel when the call made it
    %% (connect_caller/3): not the endpoint's dialog, which it has none of
    leg :: chappe_sip_dialog:dialog() | undefined,
    watchers = #{} :: #{pid() => reference()},
    subscribed = [] :: [term()],
    %% the events the owner asked for, beyond dtmf and hangup
    events = [] :: [event_spec()],
    %% session recordings to adopt into the store when they end, by the
    %% path FreeSWITCH writes: the call_ref and meta to adopt them under
    recordings = #{} :: #{binary() => {binary(), map()}},
    %% adoptions started whose outcome has not come yet
    adopting = 0 :: non_neg_integer(),
    %% rtpengine plays hold/2's music to the caller (chappe_mrf_hold)
    held = false :: boolean()
}).
-type state() :: #state{}.
%% What an owner may ask to hear (events => [...] at start).
-type event_spec() ::
    playback_start | playback_stop | {custom, binary()} | {channel, binary()}.
-export_type([event_spec/0]).

%% Args: id (required), owner (default the caller), candidates ([{Node,
%% SipUri}], the nodes the INVITE may land on), answer (answer the
%% channel when it connects, default true), linger (ms the endpoint
%% stays after the hangup, for a late node_down; default 30 s).
-spec start(map()) -> {ok, endpoint()} | {error, term()}.
start(Args) ->
    chappe_mrf_sup:start_endpoint(maps:merge(#{owner => self()}, Args)).

-spec start_link(map()) -> gen_statem:start_ret().
start_link(Args) ->
    gen_statem:start_link(?MODULE, Args, []).

%% The outbound socket of the endpoint's channel connected.
-spec attach(endpoint(), pid(), chappe_esl_event:event()) ->
    ok | {error, term()}.
attach(Ep, Conn, Channel) ->
    safe(Ep, {attach, Conn, Channel}, 10000).

%% Wait until the channel is connected and answered: {ok, Uuid}.
-spec await(endpoint(), timeout()) -> {ok, binary()} | {error, term()}.
await(Ep, Timeout) ->
    case safe(Ep, await, Timeout) of
        {error, {timeout, _}} -> {error, timeout};
        Other -> Other
    end.

%% The chappe_esl_call that drives the channel.
-spec call(endpoint()) -> {ok, chappe_esl_call:call()} | {error, term()}.
call(Ep) ->
    safe(Ep, call, 5000).

-spec info(endpoint()) -> map() | {error, term()}.
info(Ep) ->
    safe(Ep, info, 5000).

%% Adopt the session recording FreeSWITCH writes at Path into the store
%% under Ref once FreeSWITCH has closed it: its RECORD_STOP (after
%% record_session_stop/2, or after the hangup, while the endpoint
%% lingers), and the owner gets {recorded, Id}. A recording whose close
%% was never seen (the endpoint goes first, or no RECORD_STOP came by the
%% end of the linger) is copied, never moved, once it stops growing.
-spec track_recording(endpoint(), binary(), binary(), map()) ->
    ok | {error, term()}.
track_recording(Ep, Path, Ref, Meta) ->
    safe(Ep, {recording, {track, Path, Ref, Meta}}, 5000).

%% Pid gets {chappe_mrf_endpoint, Ep, Event} from now on.
-spec watch(endpoint(), pid()) -> ok | {error, term()}.
watch(Ep, Pid) ->
    safe(Ep, {watch, Pid}, 5000).

%% Hand the endpoint to another owner: it gets the events from now on, and
%% its exit is what ends the endpoint.
-spec set_owner(endpoint(), pid()) -> ok | {error, term()}.
set_owner(Ep, Owner) when is_pid(Owner) ->
    safe(Ep, {set_owner, Owner}, 5000).

%% The INVITE dialog of an endpoint made by create_endpoint.
-spec set_dialog(endpoint(), chappe_sip_dialog:dialog()) ->
    ok | {error, term()}.
set_dialog(Ep, Dialog) ->
    safe(Ep, {set_dialog, Dialog}, 5000).

%% The channel is Dialog, a leg of the call that made it
%% (connect_caller/3); the endpoint has no dialog of its own.
-spec bridged(endpoint(), chappe_sip_dialog:dialog()) -> ok | {error, term()}.
bridged(Ep, Dialog) ->
    safe(Ep, {bridged, Dialog}, 5000).

%% The call that carries the endpoint's dialog now, whichever it is (one
%% an attended transfer moved it to) and on whichever leg, marks that leg
%% a conference (Is) or a plain party (chappe_sip_b2b:set_conference/2).
%% Runs in the caller. ok for an endpoint no call carries; {error, gone}
%% once its channel hung up, as its call has another party by then.
-spec mark_call(endpoint(), boolean()) -> ok | {error, term()}.
mark_call(Ep, Is) ->
    case safe(Ep, call_leg, 5000) of
        {ok, D} -> chappe_sip_b2b:set_conference(D, Is);
        none -> ok;
        {error, _} = Err -> Err
    end.

%% Play File, a file rtpengine reads, to the endpoint's caller, looped,
%% until unhold/1: the call that carries the endpoint's leg plays it to
%% the party facing that leg (chappe_sip_b2b:music_to_peer/2). Its result
%% is rtpengine's answer. {error, already_held}, {error, no_call} for an
%% endpoint no call carries, {error, hangup} after the hangup.
-spec hold(endpoint(), binary()) -> ok | {error, term()}.
hold(Ep, File) ->
    held(Ep, {hold, File}).

%% Stop the music of hold/2: the music's stop result, {error, not_held}
%% without a hold, {error, hangup} after the hangup.
-spec unhold(endpoint()) -> ok | {error, term()}.
unhold(Ep) ->
    held(Ep, unhold).

%% The chappe_esl_call to run App on, a command that plays or records: a
%% hold ends first (its music stopped), and the owner gets {unheld,
%% {exec, App}}.
-spec exec_call(endpoint(), binary()) ->
    {ok, chappe_esl_call:call()} | {error, term()}.
exec_call(Ep, App) ->
    held(Ep, {exec, App}).

%% The chappe_esl_call to stop the media on (stop_play/1,2 with Scope),
%% or held: a hold ends first, the owner told {unheld, stopped}, and with
%% Scope current that is the whole stop.
-spec stop_call(endpoint(), current | all) ->
    {ok, chappe_esl_call:call()} | held | {error, term()}.
stop_call(Ep, Scope) ->
    held(Ep, {stop, Scope}).

%% the music's play or stop waits on rtpengine (10 s at most)
held(Ep, Req) ->
    case safe(Ep, {held, Req}, 15000) of
        {error, {timeout, _}} -> {error, timeout};
        Other -> Other
    end.

%% The dialog was handed to a call (bridge/2): it is not the endpoint's
%% to tear down any more.
-spec handed(endpoint()) -> {ok, chappe_sip_dialog:dialog()} | {error, term()}.
handed(Ep) ->
    safe(Ep, handed, 5000).

%% Hang the channel up and stop.
-spec destroy(endpoint()) -> ok.
destroy(Ep) ->
    _ = safe(Ep, destroy, 15000),
    ok.

safe(Ep, Req, Timeout) ->
    try
        gen_statem:call(Ep, Req, Timeout)
    catch
        exit:{timeout, _} -> {error, {timeout, Req}};
        exit:_ -> {error, gone}
    end.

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
waiting({call, _From}, {held, _}, _Data) ->
    {keep_state_and_data, [postpone]};
waiting(EventType, Msg, Data) ->
    common(EventType, Msg, waiting, Data).

ready({call, From}, Req, Data) when Req =:= await; Req =:= call ->
    {keep_state_and_data, [{reply, From, {ok, ready_value(Req, Data)}}]};
ready({call, From}, {held, Req}, #state{held = Held, call = Call} = Data) ->
    Ctx = #{
        call => Call,
        leg => call_leg(ready, Data),
        notify => fun(Ev) -> notify(Data, Ev) end
    },
    {Reply, Held1} = chappe_mrf_hold:request(Req, Held, Ctx),
    {keep_state, Data#state{held = Held1}, [{reply, From, Reply}]};
ready(info, {chappe_esl_call, Call, Msg}, #state{call = Call} = Data) ->
    call_msg(Msg, Data);
ready(info, {chappe_sip_b2b, music_to_peer, {ended, Why}}, Data) ->
    %% the call ended the hold's music (a party change, a room)
    _ = Data#state.held andalso notify(Data, {unheld, Why}),
    {keep_state, Data#state{held = false}};
ready(EventType, Msg, Data) ->
    common(EventType, Msg, ready, Data).

gone({call, From}, Req, _Data) when Req =:= await; Req =:= call ->
    hung_up(From);
gone({call, From}, {held, _}, _Data) ->
    hung_up(From);
gone(state_timeout, linger, #state{recordings = R, adopting = 0}) when
    map_size(R) =:= 0
->
    {stop, normal};
gone(state_timeout, linger, Data) ->
    %% recordings whose RECORD_STOP never came are copied (FreeSWITCH may
    %% still hold them), and the endpoint waits for the store's outcome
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
    W1 =
        case W of
            #{Pid := _} -> W;
            _ -> W#{Pid => monitor(process, Pid)}
        end,
    {keep_state, Data#state{watchers = W1}, [{reply, From, ok}]};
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
    case {D, H} of
        {undefined, _} ->
            {keep_state_and_data, [{reply, From, {error, no_dialog}}]};
        {_, true} ->
            {keep_state_and_data, [{reply, From, {error, already_bridged}}]};
        _ ->
            {keep_state, Data#state{handed = true}, [{reply, From, {ok, D}}]}
    end;
common({call, From}, destroy, _State, Data) ->
    teardown(Data),
    {stop_and_reply, normal, [{reply, From, ok}]};
common({call, From}, {recording, Req}, _State, Data) ->
    {Reply, Data1} = recording(Req, Data),
    {keep_state, Data1, [{reply, From, Reply}]};
common({call, From}, {attach, _, _}, _State, _Data) ->
    {keep_state_and_data, [{reply, From, {error, attached}}]};
common(info, {chappe_audio_store, _Job, {adopted, Key, Result}}, _State, Data) ->
    adopted(Result, Key, Data),
    keep_state_and_data;
common(info, {'DOWN', Mon, process, _, _}, _State, #state{owner_mon = Mon}) ->
    %% chappe_esl_call cleans the channel up when it sees us go, and the
    %% dialog fsm tears a dialog still ours down with its owner
    {stop, normal};
common(info, {'DOWN', Mon, process, Pid, _}, _State, #state{watchers = W} = D) ->
    case W of
        #{Pid := Mon} ->
            {keep_state, D#state{watchers = maps:remove(Pid, W)}};
        _ ->
            keep_state_and_data
    end;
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
common(_EventType, _Msg, _State, _Data) ->
    keep_state_and_data.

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

%% The owner messages a channel event makes, from what the owner asked.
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

%% Checked in the caller's process: {error, {bad_option, events}} there,
%% never a crash of the endpoint.
-spec check_events(term()) -> ok | {error, {bad_option, events}}.
check_events(Events) when is_list(Events) ->
    case lists:all(fun valid_event/1, Events) of
        true -> ok;
        false -> {error, {bad_option, events}}
    end;
check_events(_) ->
    {error, {bad_option, events}}.

valid_event(playback_start) -> true;
valid_event(playback_stop) -> true;
valid_event({custom, S}) -> chappe_esl_call:event_word(S);
valid_event({channel, <<"CUSTOM">>}) -> false;
valid_event({channel, N}) -> chappe_esl_call:event_word(N);
valid_event(_) -> false.

%% What the call subscribes to for the owner's events.
esl_events(Events) ->
    lists:usort([esl_event(E) || E <- Events]).

esl_event(playback_start) -> <<"PLAYBACK_START">>;
esl_event(playback_stop) -> <<"PLAYBACK_STOP">>;
esl_event({custom, S}) -> {custom, S};
esl_event({channel, N}) -> N.

%% a request the hangup came before
hung_up(From) ->
    {keep_state_and_data, [{reply, From, {error, hangup}}]}.

hungup(Cause, #state{linger = Linger} = Data) ->
    %% the music goes with the call: nothing to stop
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

%% FreeSWITCH closed a file it recorded: a tracked one goes to the store.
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

%% One recording to a job of the store; a refusal is the owner's news.
adopt_one(Path, {Ref, Meta}, Notify, Extra, Data) ->
    case chappe_mrf_store:adopt_async(Path, Ref, Meta, Notify, Extra) of
        {ok, _Job, _Key} -> ok;
        {error, Reason} -> notify(Data, {record_failed, Path, Reason})
    end.

%% The session recordings whose close FreeSWITCH never reported: each is
%% copied (keep: FreeSWITCH may still hold the file, never remove it) by a
%% job of the store once it stops growing, which tells this endpoint
%% (Notify) the outcome, and the endpoint its owner {recorded, Id}
%% (adopted/3). Stop says whether the channel is still up and must stop
%% recording first (the endpoint goes before its hangup; nobody is then
%% told). The tracked ones are forgotten here, so they are adopted once.
adopt_recordings(#state{recordings = Recs} = Data, Stop) ->
    Notify =
        case Stop of
            true -> undefined;
            false -> self()
        end,
    maps:foreach(
        fun(Path, {Ref, Meta}) ->
            %% uuid_record stop, an api: it waits behind no application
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

%% A job's outcome: the owner hears of it.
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

ready_value(await, #state{uuid = Uuid}) -> Uuid;
ready_value(call, #state{call = Call}) -> Call.

%% destroy/1: the channel goes, then the dialog if it is still ours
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

%% watchers hear of an endpoint that goes before its hangup (destroy/1,
%% the owner's exit)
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

%% The node the INVITE landed on: the candidate whose address the
%% channel's request URI names.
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

%% the dialog that is the channel in a call: the call's own leg, or the
%% endpoint's dialog once handed to a call (bridge/3)
call_leg(gone, _Data) ->
    {error, gone};
call_leg(_State, #state{leg = L}) when L =/= undefined -> {ok, L};
call_leg(_State, #state{dialog = D, handed = true}) when D =/= undefined ->
    {ok, D};
call_leg(_State, _Data) ->
    none.

info_map(State, Data) ->
    #{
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
