%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Native SIP UAC dial-out for RFC 4579 REFER add on chappe_mix rooms.
%%
%% Dials Target directly with chappe_sip_uac, anchored through rtpengine
%% into the room's chappe_mix mixer, with no FreeSWITCH hop. Carries
%% Replaces (RFC 4579 5.10), the full Referred-By unchanged (RFC 3892 2.2),
%% and the focus Contact with isfocus (RFC 4579 5.5).
-module(chappe_mrf_conf_refer_uac).

-include("chappe_mrf_conf.hrl").
-include_lib("chappe_sip/include/chappe_sip.hrl").

-export([is_uac/1, dial_opts/1, check_add/2, start/4, event/3, fail/4]).

-define(DIAL_TIMEOUT, 30000).

%% Extract dial options from conference start/2 Opts.
-spec dial_opts(map()) -> map().
dial_opts(Opts) ->
    maps:from_list([
        {K, V}
     || {O, K} <- [
            {dial, dial},
            {dial_profile, profile},
            {dial_codecs, codecs},
            {dial_timeout, timeout},
            {dial_endpoint, endpoint},
            {dial_mode, mode},
            {dial_params, dial_params},
            {dial_from, from},
            {dial_proxy, proxy},
            {dial_route_set, route_set},
            {dial_auth, auth}
        ],
        {ok, V} <- [maps:find(O, Opts)]
    ]).

