%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Small helpers shared by the chappe_mrf modules.
-module(chappe_mrf_lib).

-export([new_id/0, to_bin/1, destroy_dialog/1, destroy_later/1, done/1]).
-export([set_dialog_owner/2]).
-export([later/1, with_name/2, api_ok/1, playback_result/1, play_result/2]).
-export([play/3, play_list/3]).

%% A random id, hex: correlation ids, member ids, loopback tokens.
-spec new_id() -> binary().
new_id() ->
    binary:encode_hex(crypto:strong_rand_bytes(10), lowercase).

-spec to_bin(binary() | atom() | integer() | iodata()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(L) -> iolist_to_binary(L).

%% Tear a dialog down; one already gone is fine.
-spec destroy_dialog(chappe_sip_dialog:dialog()) -> ok.
destroy_dialog(D) ->
    try chappe_sip_dialog:destroy(D) of
        _ -> ok
    catch
        exit:_ -> ok
    end.

%% Give a dialog to Owner; one already gone is fine.
-spec set_dialog_owner(chappe_sip_dialog:dialog(), pid()) -> ok.
set_dialog_owner(D, Owner) ->
    try chappe_sip_dialog:set_owner(D, Owner) of
        _ -> ok
    catch
        exit:_ -> ok
    end.

%% destroy_dialog/1 as a job (later/1), for a caller that must not
%% wait: the BYE may wait for a transaction under way, then Timer F.
-spec destroy_later(chappe_sip_dialog:dialog()) -> ok.
destroy_later(D) ->
    later(fun() -> destroy_dialog(D) end).

%% Fun as a job of the app's pool (chappe_mrf_sup), for a caller that
%% must not wait on a peer: a BYE, an rtpengine delete, the hangup of an
%% endpoint. A job is not restarted; it ends on its own, as what it waits
%% on has its own timeouts (a transaction's, the rtpengine client's
%% tries, a call's).
-spec later(fun(() -> term())) -> ok.
later(Fun) ->
    case chappe_mrf_sup:start_job(Fun) of
        {ok, _} ->
            ok;
        {error, _} ->
            %% the pool is gone (the app is stopping): the cleanup still
            %% runs, on its own
            _ = spawn(Fun),
            ok
    end.

%% The mixer join options JoinOpts with the name a join asked for (Opts'
%% name), as the mixer's SDES name of the leg.
-spec with_name(map(), map()) -> map().
with_name(#{name := N}, JoinOpts) -> JoinOpts#{name => to_bin(N)};
with_name(_Opts, JoinOpts) -> JoinOpts.

%% {ok, _} -> ok, anything else as is.
-spec done(term()) -> term().
done({ok, _}) -> ok;
done(Other) -> Other.

%% A playback's completion event as play_info/3 returns it.
-spec playback_result(chappe_esl_event:event()) ->
    {ok, #{ms := non_neg_integer() | undefined, response := binary()}}
    | {error, not_found | playback_error}.
playback_result(Ev) ->
    case chappe_esl_event:header(<<"Application-Response">>, Ev) of
        <<"FILE NOT FOUND">> ->
            {error, not_found};
        <<"PLAYBACK ERROR">> ->
            {error, playback_error};
        Response ->
            {ok, #{
                ms => int(
                    chappe_esl_event:header(<<"variable_playback_ms">>, Ev)
                ),
                response => to_bin(Response)
            }}
    end.

%% chappe_mrf:play/3 on the endpoint's call: a list (play_list/3) or
%% one file.
-spec play(pid(), iodata() | [binary()], map()) ->
    ok | {ok, {stopped, binary()}} | {error, term()}.
play(C, [F | _] = Files, Opts) when is_binary(F) ->
    play_list(C, Files, Opts);
play(C, File, Opts) ->
    play_result(chappe_esl_call:playback(C, File, Opts), Opts).

%% chappe_mrf:play/3 on a list, on the endpoint's call: one file after the
%% other, stopping at the first error or key. Each file is given the
%% call's break count of before the list (chappe_esl_call:break_count/1),
%% so a stop_play while a file plays, or between two files, stops the
%% rest of the list: the call refuses them, and play/3 returns ok.
-spec play_list(pid(), [binary()], map()) ->
    ok | {ok, {stopped, binary()}} | {error, term()}.
play_list(C, Files, Opts) ->
    case chappe_esl_call:break_count(C) of
        N when is_integer(N) -> play_files(C, Files, Opts#{break_count => N});
        {error, _} = Err -> Err
    end.

play_files(_C, [], _Opts) ->
    ok;
play_files(C, [File | Rest], Opts) ->
    case play_result(chappe_esl_call:playback(C, File, Opts), Opts) of
        ok -> play_files(C, Rest, Opts);
        {error, stopped} -> ok;
        Done -> Done
    end.

%% A playback's reply as chappe_mrf:play/3 returns it: ok, or {ok,
%% {stopped, Key}} when it was given terminators and the caller's Key
%% stopped it (playback_terminator_used of its completion, which
%% FreeSWITCH builds as the application returns: a later playback cannot
%% have changed it).
-spec play_result({ok, chappe_esl_event:event()} | {error, term()}, map()) ->
    ok | {ok, {stopped, binary()}} | {error, term()}.
play_result({ok, Ev}, Opts) ->
    Key = chappe_esl_event:header(<<"variable_playback_terminator_used">>, Ev),
    case {playback_result(Ev), Opts, Key} of
        {{ok, _}, #{terminators := _}, <<_, _/binary>>} -> {ok, {stopped, Key}};
        {{ok, _}, _, _} -> ok;
        {Err, _, _} -> Err
    end;
play_result(Err, _Opts) ->
    Err.

int(undefined) ->
    undefined;
int(Bin) ->
    try
        binary_to_integer(Bin)
    catch
        error:badarg -> undefined
    end.

%% An api reply: its -ERR text is an error.
-spec api_ok(term()) -> ok | {error, term()}.
api_ok({ok, <<"-ERR", _/binary>> = Err}) -> {error, Err};
api_ok({ok, _}) -> ok;
api_ok(Other) -> Other.
