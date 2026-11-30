%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Music on hold of an endpoint (chappe_mrf:hold/2).
%%
%% rtpengine plays a file to the endpoint's caller, looped, on the
%% anchored call that carries the endpoint's leg
%% (chappe_sip_b2b:music_to_peer/2), and blocks what FreeSWITCH sends
%% meanwhile; FreeSWITCH is told nothing. The endpoint process keeps
%% whether it is held and asks request/3 what each request does to the
%% hold: a command that plays or records ends it first, and so does a
%% stop_play, which is then the whole stop unless its scope is all (the
%% queued applications go too). The owner hears how a hold
%% ended other than by unhold: {unheld, {exec, App}}, {unheld, stopped},
%% or {unheld, {error, Reason}} when rtpengine failed the music's stop
%% (the endpoint tells {unheld, hangup} itself).
-module(chappe_mrf_hold).

-export([music/1, request/3]).

-export_type([req/0, ctx/0]).

%% What the endpoint is asked ({held, Req}): a hold of a file, its end,
%% the call to run App on (a command that plays or records), the call to
%% stop the media on (stop_play/1,2 with its scope).
-type req() ::
    {hold, binary()} | unhold | {exec, binary()} | {stop, current | all}.
%% The endpoint's call, its leg in a call (or none, or an error once it
%% is gone) and how to tell its owner.
-type ctx() :: #{
    call := chappe_esl_call:call(),
    leg := {ok, chappe_sip_dialog:dialog()} | none | {error, term()},
    notify := fun((term()) -> ok)
}.

%% The music hold/2 plays: Opts' music, else the application's
%% hold_music; {error, no_music} without either.
-spec music(map()) -> {ok, binary()} | {error, term()}.
music(#{music := File}) when is_binary(File), File =/= <<>> ->
    {ok, File};
music(#{music := _}) ->
    {error, {bad_option, music}};
music(#{}) ->
    case application:get_env(chappe_mrf, hold_music) of
        {ok, File} when is_binary(File), File =/= <<>> -> {ok, File};
        {ok, _} -> {error, {bad_option, hold_music}};
        undefined -> {error, no_music}
    end.

%% What Req does to the hold of an endpoint (Held: whether one runs):
%% the reply, and whether the endpoint is held after it.
-spec request(req(), boolean(), ctx()) -> {term(), boolean()}.
request({hold, _File}, true, _Ctx) ->
    {{error, already_held}, true};
request({hold, File}, false, Ctx) ->
    case play(File, Ctx) of
        ok -> {ok, true};
        Err -> {Err, false}
    end;
request(unhold, false, _Ctx) ->
    {{error, not_held}, false};
request(unhold, true, Ctx) ->
    {play(stop, Ctx), false};
request({exec, App}, Held, #{call := Call} = Ctx) ->
    {{ok, Call}, ended({exec, App}, Held, Ctx)};
request({stop, _Scope}, false, #{call := Call}) ->
    {{ok, Call}, false};
request({stop, current}, true, Ctx) ->
    {held, ended(stopped, true, Ctx)};
request({stop, all}, true, #{call := Call} = Ctx) ->
    {{ok, Call}, ended(stopped, true, Ctx)}.

%% A hold ends other than by unhold: the music stops, and the owner
%% hears why.
ended(_Why, false, _Ctx) ->
    false;
ended(Why, true, #{notify := Notify} = Ctx) ->
    _ =
        case play(stop, Ctx) of
            ok -> Notify({unheld, Why});
            {error, _} = Err -> Notify({unheld, Err})
        end,
    false.

%% the call that carries the endpoint's leg plays What to the party
%% facing it: the caller
play(What, #{leg := {ok, D}}) -> chappe_sip_b2b:music_to_peer(D, What);
play(_What, #{leg := none}) -> {error, no_call};
play(_What, #{leg := {error, _} = Err}) -> Err.