%% Whether a conference uses native SIP UAC dial-out rather than a
%% FreeSWITCH endpoint bridge.
-spec is_uac(#state{}) -> boolean().
is_uac(#state{mod = chappe_mrf_conf_native, dial = Dial}) ->
    case maps:get(mode, Dial, auto) of
        uac ->
            true;
        fs ->
            false;
        auto ->
            not (is_map_key(endpoint, Dial) orelse
                is_map_key(dial, Dial) orelse
                is_map_key(profile, Dial))
    end;
is_uac(_) ->
    false.

%% Validate Target and Replaces for native SIP UAC dial-out (no FreeSWITCH
%% dial-string escaping).
-spec check_add(binary(), map()) -> {ok, map()} | error.
check_add(Target, Info) ->
    case {valid_uri(Target), uac_replaces(Info)} of
        {true, {ok, Headers}} ->
            {ok, Headers#{
                action => add,
                target => Target,
                op_id => chappe_mrf_lib:new_id(),
                dial => Target
            }};
        _ ->
            error
    end.

%% Start a native SIP UAC dial-out for op Key to Target.
-spec start(binary(), term(), map(), #state{}) ->
    {ok | {error, term()}, #state{}}.
start(Target, Key, Cfg, #state{name = Name, room = MixRoom} = S) ->
    Id = chappe_mrf_lib:new_id(),
    CallId = <<"mrf-", Name/binary, "-", Id/binary>>,
    FromTag = <<"mix-", Id/binary>>,
    Native = maps:get(native, Cfg, #{rate => 8000, params => #{}}),
    Timeout = maps:get(timeout, Cfg, ?DIAL_TIMEOUT),
    case open_sessions(CallId, FromTag) of
        {ok, MS, RS} ->
            Conf = self(),
            MediaCfg = Native#{room => MixRoom},
            case
                chappe_mrf_sup:start_monitored_job(
                    fun() ->
                        run(
                            Conf, Key, Id, Target, Cfg, MediaCfg, Timeout, {
                                MS, RS
                            }
                        )
                    end,
                    #{owner => Conf, timeout_ms => Timeout + 10000}
                )
            of
                {ok, Pid, Mon} ->
                    T = erlang:start_timer(
                        Timeout, self(), {refer_dial, {uac, Id}}
                    ),
                    Entry = #{
                        key => Key,
                        timer => T,
                        helper => Pid,
                        helper_mon => Mon,
                        session => MS,
                        rtpe => RS,
                        target => Target
                    },
                    D1 = (S#state.dialing)#{
                        {uac, Id} => Entry,
                        {helper, Pid} => #{key => Key, uac_id => Id, mon => Mon}
                    },
                    {ok, S#state{dialing = D1}};
                {error, _} = Err ->
                    _ = chappe_sip_media:leave(MS),
                    _ = chappe_mrf_lib:later(fun() ->
                        chappe_sip_media:stop(RS)
                    end),
                    {Err, S}
            end;
        {error, _} = Err ->
            {Err, S}
    end.

open_sessions(CallId, FromTag) ->
    maybe
        {ok, MS} ?=
            chappe_sip_media:session(#{call_id => CallId}, #{
                capability => conference
            }),
        case
            chappe_sip_media:session(
                #{call_id => CallId, from_tag => FromTag},
                #{capability => anchor}
            )
        of
            {ok, RS} ->
                {ok, MS, RS};
            {error, _} = Err ->
                _ = chappe_sip_media:leave(MS),
                Err
        end
    end.

%% Handle helper progress and completion events in the conference process.
-spec event(term(), term(), #state{}) -> #state{}.
event(_Key, {started, Id, UacRef}, #state{dialing = D} = S) ->
    case D of
        #{{uac, Id} := E} ->
            S#state{dialing = D#{{uac, Id} := E#{uac => UacRef}}};
        #{} ->
            ok = chappe_mrf_lib:later(fun() ->
                chappe_sip_uac:abandon(UacRef)
            end),
            S
    end;
event(Key, {progress, Id, St}, #state{dialing = D} = S) ->
    case D of
        #{{uac, Id} := #{key := Key}} ->
            chappe_mrf_conf_refer:progress(Key, St, S);
        #{} ->
            S
    end;
event(Key, {answered, Id, Dialog}, #state{dialing = D} = S) ->
    case D of
        #{{uac, Id} := #{key := Key} = E} ->
            admit_member(Id, Key, Dialog, E, S);
        #{} ->
            ok = chappe_mrf_lib:destroy_later(Dialog),
            S
    end;
event(Key, {failed, Id, St}, #state{dialing = D} = S) ->
    case D of
        #{{uac, Id} := #{key := Key} = E} ->
            fail({uac, Id}, E, St, S);
        #{} ->
            S
    end;
event(_Key, _Other, S) ->
    S.

admit_member(
    Id,
    Key,
    Dialog,
    #{session := MS, rtpe := RS, target := Target} = E,
    #state{refer_ops = Ops} = S
) ->
    _ = cancel_timer(E),
    S1 = drop_uac(Id, E, S),
    Data = chappe_mrf_conf_refer_op:data(Key, Ops),
    Opts = (maps:with([referred], Data))#{
        name => Target, uri => Target, joining => dialed_out
    },
    Mb = chappe_mrf_conf_backend:member(Opts, Id, #{
        dialog => Dialog, session => MS, rtpe => RS
    }),
    S2 = chappe_mrf_conf_backend:joined(Id, Mb, S1),
    chappe_mrf_conf_refer:final(Key, 200, S2).

%% Tear down a failed, timed-out, or cancelled UAC dial-out.
-spec fail({uac, binary()}, map(), 200..699, #state{}) -> #state{}.
fail({uac, Id}, #{key := Key} = E, St, S) ->
    _ = cancel_timer(E),
    cleanup_entry(E),
    S1 = drop_uac(Id, E, S),
    chappe_mrf_conf_refer:final(Key, St, S1).

cleanup_entry(E) ->
    _ =
        maps:is_key(uac, E) andalso
            chappe_mrf_lib:later(fun() ->
                chappe_sip_uac:abandon(maps:get(uac, E))
            end),
    _ =
        case E of
            #{helper_mon := Mon} when is_reference(Mon) ->
                demonitor(Mon, [flush]);
            _ ->
                ok
        end,
    _ =
        case E of
            #{helper := Pid} when is_pid(Pid), Pid =/= self() ->
                _ = supervisor:terminate_child(chappe_mrf_job_sup, Pid),
                ok;
            _ ->
                ok
        end,
    _ =
        maps:is_key(session, E) andalso
            chappe_sip_media:leave(maps:get(session, E)),
    _ =
        maps:is_key(rtpe, E) andalso
            chappe_mrf_lib:later(fun() ->
                chappe_sip_media:stop(maps:get(rtpe, E))
            end),
    ok.

drop_uac(Id, E, #state{dialing = D} = S) ->
    D1 = maps:remove({uac, Id}, D),
    D2 =
        case E of
            #{helper := Pid} -> maps:remove({helper, Pid}, D1);
            #{} -> D1
        end,
    S#state{dialing = D2}.

cancel_timer(#{timer := T}) when is_reference(T) -> erlang:cancel_timer(T);
cancel_timer(_) -> ok.

%% ---- URI and header validation ----

uac_replaces(#{replaces := R}) when R =/= undefined ->
    V = chappe_sip_hdr:replaces_value(R),
    case valid_header(V) of
        true -> {ok, #{replaces => V}};
        false -> error
    end;
uac_replaces(_Info) ->
    {ok, #{}}.

valid_uri(Uri) when is_binary(Uri), byte_size(Uri) =< 512 ->
    no_ctl(Uri) andalso
        case chappe_sip_uri:parse(Uri) of
            {ok, #{scheme := S}} when S =:= sip; S =:= sips ->
                true;
            _ ->
                false
        end;
valid_uri(_) ->
    false.

valid_header(Val) when is_binary(Val), byte_size(Val) =< 1024 ->
    no_ctl(Val);
valid_header(_) ->
    false.

no_ctl(Bin) ->
    binary:match(Bin, [<<"\r">>, <<"\n">>, <<"\0">>]) =:= nomatch.

%% ---- helper process ----

run(Conf, Key, Id, Target, Cfg, MediaCfg, Timeout, {MS, RS}) ->
    ConfMon = monitor(process, Conf),
    Ctx = #{
        conf => Conf,
        mon => ConfMon,
        key => Key,
        id => Id,
        cfg => Cfg,
        media => MediaCfg,
        timeout => Timeout,
        ms => MS,
        rs => RS
    },
    case start_uac(Target, Ctx) of
        {ok, UacRef} ->
            report(Ctx, {started, Id, UacRef}),
            wait_uac(UacRef, Ctx);
        {error, _} ->
            report(Ctx, {failed, Id, 503})
    end,
    demonitor(ConfMon, [flush]),
    ok.

start_uac(
    Target,
    #{
        conf := Conf,
        id := Id,
        cfg := Cfg,
        media := #{room := MixRoom, rate := Rate} = MediaCfg,
        ms := MS,
        rs := RS
    }
) ->
    JoinOpts = #{
        rate => Rate,
        owner => Conf,
        persist => true,
        talk_events => true,
        talk_tag => Id,
        name => Target
    },
    OfferParams = side_params(offer, Cfg, MediaCfg),
    maybe
        {ok, MixOffer} ?= chappe_sip_media:conference(MS, MixRoom, JoinOpts),
        {ok, SipOffer} ?=
            chappe_sip_media:offer(RS, MixOffer, #{params => OfferParams}),
        chappe_sip_uac:start(Target, uac_opts(Conf, SipOffer, Cfg))
    end.

wait_uac(
    UacRef, #{conf := Conf, mon := ConfMon, id := Id, timeout := Timeout} = Ctx
) ->
    receive
        {chappe_sip_uac, UacRef, {provisional, Res}} ->
            St = chappe_sip_msg:status(Res),
            _ =
                (St =:= 180 orelse St =:= 183) andalso
                    report(Ctx, {progress, Id, St}),
            wait_uac(UacRef, Ctx);
        {chappe_sip_uac, UacRef, {ok, Dialog}} ->
            finish_answer(Dialog, Ctx);
        {chappe_sip_uac, UacRef, {error, Reason}} ->
            report(Ctx, {failed, Id, error_status(Reason)});
        {'DOWN', ConfMon, process, Conf, _} ->
            ok = chappe_sip_uac:abandon(UacRef);
        {chappe_sip_uac, UacRef, _Other} ->
            wait_uac(UacRef, Ctx)
    after Timeout + 5000 ->
        ok = chappe_sip_uac:abandon(UacRef),
        report(Ctx, {failed, Id, 408})
    end.

finish_answer(
    Dialog, #{id := Id, cfg := Cfg, media := MediaCfg, ms := MS, rs := RS} = Ctx
) ->
    RemoteSdp = chappe_sip_dialog:remote_sdp(Dialog),
    ToTag = chappe_sip_dialog:remote_tag(Dialog),
    AnswerParams = side_params(answer, Cfg, MediaCfg),
    Res =
        maybe
            {ok, MixAnswer} ?=
                chappe_sip_media:answer(RS, RemoteSdp, #{
                    to_tag => ToTag, params => AnswerParams
                }),
            chappe_sip_media:set_remote(MS, MixAnswer)
        end,
    case Res of
        ok ->
            report(Ctx, {answered, Id, Dialog});
        {error, _} ->
            ok = chappe_mrf_lib:destroy_dialog(Dialog),
            report(Ctx, {failed, Id, 503})
    end.

report(#{conf := Conf, key := Key}, Ev) ->
    Conf ! {refer, Key, {uac, Ev}},
    ok.

error_status(#chappe_sip_error{status = St}) -> St;
error_status(timeout) -> 408;
error_status(_) -> 503.

uac_opts(Conf, SipOffer, Cfg) ->
    Base = #{
        local_sdp => SipOffer,
        headers => dial_headers(Cfg),
        owner => Conf,
        notify => self()
    },
    Focus =
        case maps:get(entity, Cfg, undefined) of
            Entity when is_binary(Entity) ->
                #{
                    from => <<"<", Entity/binary, ">">>,
                    contact => Entity,
                    contact_params => chappe_sip_focus:contact_params()
                };
            _ ->
                #{}
        end,
    Extra = maps:with([from, proxy, route_set, auth], Cfg),
    maps:merge(maps:merge(Base, Focus), Extra).

dial_headers(Cfg) ->
    Rep =
        case Cfg of
            #{replaces := R} when is_binary(R) -> [{<<"Replaces">>, R}];
            _ -> []
        end,
    RB =
        case Cfg of
            #{referred_by_raw := Raw} when is_binary(Raw) ->
                [{<<"Referred-By">>, Raw}];
            #{referred_by := B} when is_binary(B) ->
                [{<<"Referred-By">>, B}];
            _ ->
                []
        end,
    Rep ++ RB.

side_params(Side, Cfg, #{params := EP}) ->
    Plain = #{ice => remove, transport_protocol => <<"RTP/AVP">>},
    P1 = maps:merge(Plain, maps:get(Side, EP, #{})),
    DialP = maps:get(dial_params, Cfg, #{}),
    maps:merge(P1, maps:get(Side, DialP, #{})).
