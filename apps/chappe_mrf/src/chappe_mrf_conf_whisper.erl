%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc A supervisor's whisper in a room (chappe_mrf_conf:whisper/3): it
%% is heard by its target only, and still hears the whole room. The room
%% keeps #{Supervisor => Target} and sets the relations through its
%% backend's relate/4 (chappe_mix:relate/4 on native, mod_conference's
%% relate on fs): every member but the target and the supervisor does not
%% hear the supervisor. Only the relations that change are sent: a member
%% that hears the supervisor already gets no hear (mod_conference refuses
%% to clear a relation it does not have).
%%
%% A member who joins gets nohear toward each supervisor that whispers. A
%% supervisor whose target left keeps no target (none): every member, one
%% who joins next too, still does not hear it, until unwhisper/2 or a new
%% whisper/3, so that nothing the supervisor says reaches the room
%% unasked. The receivers hear {whisper_ended, Supervisor, Target} when
%% the target or the supervisor leaves.
%%
%% A supervisor moved to another room (transfer/3, a cluster move) takes
%% its whisper along in its join options (carried/2): the call of its
%% target, or none. There it is heard by the member on that call only,
%% when it is in; else by nobody (none), and that room's receivers hear
%% {whisper_ended, Supervisor, Target}, Target the id it had in the room
%% it left.
-module(chappe_mrf_conf_whisper).

-include("chappe_mrf_conf.hrl").

-export([call/2, joined/2, gone/2, carried/2]).

