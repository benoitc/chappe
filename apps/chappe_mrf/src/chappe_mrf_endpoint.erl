%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Backend-agnostic endpoint facade for chappe_mrf.
%%
%% An endpoint is one media channel under chappe_mrf's control, backed by
%% either chappe_mrf_ep_native (chappe_audio_ep behind a loopback SIP
%% dialog, default when no FreeSWITCH ESL nodes are configured) or
%% chappe_mrf_ep_fs (a FreeSWITCH channel over an outbound event socket).
%%
%% Both backends deliver {chappe_mrf, Ep, Event} to their owner and
%% {chappe_mrf_endpoint, Ep, Event} to watchers, and keep chappe_mrf_hold
%% state for music on hold played by rtpengine.
-module(chappe_mrf_endpoint).

-export([start/1, start_link/1, backend/1]).
-export([attach/3, await/2, call/1, target/1, info/1, watch/2, set_dialog/2]).
-export([bridged/2, mark_call/2]).
-export([handed/1, destroy/1, check_events/1, set_owner/2]).
-export([track_recording/4]).
-export([
    hold/2,
    unhold/1,
    exec_call/2,
    exec_target/2,
    exec_fs/2,
    stop_call/2,
    stop_target/2,
    stop_play/2
]).

-export_type([endpoint/0, event_spec/0, target/0]).

-type endpoint() :: pid().
-type target() :: {fs, chappe_esl_call:call()} | {native, endpoint()}.
%% What an owner may ask to hear (events => [...] at start).
-type event_spec() ::
    playback_start | playback_stop | {custom, binary()} | {channel, binary()}.

