%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Native media endpoint process (chappe_mrf_endpoint backend `native').
%%
%% Terminates a loopback SIP INVITE (`mrf-ep-Token') against a
%% chappe_audio_ep worker, so connect_caller/3, create_endpoint/1,
%% bridge/2,3, hold/2, and native conference joins share the same
%% anchored B2BUA and dialog model as FreeSWITCH endpoints with no
%% FreeSWITCH dependency.
-module(chappe_mrf_ep_native).
-behaviour(gen_statem).

-export([start_link/1, loop_invite/4, media/2, ctl/2, tts_fun/1]).
-export([callback_mode/0, init/1, waiting/3, ready/3, gone/3, terminate/3]).

-define(LINGER, 30000).

-record(state, {
    id :: binary(),
    token :: binary(),
    call_ref :: binary() | undefined,
    owner :: pid(),
    owner_mon :: reference(),
    rate = 8000 :: 8000 | 16000 | 48000,
    net :: #{
        ip := inet:ip_address(),
        advertise := inet:ip_address(),
        ports := {inet:port_number(), inet:port_number()} | undefined
    },
    linger = ?LINGER :: timeout(),
    audio :: pid() | undefined,
    audio_mon :: reference() | undefined,
    uas_dialog :: chappe_sip_dialog:dialog() | undefined,
    dialog :: chappe_sip_dialog:dialog() | undefined,
    handed = false :: boolean(),
    leg :: chappe_sip_dialog:dialog() | undefined,
    watchers = #{} :: #{pid() => reference()},
    waiters = #{} :: #{pid() => reference()},
    events = [] :: [chappe_mrf_endpoint:event_spec()],
    held = false :: boolean(),
    play_label = <<>> :: binary(),
    play_ref :: reference() | undefined,
    session_rec :: {binary(), boolean()} | undefined,
    tts :: fun((binary(), map()) -> term()) | undefined,
    dsp = #{} :: map()
}).
-type state() :: #state{}.

-spec start_link(map()) -> gen_statem:start_ret().
start_link(Args) ->
    gen_statem:start_link(?MODULE, Args, []).

%% Handle a loopback INVITE arriving at chappe_mrf's INVITE middleware.
-spec loop_invite(pid(), binary(), chappe_sip_req:req(), chappe_sip_res:res()) ->
    ok.
loop_invite(Ep, Token, Req, Res) ->
    Offer = chappe_sip_req:body(Req),
    case safe(Ep, {loop_offer, Token, Offer}, 10000) of
        {ok, Answer} ->
            case
                chappe_sip:create_uas(Req, Res, #{
                    local_sdp => Answer,
                    owner => Ep,
                    handled_events => [modify, update]
                })
            of
                {ok, D} -> gen_statem:cast(Ep, {loop_dialog, Token, D});
                {error, _} -> gen_statem:cast(Ep, {loop_failed, Token})
            end,
            ok;
        {error, _} ->
            _ = chappe_sip_res:send(Res, 488),
            ok
    end.

%% ---- internal media and control calls ----

-spec media(pid(), term()) -> term().
media(Ep, Cmd) ->
    safe(Ep, {media, Cmd}, 5000).

-spec ctl(pid(), term()) -> term().
ctl(Ep, Cmd) ->
    safe(Ep, {ctl, Cmd}, 5000).

-spec tts_fun(pid()) -> fun((binary(), map()) -> term()) | undefined.
tts_fun(Ep) ->
    case safe(Ep, tts_fun, 5000) of
        Fun when is_function(Fun, 2) -> Fun;
        _ -> undefined
    end.

safe(Ep, Req, Timeout) ->
    try
        gen_statem:call(Ep, Req, Timeout)
    catch
        exit:{timeout, _} -> {error, {timeout, Req}};
        exit:_ -> {error, gone}
    end.

%% ---- gen_statem ----

callback_mode() -> state_functions.