%% relate/4 ({set, L, Sp, Rel}), whisper/3 ({whisper, Sup, Target}) and
%% unwhisper/2 ({unwhisper, Sup}), in the room: each needs the backend's
%% relate/4.
-spec call(
    {set, binary(), binary(), hear | nohear}
    | {whisper, binary(), binary()}
    | {unwhisper, binary()},
    #state{}
) -> {reply, ok | {error, term()}, #state{}}.
call(Req, S) ->
    chappe_mrf_conf_backend:supported(relate, 4, S, fun(_Mod) ->
        run(Req, S)
    end).

run({set, L, Sp, Rel}, S) ->
    {reply, chappe_mrf_conf_backend:relate(L, Sp, Rel, S), S};
run({whisper, Sup, Sup}, S) ->
    {reply, {error, badarg}, S};
run({whisper, Sup, Target}, #state{members = M, whispers = W} = S) ->
    case M of
        #{Sup := _, Target := _} ->
            Changes = start(Sup, Target, maps:find(Sup, W), M),
            {reply, relate_all(Changes, S), S#state{
                whispers = W#{Sup => Target}
            }};
        #{} ->
            {reply, {error, not_member}, S}
    end;
run({unwhisper, Sup}, #state{members = M, whispers = W} = S) ->
    case {M, W} of
        {#{Sup := _}, #{Sup := Target}} ->
            Hear = [
                {L, Sup, hear}
             || L <- maps:keys(M), L =/= Sup, L =/= Target
            ],
            {reply, relate_all(Hear, S), S#state{
                whispers = maps:remove(Sup, W)
            }};
        {#{Sup := _}, #{}} ->
            {reply, ok, S};
        {#{}, _} ->
            {reply, {error, not_member}, S}
    end.

%% The relations a whisper of Sup to Target changes, from no whisper, the
%% same one, or one to another member (none: its target left)
start(Sup, Target, error, M) ->
    [{L, Sup, nohear} || L <- maps:keys(M), L =/= Sup, L =/= Target];
start(_Sup, Target, {ok, Target}, _M) ->
    [];
start(Sup, Target, {ok, Old}, M) ->
    [{Target, Sup, hear} | [{Old, Sup, nohear} || is_map_key(Old, M)]].

%% every change made, whatever one of them returns; the first error is
%% the reply (the whisper is kept: unwhisper/2 undoes what was set)
relate_all(Changes, S) ->
    lists:foldl(
        fun({L, Sp, Rel}, Acc) ->
            first_error(Acc, chappe_mrf_conf_backend:relate(L, Sp, Rel, S))
        end,
        ok,
        Changes
    ).

first_error(ok, R) -> R;
first_error(Err, _R) -> Err.

%% Member Id is in: it does not hear the supervisors that whisper. A
%% supervisor moved here with its whisper (a whisper join option) whispers
%% again; the events to emit once its joined is out come back.
-spec joined(binary(), #state{}) -> {#state{}, [tuple()]}.
joined(Id, #state{members = M} = S) ->
    case maps:take(whisper, maps:get(Id, M)) of
        {Carried, Mb} ->
            arrived(
                Id, Carried, hears_not(Id, S#state{members = M#{Id := Mb}})
            );
        error ->
            {hears_not(Id, S), []}
    end.

hears_not(_Id, #state{whispers = W} = S) when map_size(W) =:= 0 ->
    S;
hears_not(Id, #state{whispers = W} = S) ->
    _ = [
        log(chappe_mrf_conf_backend:relate(Id, Sup, nohear, S), Id, Sup)
     || Sup <- maps:keys(W), Sup =/= Id
    ],
    S.

%% Supervisor Sup came with what carried/2 gave: heard by the member on
%% its target's call only, when it is here; else by nobody, and the
%% whisper ended.
arrived(Sup, Carried, #state{members = M, whispers = W} = S) ->
    {Target, Ended} =
        case Carried of
            {Call, Old} ->
                case on_call(Call, S) of
                    {ok, T} when T =/= Sup -> {T, []};
                    _ -> {none, [{whisper_ended, Sup, Old}]}
                end;
            _None ->
                {none, []}
        end,
    _ = [
        log(chappe_mrf_conf_backend:relate(L, Sup, nohear, S), L, Sup)
     || L <- maps:keys(M), L =/= Sup, L =/= Target
    ],
    {S#state{whispers = W#{Sup => Target}}, Ended}.

on_call({b2b, B2b}, S) -> chappe_mrf_conf_backend:member_by(b2b, B2b, S);
on_call({ep, Ep}, S) -> chappe_mrf_conf_backend:member_by(ep, Ep, S);
on_call(_Call, _S) -> error.

log(ok, _L, _Sup) ->
    ok;
log({error, _} = Err, L, Sup) ->
    logger:notice("chappe_mrf_conf: ~s may hear supervisor ~s: ~0p", [
        L, Sup, Err
    ]).

%% What member Id takes along to another room, as join options: a
%% supervisor its whisper, {Call, Target} (Call the target's call,
%% {b2b, B2b} or {ep, Ep}, Target its id here) or none when its target
%% left or has no call; any other member nothing.
-spec carried(binary(), #state{}) -> map().
carried(Id, #state{whispers = W, members = M}) ->
    case W of
        #{Id := none} -> #{whisper => none};
        #{Id := T} -> #{whisper => call_of(T, M)};
        #{} -> #{}
    end.

call_of(T, M) ->
    case M of
        #{T := #{b2b := B2b}} -> {{b2b, B2b}, T};
        #{T := #{ep := Ep}} -> {{ep, Ep}, T};
        #{} -> none
    end.

%% Member Id left: the whispers it was the supervisor or the target of
%% end, each told to the receivers; a supervisor left without its target
%% stays unheard.
-spec gone(binary(), #state{}) -> #state{}.
gone(_Id, #state{whispers = W} = S) when map_size(W) =:= 0 ->
    S;
gone(Id, #state{whispers = W} = S) ->
    Ended = [
        {whisper_ended, Sup, T}
     || Sup := T <- W, T =/= none, Sup =:= Id orelse T =:= Id
    ],
    W1 = #{Sup => target(T, Id) || Sup := T <- W, Sup =/= Id},
    lists:foldl(
        fun chappe_mrf_conf_backend:emit/2, S#state{whispers = W1}, Ended
    ).

target(Id, Id) -> none;
target(T, _Id) -> T.