%% Start a supervised endpoint under chappe_mrf_ep_sup.
%% Args with backend => native start chappe_mrf_ep_native; otherwise
%% chappe_mrf_ep_fs.
-spec start(map()) -> {ok, endpoint()} | {error, term()}.
start(Args) ->
    chappe_mrf_sup:start_endpoint(maps:merge(#{owner => self()}, Args)).

-spec start_link(map()) -> gen_statem:start_ret().
start_link(#{backend := native} = Args) ->
    chappe_mrf_ep_native:start_link(Args);
start_link(Args) ->
    chappe_mrf_ep_fs:start_link(Args).

%% Choose the endpoint backend for Opts: explicit backend => native | fs,
%% else `fs' when FreeSWITCH routing options (targets, node, select) are
%% given, else the `endpoint_backend' app env, else `fs' when chappe_esl
%% has configured nodes and `native' otherwise.
-spec backend(map()) -> {ok, native | fs} | {error, term()}.
backend(#{backend := native}) ->
    {ok, native};
backend(#{backend := fs}) ->
    {ok, fs};
backend(#{backend := _}) ->
    {error, {bad_option, backend}};
backend(Opts) when
    is_map_key(targets, Opts);
    is_map_key(node, Opts);
    is_map_key(select, Opts)
->
    {ok, fs};
backend(_Opts) ->
    case application:get_env(chappe_mrf, endpoint_backend) of
        {ok, native} ->
            {ok, native};
        {ok, fs} ->
            {ok, fs};
        {ok, _} ->
            {error, {bad_setting, endpoint_backend}};
        undefined ->
            case has_esl_nodes() of
                true -> {ok, fs};
                false -> {ok, native}
            end
    end.

has_esl_nodes() ->
    try
        chappe_esl:nodes() =/= []
    catch
        _:_ -> false
    end.

%% The outbound socket of a FreeSWITCH endpoint connected.
-spec attach(endpoint(), pid(), chappe_esl_event:event()) ->
    ok | {error, term()}.
attach(Ep, Conn, Channel) ->
    safe(Ep, {attach, Conn, Channel}, 10000).

%% Wait until the channel is connected and ready: {ok, Uuid}.
-spec await(endpoint(), timeout()) -> {ok, binary()} | {error, term()}.
await(Ep, Timeout) ->
    case safe(Ep, await, Timeout) of
        {error, {timeout, _}} -> {error, timeout};
        Other -> Other
    end.

%% The chappe_esl_call driving a FreeSWITCH endpoint, or {error, unsupported}
%% on a native endpoint.
-spec call(endpoint()) -> {ok, chappe_esl_call:call()} | {error, term()}.
call(Ep) ->
    safe(Ep, call, 5000).

%% The backend-tagged handle for executing endpoint commands.
-spec target(endpoint()) -> {ok, target()} | {error, term()}.
target(Ep) ->
    safe(Ep, target, 5000).

-spec info(endpoint()) -> map() | {error, term()}.
info(Ep) ->
    safe(Ep, info, 5000).

%% Track a FreeSWITCH session recording for adoption into chappe_audio_store.
-spec track_recording(endpoint(), binary(), binary(), map()) ->
    ok | {error, term()}.
track_recording(Ep, Path, Ref, Meta) ->
    safe(Ep, {recording, {track, Path, Ref, Meta}}, 5000).

%% Pid gets {chappe_mrf_endpoint, Ep, Event} from now on.
-spec watch(endpoint(), pid()) -> ok | {error, term()}.
watch(Ep, Pid) ->
    safe(Ep, {watch, Pid}, 5000).

%% Hand the endpoint to another owner.
-spec set_owner(endpoint(), pid()) -> ok | {error, term()}.
set_owner(Ep, Owner) when is_pid(Owner) ->
    safe(Ep, {set_owner, Owner}, 5000).

%% The INVITE dialog of an endpoint made by create_endpoint.
-spec set_dialog(endpoint(), chappe_sip_dialog:dialog()) ->
    ok | {error, term()}.
set_dialog(Ep, Dialog) ->
    safe(Ep, {set_dialog, Dialog}, 5000).

%% The channel is Dialog, a leg of the call that made it (connect_caller/3).
-spec bridged(endpoint(), chappe_sip_dialog:dialog()) -> ok | {error, term()}.
bridged(Ep, Dialog) ->
    safe(Ep, {bridged, Dialog}, 5000).

%% Mark the call leg carrying this endpoint as a conference or plain party.
-spec mark_call(endpoint(), boolean()) -> ok | {error, term()}.
mark_call(Ep, Is) ->
    case safe(Ep, call_leg, 5000) of
        {ok, D} -> chappe_sip_b2b:set_conference(D, Is);
        none -> ok;
        {error, _} = Err -> Err
    end.

%% Play File to the endpoint's caller via rtpengine until unhold/1.
-spec hold(endpoint(), binary()) -> ok | {error, term()}.
hold(Ep, File) ->
    held(Ep, {hold, File}).

%% Stop the music of hold/2.
-spec unhold(endpoint()) -> ok | {error, term()}.
unhold(Ep) ->
    held(Ep, unhold).

%% The chappe_esl_call to run App on, ending a hold first (FS endpoints).
-spec exec_call(endpoint(), binary()) ->
    {ok, chappe_esl_call:call()} | {error, term()}.
exec_call(Ep, App) ->
    case exec_fs(Ep, App) of
        {ok, Call} -> {ok, Call};
        {error, _} = Err -> Err
    end.

%% Backend-tagged target to run App on, ending a hold first.
-spec exec_target(endpoint(), binary()) -> {ok, target()} | {error, term()}.
exec_target(Ep, App) ->
    held(Ep, {exec, App}).

%% FS-only exec target: returns {error, unsupported} on native without
%% disturbing any active hold.
-spec exec_fs(endpoint(), binary()) ->
    {ok, chappe_esl_call:call()} | {error, term()}.
exec_fs(Ep, App) ->
    case held(Ep, {fs_exec, App}) of
        {ok, {fs, Call}} -> {ok, Call};
        {error, _} = Err -> Err
    end.

%% FS-compatible stop_call/2 wrapper.
-spec stop_call(endpoint(), current | all) ->
    {ok, chappe_esl_call:call()} | held | {error, term()}.
stop_call(Ep, Scope) ->
    case stop_target(Ep, Scope) of
        {ok, {fs, Call}} -> {ok, Call};
        {ok, {native, _}} -> {error, unsupported};
        Other -> Other
    end.

%% Backend-tagged stop target for stop_play/1,2, ending a hold first.
-spec stop_target(endpoint(), current | all) ->
    {ok, target()} | held | {error, term()}.
stop_target(Ep, Scope) ->
    held(Ep, {stop, Scope}).

%% Stop active playback/recording (or end hold) across both backends.
-spec stop_play(endpoint(), current | all) -> ok | {error, term()}.
stop_play(Ep, Scope) ->
    case stop_target(Ep, Scope) of
        {ok, {fs, Call}} ->
            chappe_esl_call:break(Call, Scope);
        {ok, {native, NativeEp}} ->
            chappe_mrf_ep_native:media(NativeEp, {stop_media, Scope});
        held ->
            ok;
        {error, _} = Err ->
            Err
    end.

held(Ep, Req) ->
    case safe(Ep, {held, Req}, 15000) of
        {error, {timeout, _}} -> {error, timeout};
        Other -> Other
    end.

%% The dialog was handed to a call (bridge/2).
-spec handed(endpoint()) -> {ok, chappe_sip_dialog:dialog()} | {error, term()}.
handed(Ep) ->
    safe(Ep, handed, 5000).

%% Hang the channel up and stop.
-spec destroy(endpoint()) -> ok.
destroy(Ep) ->
    _ = safe(Ep, destroy, 15000),
    ok.

%% Checked in the caller's process: {error, {bad_option, events}}.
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
valid_event({custom, S}) -> event_word(S);
valid_event({channel, <<"CUSTOM">>}) -> false;
valid_event({channel, N}) -> event_word(N);
valid_event(_) -> false.

%% Event-name word check (ASCII letters, digits, _, :, -), matching
%% chappe_esl_call:event_word/1 without requiring chappe_esl to be loaded.
event_word(B) when is_binary(B), byte_size(B) > 0 ->
    lists:all(fun word_char/1, binary_to_list(B));
event_word(_) ->
    false.

word_char(C) when C >= $A, C =< $Z -> true;
word_char(C) when C >= $a, C =< $z -> true;
word_char(C) when C >= $0, C =< $9 -> true;
word_char($_) -> true;
word_char($:) -> true;
word_char($-) -> true;
word_char(_) -> false.

safe(Ep, Req, Timeout) ->
    try
        gen_statem:call(Ep, Req, Timeout)
    catch
        exit:{timeout, _} -> {error, {timeout, Req}};
        exit:_ -> {error, gone}
    end.