-spec init(map()) -> {ok, waiting, state()} | {stop, term()}.
init(#{id := Id, owner := Owner} = Args) ->
    Token = maps:get(token, Args, Id),
    case chappe_mrf_registry:put({ep_loop, Token}, self()) of
        ok ->
            {ok, waiting, #state{
                id = Id,
                token = Token,
                owner = Owner,
                owner_mon = monitor(process, Owner),
                rate = maps:get(rate, Args, 8000),
                net = chappe_mrf_ep_native_sdp:endpoint_net(Args),
                linger = maps:get(linger, Args, ?LINGER),
                events = maps:get(events, Args, []),
                call_ref = maps:get(call_ref, Args, undefined),
                tts = maps:get(tts, Args, undefined)
            }};
        {error, exists} ->
            {stop, {already_registered, Token}}
    end.

waiting(
    {call, From},
    {loop_offer, Token, Offer},
    #state{
        token = Token,
        rate = Rate,
        net = #{ip := Ip, advertise := Adv, ports := Ports}
    } = Data
) ->
    case chappe_mrf_ep_native_sdp:open_audio(Offer, Rate, Ip, Adv, Ports) of
        {ok, Audio, Answer} ->
            ok = chappe_mrf_registry:delete({ep_loop, Token}),
            Mon = monitor(process, Audio),
            Data1 = Data#state{audio = Audio, audio_mon = Mon},
            {next_state, ready, Data1, [{reply, From, {ok, Answer}}]};
        {error, _} = Err ->
            {keep_state_and_data, [{reply, From, Err}]}
    end;
waiting({call, _From}, await, _Data) ->
    postpone();
waiting({call, _From}, target, _Data) ->
    postpone();
waiting({call, _From}, {held, _}, _Data) ->
    postpone();
