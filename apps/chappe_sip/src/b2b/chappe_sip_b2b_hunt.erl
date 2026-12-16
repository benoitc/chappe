%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Per-transaction A-side hunt state for B2BUA serial hunts
%% (`pass_failure => false').
%%
%% Holds `{atag, aleg, acseq}' keyed by the inbound server transaction handle
%% in a supervised ETS table owned by this process (under chappe_sip_b2b_sup)
%% instead of the request worker's process dictionary. Each writer process is
%% monitored so entries are automatically reclaimed on normal exit, exception,
%% or abrupt worker death, as well as cleared explicitly on call answer or
%% request-worker completion.
-module(chappe_sip_b2b_hunt).
-behaviour(gen_server).

-export([start_link/0, get/1, put/2, erase/1, count/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, chappe_sip_b2b_hunt).

-record(state, {
    %% owner pid => {monitor ref, [TxnH]}
    owners = #{} :: #{pid() => {reference(), [non_neg_integer()]}},
    %% txn handle => owner pid
    txns = #{} :: #{non_neg_integer() => pid()}
}).
-type state() :: #state{}.

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec get(non_neg_integer() | undefined) -> map().
get(undefined) ->
    #{};
get(TxnH) ->
    try ets:lookup(?TAB, TxnH) of
        [{TxnH, _Owner, Data}] -> Data;
        [] -> #{}
    catch
        error:badarg -> #{}
    end.

-spec put(non_neg_integer() | undefined, map()) -> ok.
put(undefined, _Data) ->
    ok;
put(TxnH, Data) when is_map(Data) ->
    Owner = self(),
    try
        true = ets:insert(?TAB, {TxnH, Owner, Data}),
        gen_server:cast(?MODULE, {track, TxnH, Owner}),
        ok
    catch
        error:badarg -> ok
    end.

-spec erase(non_neg_integer() | undefined) -> ok.
erase(undefined) ->
    ok;
erase(TxnH) ->
    try
        true = ets:delete(?TAB, TxnH),
        gen_server:cast(?MODULE, {untrack, TxnH}),
        ok
    catch
        error:badarg -> ok
    end.

-spec count() -> non_neg_integer().
count() ->
    case ets:info(?TAB, size) of
        undefined -> 0;
        N -> N
    end.

%% ---- gen_server ----

-spec init([]) -> {ok, state()}.
init([]) ->
    ?TAB = ets:new(?TAB, [
        named_table, public, set, {read_concurrency, true}
    ]),
    {ok, #state{}}.

handle_call(_Req, _From, S) ->
    {reply, {error, unknown_call}, S}.

handle_cast({track, TxnH, Owner}, S) ->
    {noreply, track(TxnH, Owner, S)};
handle_cast({untrack, TxnH}, S) ->
    {noreply, untrack(TxnH, S)};
handle_cast(_Msg, S) ->
    {noreply, S}.

handle_info({'DOWN', Mon, process, Owner, _Reason}, #state{owners = Os} = S) ->
    case maps:take(Owner, Os) of
        {{Mon, Txns}, Os1} ->
            _ = [ets:delete(?TAB, T) || T <- Txns],
            TxnsMap = maps:without(Txns, S#state.txns),
            {noreply, S#state{owners = Os1, txns = TxnsMap}};
        _ ->
            {noreply, S}
    end;
handle_info(_Info, S) ->
    {noreply, S}.

%% ---- internal ----

track(TxnH, Owner, #state{txns = Ts} = S) ->
    case ets:member(?TAB, TxnH) of
        false ->
            S;
        true ->
            S1 =
                case maps:find(TxnH, Ts) of
                    {ok, Old} when Old =/= Owner -> untrack(TxnH, S);
                    _ -> S
                end,
            add_owner_txn(TxnH, Owner, S1)
    end.

add_owner_txn(TxnH, Owner, #state{owners = Os, txns = Ts} = S) ->
    case Os of
        #{Owner := {Mon, List}} ->
            List1 =
                case lists:member(TxnH, List) of
                    true -> List;
                    false -> [TxnH | List]
                end,
            S#state{
                owners = Os#{Owner := {Mon, List1}}, txns = Ts#{TxnH => Owner}
            };
        _ ->
            case is_process_alive(Owner) of
                true ->
                    Mon = monitor(process, Owner),
                    S#state{
                        owners = Os#{Owner => {Mon, [TxnH]}},
                        txns = Ts#{TxnH => Owner}
                    };
                false ->
                    _ = ets:delete(?TAB, TxnH),
                    S
            end
    end.

untrack(TxnH, #state{owners = Os, txns = Ts} = S) ->
    case maps:take(TxnH, Ts) of
        {Owner, Ts1} ->
            Os1 = drop_owner_txn(Owner, TxnH, Os),
            S#state{owners = Os1, txns = Ts1};
        error ->
            S
    end.

drop_owner_txn(Owner, TxnH, Os) ->
    case maps:find(Owner, Os) of
        {ok, {Mon, List}} ->
            case lists:delete(TxnH, List) of
                [] ->
                    demonitor(Mon, [flush]),
                    maps:remove(Owner, Os);
                Rest ->
                    Os#{Owner := {Mon, Rest}}
            end;
        error ->
            Os
    end.
