%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The notifier side of one event package (RFC 6665), for packages
%% whose every NOTIFY carries the full state of a resource: presence
%% (chappe_sip_presence) and message waiting (chappe_sip_mwi).
%%
%% The SUBSCRIBE handler answers the SUBSCRIBE with create_uas/3, naming
%% this process as the dialog owner, then calls add/4. From there:
%%   - the watcher gets the full state at once (RFC 6665 4.2.1.2), again on
%%     every refresh, and in the terminated NOTIFY of an unsubscribe;
%%   - put/3 sends the state to every watcher of the resource, never
%%     two NOTIFYs to one watcher closer than min_interval ms: a change
%%     held back goes out when the interval has passed, so none is lost;
%%   - NOTIFYs go through one process per watcher, in order, so a slow
%%     watcher never blocks the others.
%% The state itself comes from the callback module: Mod:body(Key, WState,
%% Data) -> {ContentType, Body}, where WState is the watcher's
%% (active, pending or polite) and Data what put/3 stored for Key.
-module(chappe_sip_notifier).
-behaviour(gen_server).

-export([
    start_link/3,
    start_link/4,
    add/4, add/5,
    put/3,
    put/4,
    put_async/4,
    get/2,
    put_next/4,
    set_state/3,
    set_interval/2,
    stats/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% The full state a watcher of Key gets: its content type and body.
-callback body(Key :: term(), WState :: atom(), Data :: term()) ->
    {binary(), binary()}.

-record(state, {
    mod :: module(),
    interval :: non_neg_integer(),
    %% dialog pid => watcher
    watchers = #{} :: #{pid() => map()},
    %% sender monitor ref => dialog pid
    sender_mons = #{} :: #{reference() => pid()},
    %% Key => what the callback renders from (MWI counts)
    data = #{} :: #{term() => term()},
    %% Key => the version of its data, for put/4: an older one is ignored
    versions = #{} :: #{term() => term()}
}).
-type state() :: #state{}.

-spec start_link(atom(), module(), non_neg_integer()) ->
    {ok, pid()} | {error, term()}.
start_link(Name, Mod, Interval) ->
    start_link(Name, Mod, Interval, #{}).

%% Opts: group => term(), a pg group of the chappe_sip scope the notifier
%% joins, so a put/3 on one node can reach the watchers of every node
%% (chappe_sip_mwi:update/2 casts to its members).
-spec start_link(atom(), module(), non_neg_integer(), map()) ->
    {ok, pid()} | {error, term()}.
start_link(Name, Mod, Interval, Opts) ->
    gen_server:start_link(
        {local, Name}, ?MODULE, {Mod, Interval, Opts}, []
    ).

%% A subscription to Key accepted by the SUBSCRIBE handler (its dialog is
%% owned by this process): send it the state now.
-spec add(
    atom(), chappe_sip_dialog:dialog(), term(), active | pending | polite
) ->
    ok.
add(Name, Dialog, Key, WState) ->
    add(Name, Dialog, Key, WState, false).

%% add/4 for a fetch (a SUBSCRIBE with Expires: 0) when Fetch: the state
%% goes out once, in a terminated NOTIFY (RFC 6665 4.4.3).
-spec add(atom(), chappe_sip_dialog:dialog(), term(), atom(), boolean()) -> ok.
add(Name, Dialog, Key, WState, Fetch) ->
    gen_server:call(Name, {add, Dialog, Key, WState, Fetch}).

%% Store Key's data and notify its watchers.
-spec put(atom(), term(), term()) -> ok.
put(Name, Key, Data) ->
    gen_server:call(Name, {put, Key, Data}).

%% put/3 with a Version: the data is taken only when Version is greater
%% (in term order) than the one Key holds, so puts made on several nodes
%% end the same on every node, whatever order they arrive in.
-spec put(atom(), term(), term(), term()) -> ok.
put(Name, Key, Data, Version) ->
    gen_server:call(Name, {put, Key, Data, Version}).

%% put/4 without waiting, to a notifier by name or pid (one on another
%% node, found in its group).
-spec put_async(atom() | pid(), term(), term(), term()) -> ok.
put_async(Server, Key, Data, Version) ->
    gen_server:cast(Server, {put, Key, Data, Version}).

%% put/4 with the version Next(Last) makes from the one last taken for
%% Key (undefined: none), in the notifier as it takes the data, so the
%% new version is later than whatever came before it here. Returns that
%% version, for the other nodes. Next runs in the notifier.
-spec put_next(atom(), term(), term(), fun((term()) -> term())) ->
    {ok, term()}.
put_next(Name, Key, Data, Next) when is_function(Next, 1) ->
    gen_server:call(Name, {put_next, Key, Data, Next}).

-spec get(atom(), term()) -> term() | undefined.
get(Name, Key) ->
    gen_server:call(Name, {get, Key}).

%% Move the watchers of Key whose state is From to To (a pending
%% subscription authorized), and notify them.
-spec set_state(atom(), term(), fun((pid(), atom()) -> atom())) -> ok.
set_state(Name, Key, Fun) ->
    gen_server:call(Name, {set_state, Key, Fun}).

%% The least time between two NOTIFYs to one watcher, ms.
-spec set_interval(atom(), non_neg_integer()) -> ok.
set_interval(Name, Ms) ->
    gen_server:call(Name, {interval, Ms}).

%% Current watcher count and supervised sender pids.
-spec stats(atom()) -> map().
stats(Name) ->
    gen_server:call(Name, stats).

%% ---- gen_server ----

-spec init({module(), non_neg_integer(), map()}) -> {ok, state()}.
init({Mod, Interval, Opts}) ->
    ok =
        case Opts of
            #{group := Group} ->
                pg:join(chappe_sip_call:scope(), Group, self());
            #{} ->
                ok
        end,
    {ok, #state{mod = Mod, interval = Interval}}.

handle_call(stats, _From, S) ->
    Senders = [
        SPid
     || _ := #{sender := SPid} <- S#state.watchers, is_pid(SPid)
    ],
    Info = #{watchers => map_size(S#state.watchers), senders => Senders},
    {reply, Info, S};
handle_call({interval, I}, _From, S) ->
    {reply, ok, S#state{interval = I}};
handle_call({add, Dialog, Key, WState, Fetch}, _From, S) ->
    Pid = chappe_sip_dialog:pid(Dialog),
    W0 = #{
        dialog => Dialog,
        key => Key,
        wstate => WState,
        sender => undefined,
        sender_mon => undefined,
        last => undefined,
        held => false
    },
    S1 = S#state{watchers = (S#state.watchers)#{Pid => W0}},
    First =
        case {Fetch, WState} of
            {true, _} -> {terminated, timeout};
            {false, rejected} -> {terminated, rejected};
            {false, _} -> active_state(WState)
        end,
    {reply, ok, notify_now(Pid, First, S1)};
handle_call({put, Key, Data}, _From, S) ->
    S1 = S#state{data = (S#state.data)#{Key => Data}},
    {reply, ok, notify_key(Key, S1)};
handle_call({put, Key, Data, Version}, _From, S) ->
    {reply, ok, versioned(Key, Data, Version, S)};
handle_call({put_next, Key, Data, Next}, _From, S) ->
    Version = Next(maps:get(Key, S#state.versions, undefined)),
    {reply, {ok, Version}, versioned(Key, Data, Version, S)};
handle_call({get, Key}, _From, S) ->
    {reply, maps:get(Key, S#state.data, undefined), S};
handle_call({set_state, Key, Fun}, _From, S) ->
    {reply, ok, set_state_of(Key, Fun, S)}.

set_state_of(Key, Fun, S) ->
    Moved = [
        {Pid, New}
     || {Pid, WS, New} <- [
            {P, WS0, Fun(P, WS0)}
         || P := #{key := K, wstate := WS0} <- S#state.watchers, K =:= Key
        ],
        New =/= WS
    ],
    lists:foldl(
        fun({Pid, New}, Acc) ->
            W = maps:get(Pid, Acc#state.watchers),
            Acc1 = Acc#state{
                watchers = (Acc#state.watchers)#{Pid := W#{wstate := New}}
            },
            case New of
                rejected -> notify_now(Pid, {terminated, rejected}, Acc1);
                _ -> notify_now(Pid, current, Acc1)
            end
        end,
        S,
        Moved
    ).

handle_cast({put, Key, Data, Version}, S) ->
    %% a put/4 made on another node (see start_link/4's group); its
    %% stamp moves this node's clock (chappe_sip_hlc)
    ok = seen(Version),
    {noreply, versioned(Key, Data, Version, S)}.

seen({Stamp, _Node, _N}) -> chappe_sip_hlc:seen(Stamp);
seen(_Version) -> ok.

handle_info({chappe_sip_dialog, D, {refreshed, _}, _Req}, S) ->
    %% RFC 6665 4.2.1.2: a NOTIFY after every accepted refresh
    Pid = chappe_sip_dialog:pid(D),
    {noreply, notify_now(Pid, current, S)};
handle_info({chappe_sip_dialog, D, unsubscribed, _Req}, S) ->
    %% the state once more, in the terminated NOTIFY (RFC 6665 4.4.3)
    {noreply, notify_now(chappe_sip_dialog:pid(D), {terminated, timeout}, S)};
handle_info({chappe_sip_dialog, D, destroy, _Why}, S) ->
    {noreply, drop(chappe_sip_dialog:pid(D), S)};
handle_info({chappe_sip_dialog, _D, _Event, _Req}, S) ->
    {noreply, S};
handle_info({chappe_sip_dialog, _D, _Event, _Req, _Res}, S) ->
    {noreply, S};
handle_info({flush, Pid}, S) ->
    case S#state.watchers of
        #{Pid := #{held := true} = W} ->
            S1 = S#state{
                watchers = (S#state.watchers)#{Pid := W#{held := false}}
            },
            {noreply, notify_now(Pid, current, S1)};
        _ ->
            {noreply, S}
    end;
handle_info({chappe_sip_esc, changed, Key, _Event}, S) ->
    {noreply, notify_key(Key, S)};
handle_info({'DOWN', Mon, process, _Sender, _Why}, S) ->
    {noreply, sender_down(Mon, S)};
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Reason, #state{watchers = Ws}) ->
    maps:foreach(
        fun
            (_Pid, #{sender := Sender}) when is_pid(Sender) ->
                chappe_sip_notify_sender:stop(Sender);
            (_Pid, _W) ->
                ok
        end,
        Ws
    ).

%% ---- internal ----

versioned(Key, Data, Version, #state{versions = V} = S) ->
    case V of
        #{Key := Old} when Old >= Version ->
            S;
        _ ->
            S1 = S#state{
                data = (S#state.data)#{Key => Data},
                versions = V#{Key => Version}
            },
            notify_key(Key, S1)
    end.

active_state(pending) -> pending;
active_state(_) -> active.

%% the state of a watcher's key, to every watcher of it, throttled
notify_key(Key, S) ->
    maps:fold(
        fun
            (Pid, #{key := K}, Acc) when K =:= Key -> throttled(Pid, Acc);
            (_Pid, _W, Acc) -> Acc
        end,
        S,
        S#state.watchers
    ).

throttled(Pid, #state{interval = I} = S) ->
    #{last := Last, held := Held} = W = maps:get(Pid, S#state.watchers),
    Now = erlang:monotonic_time(millisecond),
    case Last of
        _ when Held ->
            S;
        L when is_integer(L), Now - L < I ->
            _ = erlang:send_after(L + I - Now, self(), {flush, Pid}),
            S#state{watchers = (S#state.watchers)#{Pid := W#{held := true}}};
        _ ->
            notify_now(Pid, current, S)
    end.

%% send the watcher the state of its key now, as State (current: as its
%% wstate says)
notify_now(Pid, State, #state{mod = Mod} = S) ->
    case ensure_sender(Pid, S) of
        {ok, Sender, #{key := Key, wstate := WS} = W, S1} ->
            {CT, Body} = Mod:body(
                Key, WS, maps:get(Key, S1#state.data, undefined)
            ),
            SubState =
                case State of
                    current -> active_state(WS);
                    Other -> Other
                end,
            Spec = #{state => SubState, content_type => CT, body => Body},
            _ = chappe_sip_notify_sender:send(Sender, Spec),
            Now = erlang:monotonic_time(millisecond),
            S1#state{watchers = (S1#state.watchers)#{Pid := W#{last := Now}}};
        none ->
            S
    end.

ensure_sender(Pid, #state{watchers = Ws} = S) ->
    case Ws of
        #{Pid := #{sender := Sender} = W} when is_pid(Sender) ->
            {ok, Sender, W, S};
        #{Pid := #{dialog := Dialog} = W} ->
            case
                chappe_sip_notify_sender_sup:start_sender(
                    self(), Dialog, #{mode => full}
                )
            of
                {ok, Sender} ->
                    Mon = monitor(process, Sender),
                    W1 = W#{sender := Sender, sender_mon := Mon},
                    S1 = S#state{
                        watchers = Ws#{Pid := W1},
                        sender_mons = (S#state.sender_mons)#{Mon => Pid}
                    },
                    {ok, Sender, W1, S1};
                {error, _} ->
                    none
            end;
        _ ->
            none
    end.

sender_down(Mon, #state{sender_mons = Mons, watchers = Ws} = S) ->
    case maps:take(Mon, Mons) of
        {Pid, Mons1} ->
            S1 = S#state{sender_mons = Mons1},
            case Ws of
                #{Pid := #{sender_mon := Mon} = W} ->
                    W1 = W#{sender := undefined, sender_mon := undefined},
                    S1#state{watchers = Ws#{Pid := W1}};
                _ ->
                    S1
            end;
        error ->
            S
    end.

drop(Pid, #state{watchers = Ws, sender_mons = Mons} = S) ->
    case maps:take(Pid, Ws) of
        {#{sender := Sender, sender_mon := Mon}, Ws1} ->
            Mons1 = stop_sender(Sender, Mon, Mons),
            S#state{watchers = Ws1, sender_mons = Mons1};
        error ->
            S
    end.

stop_sender(Sender, Mon, Mons) ->
    _ = is_reference(Mon) andalso demonitor(Mon, [flush]),
    _ = is_pid(Sender) andalso chappe_sip_notify_sender:stop(Sender),
    maps:remove(Mon, Mons).
