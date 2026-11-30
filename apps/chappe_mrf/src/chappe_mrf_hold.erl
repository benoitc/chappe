%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Music on hold of an endpoint (chappe_mrf:hold/2, unhold/1 and the
%% hold side of stop_play/1,2).
%%
%% rtpengine plays a file to the endpoint's caller, looped, on the
%% anchored call that carries the endpoint's leg
%% (chappe_sip_b2b:music_to_peer/2), and blocks what FreeSWITCH sends
%% meanwhile; FreeSWITCH is told nothing. The endpoint process keeps
%% whether it is held and asks request/3 what each request does to the
%% hold. An application that puts media on the channel ends the hold
%% first (media_app/1), and so does a stop_play, which is then the whole
%% stop unless its scope is all (the queued applications go too); a
%% hangup ends it with no stop, as the music goes with the call; any
%% other application leaves it alone. The owner hears how a hold ended
%% other than by unhold: {unheld, {exec, App}}, {unheld, stopped},
%% {unheld, hangup}, or what the call says ended its music: {unheld,
%% moved | conference | replaced}.
%%
%% The hold is rtpengine's: a stop rtpengine fails keeps the endpoint
%% held and is the request's error, so unhold/1 may be tried again; a
%% play that got no answer in time ({error, timeout}) counts as held, as
%% the call may still start it, and unhold/1 stops it then.
-module(chappe_mrf_hold).

-export([hold/2, stop_play/2, music/1, request/3, media_app/1]).

-export_type([req/0, ctx/0]).

%% What the endpoint is asked ({held, Req}): a hold of a file, its end,
%% the call to run App on, the call to stop the media on (stop_play/1,2
%% with its scope).
-type req() ::
    {hold, binary()} | unhold | {exec, binary()} | {stop, current | all}.
%% The endpoint's call, its leg in a call (or none, or an error once it
%% is gone) and how to tell its owner.
-type ctx() :: #{
    call := chappe_esl_call:call(),
    leg := {ok, chappe_sip_dialog:dialog()} | none | {error, term()},
    notify := fun((term()) -> ok)
}.

%% The applications that put media on the channel: the caller would hear
%% them under the music, so each ends a hold.
-define(MEDIA_APPS, [
    <<"playback">>,
    <<"endless_playback">>,
    <<"play_and_get_digits">>,
    <<"read">>,
    <<"record">>,
    <<"say">>,
    <<"phrase">>,
    <<"speak">>,
    <<"gentones">>,
    <<"echo">>,
    <<"delay_echo">>,
    <<"conference">>,
    <<"bridge">>,
    <<"ivr">>
]).

%% chappe_mrf:hold/2: the music Opts give, played to the endpoint's
%% caller.
-spec hold(pid(), map()) -> ok | {error, term()}.
hold(Ep, Opts) when is_map(Opts) ->
    case music(Opts) of
        {ok, File} -> chappe_mrf_endpoint:hold(Ep, File);
        {error, _} = Err -> Err
    end;
hold(_Ep, _Opts) ->
    {error, badarg}.

%% chappe_mrf:stop_play/2: uuid_break on the channel, or during a hold
%% an unhold, with the queued applications broken too for all.
-spec stop_play(pid(), current | all) -> ok | {error, term()}.
stop_play(Ep, Scope) when Scope =:= current; Scope =:= all ->
    case chappe_mrf_endpoint:stop_call(Ep, Scope) of
        {ok, Call} -> chappe_esl_call:break(Call, Scope);
        held -> ok;
        {error, _} = Err -> Err
    end;
stop_play(_Ep, _Scope) ->
    {error, {bad_option, scope}}.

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

%% What App does to a hold: media (it ends the hold first), hangup (the
%% hold ends with the call) or none.
-spec media_app(binary()) -> media | hangup | none.
media_app(<<"hangup">>) ->
    hangup;
media_app(App) ->
    case lists:member(App, ?MEDIA_APPS) of
        true -> media;
        false -> none
    end.

%% What Req does to the hold of an endpoint (Held: whether one runs):
%% the reply, and whether the endpoint is held after it.
-spec request(req(), boolean(), ctx()) -> {term(), boolean()}.
request({hold, _File}, true, _Ctx) ->
    {{error, already_held}, true};
request({hold, File}, false, Ctx) ->
    case play(File, Ctx) of
        ok -> {ok, true};
        {error, timeout} = Late -> {Late, true};
        Err -> {Err, false}
    end;
request(unhold, false, _Ctx) ->
    {{error, not_held}, false};
request(unhold, true, Ctx) ->
    case play(stop, Ctx) of
        ok -> {ok, false};
        Err -> {Err, true}
    end;
request({exec, _App}, false, #{call := Call}) ->
    {{ok, Call}, false};
request({exec, App}, true, Ctx) ->
    exec(media_app(App), App, Ctx);
request({stop, _Scope}, false, #{call := Call}) ->
    {{ok, Call}, false};
request({stop, Scope}, true, #{call := Call} = Ctx) ->
    case ended(stopped, Ctx) of
        ok when Scope =:= current -> {held, false};
        ok -> {{ok, Call}, false};
        Err -> {Err, true}
    end.

%% App sent while held
exec(none, _App, #{call := Call}) ->
    {{ok, Call}, true};
exec(hangup, _App, #{call := Call, notify := Notify}) ->
    ok = Notify({unheld, hangup}),
    {{ok, Call}, false};
exec(media, App, #{call := Call} = Ctx) ->
    case ended({exec, App}, Ctx) of
        ok -> {{ok, Call}, false};
        Err -> {Err, true}
    end.

%% A hold ends other than by unhold: the music stops, and the owner
%% hears why; a stop rtpengine fails is the error, the hold kept.
ended(Why, #{notify := Notify} = Ctx) ->
    case play(stop, Ctx) of
        ok -> Notify({unheld, Why});
        Err -> Err
    end.

%% the call that carries the endpoint's leg plays What to the party
%% facing it: the caller
play(What, #{leg := {ok, D}}) -> chappe_sip_b2b:music_to_peer(D, What);
play(_What, #{leg := none}) -> {error, no_call};
play(_What, #{leg := {error, _} = Err}) -> Err.