waiting(cast, {loop_failed, Token}, #state{token = Token} = Data) ->
    hungup(<<"CALL_REJECTED">>, Data);
waiting(EventType, Msg, Data) ->
    common(EventType, Msg, waiting, Data).

ready({call, From}, await, #state{id = Id}) ->
    {keep_state_and_data, [{reply, From, {ok, Id}}]};
ready({call, From}, target, _Data) ->
    {keep_state_and_data, [{reply, From, {ok, {native, self()}}}]};
ready({call, From}, {held, {fs_exec, _}}, _Data) ->
    reply_err(From, unsupported);
ready({call, From}, {held, Req}, #state{held = Held} = Data) ->
    Ctx = #{
        target => {native, self()},
        leg => call_leg(ready, Data),
        notify => fun(Ev) -> notify(Data, Ev) end
    },
    {Reply, Held1} = chappe_mrf_hold:request(Req, Held, Ctx),
    {keep_state, Data#state{held = Held1}, [{reply, From, Reply}]};
ready({call, From}, {media, Cmd}, Data) ->
    {Reply, Data1} = handle_media(Cmd, Data),
    {keep_state, Data1, [{reply, From, Reply}]};
ready({call, From}, {ctl, Cmd}, Data) ->
    {Reply, Data1} = dispatch_ctl(Cmd, Data),
    {keep_state, Data1, [{reply, From, Reply}]};
ready(cast, {loop_dialog, Token, D}, #state{token = Token} = Data) ->
    {keep_state, Data#state{uas_dialog = D}};
ready(cast, {loop_failed, Token}, #state{token = Token} = Data) ->
    hungup(<<"CALL_REJECTED">>, Data);
ready(info, {chappe_audio_ep, Audio, Msg}, #state{audio = Audio} = Data) ->
    audio_msg(Msg, Data);
ready(info, {chappe_dsp, _W, Ev}, #state{audio = Audio, dsp = Dsp} = Data) ->
    Dsp1 = chappe_mrf_ep_native_dsp:on_event(
        Ev, Audio, Dsp, fun(E) -> notify(Data, E) end
    ),
    {keep_state, Data#state{dsp = Dsp1}};
ready(info, {chappe_sip_b2b, music_to_peer, {ended, Why}}, Data) ->
    _ = Data#state.held andalso notify(Data, {unheld, Why}),
    {keep_state, Data#state{held = false}};
ready(
    info,
    {chappe_sip_dialog, D, modify, Req, Res},
    #state{uas_dialog = D} = Data
) ->
    reoffer(modify, Req, Res, Data);
ready(
    info,
    {chappe_sip_dialog, D, update, Req, Res},
    #state{uas_dialog = D} = Data
) ->
    reoffer(update, Req, Res, Data);
ready(info, {chappe_sip_dialog, D, destroy, _}, #state{uas_dialog = D} = Data) ->
    hungup(<<"NORMAL_CLEARING">>, Data#state{uas_dialog = undefined});
ready(info, {'DOWN', Mon, process, _Pid, _Why}, #state{audio_mon = Mon} = Data) ->
    hungup(<<"MEDIA_GONE">>, Data#state{
        audio = undefined, audio_mon = undefined
    });
ready(EventType, Msg, Data) ->
    common(EventType, Msg, ready, Data).

gone({call, From}, await, _Data) ->
    reply_err(From, hangup);
gone({call, From}, target, _Data) ->
    reply_err(From, hangup);
gone({call, From}, {media, _}, _Data) ->
    reply_err(From, hangup);
gone({call, From}, {ctl, _}, _Data) ->
    reply_err(From, hangup);
gone({call, From}, {held, {fs_exec, _}}, _Data) ->
    reply_err(From, unsupported);
gone({call, From}, {held, _}, _Data) ->
    reply_err(From, hangup);
gone(state_timeout, linger, _Data) ->
    {stop, normal};
gone(EventType, Msg, Data) ->
    common(EventType, Msg, gone, Data).

%% ---- common across states ----

common({call, From}, info, State, Data) ->
    {keep_state_and_data, [{reply, From, info_map(State, Data)}]};
common({call, From}, tts_fun, _State, #state{tts = Tts}) ->
    {keep_state_and_data, [{reply, From, Tts}]};
common({call, From}, call, _State, _Data) ->
    reply_err(From, unsupported);
common({call, From}, {watch, Pid}, _State, #state{watchers = W} = Data) ->
    {keep_state, Data#state{watchers = add_mon(Pid, W)}, [{reply, From, ok}]};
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
        {undefined, _} -> reply_err(From, no_dialog);
        {_, true} -> reply_err(From, already_bridged);
        _ -> {keep_state, Data#state{handed = true}, [{reply, From, {ok, D}}]}
    end;
common({call, From}, destroy, _State, Data) ->
    Data1 = teardown(Data),
    {stop_and_reply, normal, [{reply, From, ok}], Data1};
common({call, From}, {attach, _, _}, _State, _Data) ->
    reply_err(From, unsupported);
common({call, From}, {recording, _}, _State, _Data) ->
    reply_err(From, unsupported);
common(info, {'DOWN', Mon, process, _, _}, _State, #state{owner_mon = Mon}) ->
    {stop, normal};
common(
    info,
    {'DOWN', Mon, process, Pid, _},
    _State,
    #state{watchers = W, waiters = Wait} = D
) ->
    {keep_state, D#state{
        watchers = drop_mon(Pid, Mon, W),
        waiters = drop_mon(Pid, Mon, Wait)
    }};
common(
    info, {chappe_sip_dialog, D, destroy, _}, _State, #state{dialog = D} = Data
) ->
    {keep_state, Data#state{dialog = undefined}};
common({call, From}, _Unknown, _State, _Data) ->
    reply_err(From, unknown_call);
common(_EventType, _Msg, _State, _Data) ->
    keep_state_and_data.

reoffer(Ev, Req, Res, Data) ->
    #{advertise := Adv} = Data#state.net,
    ok = chappe_mrf_ep_native_sdp:reoffer(
        Ev, Req, Res, Data#state.audio, #{
            rate => Data#state.rate, advertise => Adv
        }
    ),
    keep_state_and_data.

postpone() ->
    {keep_state_and_data, [postpone]}.

reply_err(From, Reason) ->
    {keep_state_and_data, [{reply, From, {error, Reason}}]}.

%% ---- media and control dispatch ----

handle_media({subscribe_waiter, Pid}, #state{waiters = W} = Data) ->
    {ok, Data#state{waiters = add_mon(Pid, W)}};
handle_media({unsubscribe_waiter, Pid}, #state{waiters = W} = Data) ->
    {ok, Data#state{waiters = demon_key(Pid, W)}};
handle_media({start_play, Source, Opts, Label}, #state{audio = Audio} = Data) ->
    started_play(chappe_audio_ep:play(Audio, Source, Opts), Label, Data);
handle_media({start_stream, Opts, Label}, #state{audio = Audio} = Data) ->
    started_play(chappe_audio_ep:stream_start(Audio, Opts), Label, Data);
handle_media({push_pcm, Ref, Chunk}, #state{audio = Audio} = Data) ->
    {chappe_audio_ep:push_pcm(Audio, Ref, Chunk), Data};
handle_media({end_stream, Ref}, #state{audio = Audio} = Data) ->
    {chappe_audio_ep:stream_end(Audio, Ref), Data};
handle_media(stop_playback, #state{audio = Audio} = Data) ->
    {chappe_audio_ep:stop_play(Audio), Data};
handle_media({stop_media, Scope}, #state{audio = Audio} = Data) ->
    _ = chappe_audio_ep:stop_play(Audio),
    tell_waiters(Data, {stopped, Scope}),
    {ok, Data};
handle_media({start_record, Opts}, #state{audio = Audio} = Data) ->
    {chappe_audio_ep:record_start(Audio, Opts), Data};
handle_media(stop_record, #state{audio = Audio} = Data) ->
    {chappe_audio_ep:record_stop(Audio), Data};
handle_media({record_session, Path, Opts}, Data) ->
    start_session_rec(Path, Opts, Data);
handle_media({record_session_stop, _Path}, #state{session_rec = undefined} = D) ->
    {{error, not_recording}, D};
handle_media({record_session_stop, _Path}, Data) ->
    finish_session_rec(Data).

started_play({ok, Ref}, Label, Data) ->
    emit_playback_start(Label, Data),
    {{ok, Ref}, Data#state{play_label = Label, play_ref = Ref}};
started_play({error, Reason}, _Label, Data) ->
    {{error, chappe_mrf_ep_native_sdp:map_play_error(Reason)}, Data}.

start_session_rec(
    Path, Opts, #state{audio = Audio, session_rec = undefined} = D
) ->
    case chappe_mrf_store:session_opts(Opts) of
        {ok, RecS} ->
            Ch =
                case maps:get(stereo, RecS, false) of
                    true -> stereo;
                    false -> mono
                end,
            RecOpts = #{
                call_ref => session_ref(Opts, D),
                channels => Ch,
                source => maps:get(source, Opts, native),
                parties => maps:get(parties, Opts, [])
            },
            case chappe_audio_ep:record_start(Audio, RecOpts) of
                {ok, _} ->
                    Wanted = chappe_mrf_store:wanted(Opts),
                    {ok, D#state{session_rec = {Path, Wanted}}};
                {error, _} = Err ->
                    {Err, D}
            end;
        {error, _} = Err ->
            {Err, D}
    end;
start_session_rec(_Path, _Opts, Data) ->
    {{error, already_recording}, Data}.

dispatch_ctl({dsp, Req}, #state{audio = Audio, rate = Rate, dsp = Dsp} = Data) ->
    {Reply, Dsp1} = chappe_mrf_ep_native_dsp:ctl(Req, Audio, Rate, Dsp),
    {Reply, Data#state{dsp = Dsp1}};
dispatch_ctl(Cmd, #state{audio = Audio} = Data) ->
    {handle_ctl(Cmd, Audio), Data}.

handle_ctl({send_dtmf, Digits}, Audio) ->
    chappe_audio_ep:send_dtmf(Audio, Digits);
handle_ctl({set_mute, Dir, Bool}, Audio) ->
    chappe_audio_ep:set_mute(Audio, Dir, Bool);
handle_ctl({set_echo, Bool}, Audio) ->
    chappe_audio_ep:set_echo(Audio, Bool);
handle_ctl({tap, Target}, Audio) ->
    chappe_audio_ep:tap(Audio, Target);
handle_ctl({untap, Pid}, Audio) ->
    chappe_audio_ep:untap(Audio, Pid);
handle_ctl({add_detector, Name, Det}, Audio) ->
    chappe_audio_ep:add_detector(Audio, Name, Det);
handle_ctl({remove_detector, Name}, Audio) ->
    chappe_audio_ep:remove_detector(Audio, Name).

%% ---- audio worker notifications ----

audio_msg({dtmf, Digit}, Data) ->
    notify(Data, {dtmf, Digit}),
    tell(Data, {dtmf, Digit}),
    tell_waiters(Data, {dtmf, Digit}),
    keep_state_and_data;
audio_msg({play_done, Ref, Reason}, Data) ->
    emit_playback_stop(Ref, Reason, Data),
    tell_waiters(Data, {play_done, Ref, Reason}),
    Data1 =
        case Data#state.play_ref of
            Ref -> Data#state{play_ref = undefined, play_label = <<>>};
            _ -> Data
        end,
    {keep_state, Data1};
audio_msg({record_done, Ref, Info}, Data) ->
    tell_waiters(Data, {record_done, Ref, Info}),
    keep_state_and_data;
audio_msg({detector, Name, Ev}, Data) ->
    notify(Data, {detector, Name, Ev}),
    keep_state_and_data;
audio_msg(_Other, _Data) ->
    keep_state_and_data.

%% ---- lifecycle ----

hungup(Cause, #state{linger = Linger} = Data) ->
    Data1 = stop_audio_and_rec(Data),
    _ = Data1#state.held andalso notify(Data1, {unheld, hangup}),
    notify(Data1, {hangup, Cause}),
    tell(Data1, hangup),
    tell_waiters(Data1, hangup),
    {next_state, gone, Data1#state{held = false}, [
        {state_timeout, Linger, linger}
    ]}.

teardown(Data) ->
    ok = chappe_mrf_registry:delete({ep_loop, Data#state.token}),
    Data1 = stop_audio_and_rec(Data),
    _ = destroy_if(Data1#state.uas_dialog),
    _ = not Data1#state.handed andalso destroy_if(Data1#state.dialog),
    Data1#state{uas_dialog = undefined, dialog = undefined}.

destroy_if(undefined) -> ok;
destroy_if(D) -> chappe_mrf_lib:destroy_later(D).

stop_audio_and_rec(#state{audio = undefined, dsp = Dsp} = Data) ->
    Dsp1 = chappe_mrf_ep_native_dsp:cleanup(undefined, Dsp),
    Data#state{dsp = Dsp1};
stop_audio_and_rec(#state{audio = Audio, audio_mon = Mon, dsp = Dsp} = Data) ->
    Dsp1 = chappe_mrf_ep_native_dsp:cleanup(Audio, Dsp),
    {_, Data1} = finish_session_rec(Data#state{dsp = Dsp1}),
    _ = Mon =/= undefined andalso demonitor(Mon, [flush]),
    _ = chappe_audio_ep:stop(Audio),
    Data1#state{audio = undefined, audio_mon = undefined}.

finish_session_rec(#state{session_rec = undefined} = Data) ->
    {ok, Data};
finish_session_rec(
    #state{audio = Audio, session_rec = {Path, Wanted}} = Data
) ->
    Data1 = Data#state{session_rec = undefined},
    case chappe_audio_ep:record_stop(Audio) of
        {ok, #{id := Id}} ->
            deliver_session_rec(Id, Path, Wanted, Data1),
            {ok, Data1};
        {error, _} = Err ->
            {Err, Data1}
    end.

deliver_session_rec(undefined, Path, _Wanted, Data) ->
    notify(Data, {record_failed, Path, no_recording});
deliver_session_rec(Id, _Path, true, Data) ->
    notify(Data, {recorded, Id});
deliver_session_rec(Id, Path, false, Data) when Path =/= <<>> ->
    case chappe_mrf_ep_native_ops:deliver_file(Id, Path, true) of
        ok -> ok;
        {error, Reason} -> notify(Data, {record_failed, Path, Reason})
    end;
deliver_session_rec(_Id, _Path, false, _Data) ->
    ok.

terminate(_Reason, gone, Data) ->
    ok = chappe_mrf_registry:delete({ep_loop, Data#state.token}),
    ok;
terminate(_Reason, _State, Data) ->
    _ = teardown(Data),
    tell(Data, hangup),
    tell_waiters(Data, hangup),
    ok.

%% ---- helpers ----

emit_playback_start(Label, #state{events = Events} = Data) ->
    _ =
        lists:member(playback_start, Events) andalso
            notify(Data, {playback_start, Label}),
    ok.

emit_playback_stop(Ref, Reason, #state{events = Events} = Data) ->
    Label = play_label(Ref, Data),
    _ =
        lists:member(playback_stop, Events) andalso
            notify(Data, {playback_stop, Label, play_status(Reason)}),
    ok.

play_label(Ref, #state{play_ref = Ref, play_label = Label}) -> Label;
play_label(_Ref, _Data) -> <<>>.

play_status(eof) -> <<"done">>;
play_status(_) -> <<"break">>.

notify(#state{owner = Owner}, Event) ->
    Owner ! {chappe_mrf, self(), Event},
    ok.

tell(#state{watchers = W}, Event) ->
    _ = [Pid ! {chappe_mrf_endpoint, self(), Event} || Pid <- maps:keys(W)],
    ok.

tell_waiters(#state{waiters = W}, Event) ->
    _ = [Pid ! {native_ep, self(), Event} || Pid <- maps:keys(W)],
    ok.

add_mon(Pid, Map) when is_map_key(Pid, Map) -> Map;
add_mon(Pid, Map) -> Map#{Pid => monitor(process, Pid)}.

drop_mon(Pid, Mon, Map) ->
    case Map of
        #{Pid := Mon} -> maps:remove(Pid, Map);
        _ -> Map
    end.

demon_key(Pid, Map) ->
    case maps:take(Pid, Map) of
        {Mon, Rest} ->
            demonitor(Mon, [flush]),
            Rest;
        error ->
            Map
    end.

call_leg(gone, _Data) ->
    {error, gone};
call_leg(_State, #state{leg = L}) when L =/= undefined -> {ok, L};
call_leg(_State, #state{dialog = D, handed = true}) when D =/= undefined ->
    {ok, D};
call_leg(_State, _Data) ->
    none.

session_ref(#{ref := Ref}, _Data) when is_binary(Ref) -> Ref;
session_ref(_Opts, #state{call_ref = Ref}) when is_binary(Ref) -> Ref;
session_ref(_Opts, #state{id = Id}) -> Id.

info_map(State, Data) ->
    Uuid =
        case State of
            waiting -> undefined;
            _ -> Data#state.id
        end,
    #{
        backend => native,
        state => State,
        id => Data#state.id,
        call_ref => Data#state.call_ref,
        node => undefined,
        uuid => Uuid,
        audio => Data#state.audio,
        rate => Data#state.rate,
        owner => Data#state.owner,
        dialog => Data#state.dialog,
        bridged => Data#state.handed
    }.
