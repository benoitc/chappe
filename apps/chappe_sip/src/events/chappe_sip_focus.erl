%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The SIP side of a conference focus (RFC 4579) and its conference state
%% notifier (RFC 4575 over RFC 6665), as a library for the process that
%% owns the conference.
%%
%% The app keeps one process per conference (typically a gen_server) and a
%% focus() in its state. It:
%%   - puts contact/1 (the conference URI with isfocus) and headers/1 on
%%     every dialog it forms and on its OPTIONS 200, and contact_params/0
%%     on the INVITEs it sends;
%%   - hands each SUBSCRIBE for the conference to subscribe/4, from the
%%     handler of the conference package (chappe_sip:event_package/2),
%%     naming itself as the owner;
%%   - calls update/2 with the conference as a chappe_sip_confinfo:conf()
%%     whenever it changes, passes every message it does not know to
%%     handle_info/2, and calls stop/1 when the conference ends.
%%
%% Each watcher gets the full state at once and on every refresh, then
%% partial documents; versions count per subscription, and so can the
%% view: a subscriber given its own view (subscribe/4) sees the conference
%% through it (RFC 4575 8.2). Changes are
%% coalesced so one watcher never gets two NOTIFYs closer than
%% min_interval ms (RFC 4575 3.9, 5 s by default); a change held back is
%% sent when the interval has passed, so nothing is lost. NOTIFYs go
%% through one process per watcher: a slow watcher never blocks the
%% conference.
-module(chappe_sip_focus).

-include("chappe_sip.hrl").

-export([contact/1, contact_params/0, headers/1, privacy_requested/1]).
-export([departure/1, referred/1, referred_by/1, media/2, leg_status/1]).
-export([refer_info/2, refer/4]).
-export([check_subscribe/1, subscribe/4]).
-export([new/1, update/2, handle_info/2, stop/1]).

-export_type([focus/0]).

-define(CONFERENCE_INFO, <<"application/conference-info+xml">>).
-define(FOCUS_ALLOW,
    <<"INVITE, ACK, CANCEL, OPTIONS, BYE, REFER, SUBSCRIBE, NOTIFY">>
).
-define(FOCUS_ACCEPT,
    <<"application/sdp, application/conference-info+xml, message/sipfrag">>
).

-record(focus, {
    entity :: binary(),
    gap :: non_neg_integer(),
    %% whether watchers see the dialog identifiers (RFC 4575 5.7.9)
    call_info :: boolean(),
    %% the conference as the app gave it; each watcher sees it through its
    %% view
    model :: chappe_sip_confinfo:conf(),
    %% per subscription dialog id: dialog, notifier, the version and model
    %% last sent, when, a pending flush timer, and whether it is ending
    subs = #{} :: #{non_neg_integer() => sub()}
}).

-type sub() :: #{
    dialog := chappe_sip_dialog:dialog(),
    view := view() | undefined,
    notifier := pid() | undefined,
    notifier_mon := reference() | undefined,
    version := non_neg_integer(),
    sent := chappe_sip_confinfo:conf() | undefined,
    last := integer(),
    timer := reference() | undefined,
    ending := boolean()
}.

-opaque focus() :: #focus{}.

%% What one subscriber may see of the conference.
-type view() :: fun((chappe_sip_confinfo:conf()) -> chappe_sip_confinfo:conf()).
-export_type([view/0]).

%% What a REFER to the focus asks for (chappe_sip_focus_refer).
-type refer_info() :: chappe_sip_focus_refer:info().
-export_type([refer_info/0]).

%% ---- identity and capabilities ----

%% The Contact of every focus dialog: the conference URI with isfocus
%% (RFC 4579 4.2, 5.1).
-spec contact(binary()) -> binary().
contact(ConfUri) ->
    <<"<", ConfUri/binary, ">;isfocus">>.

%% For a UAC contact_params option: the focus's own INVITEs carry isfocus
%% too (RFC 4579 5.2).
-spec contact_params() -> binary().
contact_params() ->
    <<";isfocus">>.

%% What the focus puts on its INVITE 2xx and OPTIONS 200: Contact, and the
%% Allow, Accept, Allow-Events and Supported RFC 4579 5.13 lists.
-spec headers(binary()) -> [{binary(), binary()}].
headers(Contact) ->
    [
        {<<"Contact">>, Contact},
        {<<"Allow">>, ?FOCUS_ALLOW},
        {<<"Accept">>, ?FOCUS_ACCEPT},
        {<<"Allow-Events">>, <<"conference">>},
        {<<"Supported">>, <<"replaces">>}
    ].

%% The request asks that its sender's identity be withheld (RFC 3323
%% Privacy: id, user or header); show that participant through
%% chappe_sip_confinfo:anonymize/2 (RFC 4579 6).
-spec privacy_requested(chappe_sip_req:req()) -> boolean().
privacy_requested(Req) ->
    lists:any(
        fun(T) -> lists:member(T, [<<"id">>, <<"user">>, <<"header">>]) end,
        header_tokens(<<"privacy">>, [<<";">>, <<",">>], Req)
    ).

%% ---- what SIP says about an endpoint (RFC 4575 5.7) ----

%% How a leg left, for its disconnection-method (RFC 4575 5.7.6), from the
%% reason its dialog's destroy message carries or the error its INVITE got:
%% the peer's BYE is departed, the focus's own is booted, 486 and 600 are
%% busy, anything else failed.
-spec departure(term()) -> departed | booted | failed | busy.
departure(byed) ->
    booted;
departure({error, E}) ->
    departure(E);
departure(#chappe_sip_error{status = S}) when S =:= 486; S =:= 600 ->
    busy;
departure(Why) ->
    case is_bye(Why) of
        true -> departed;
        false -> failed
    end.

is_bye(Why) ->
    try
        chappe_sip_req:method(Why) =:= <<"BYE">>
    catch
        _:_ -> false
    end.

%% ---- REFER to the focus (RFC 4579 5.5, 5.7, 5.11) ----

%% What a REFER to the focus asks for: chappe_sip_focus_refer:refer_info/2.
-spec refer_info(
    chappe_sip_dialog:dialog() | undefined, chappe_sip_req:req()
) ->
    {ok, refer_info()} | {reject, 400..699, binary()}.
refer_info(D, Req) ->
    chappe_sip_focus_refer:refer_info(D, Req).

%% A REFER to the focus, decided and answered: chappe_sip_focus_refer:refer/4.
-spec refer(
    chappe_sip_dialog:dialog() | undefined,
    chappe_sip_req:req(),
    chappe_sip_res:res(),
    map()
) ->
    {add | remove | refer | transfer, binary(), chappe_sip_refer:refer()}
    | {error, {rejected, 300..699} | term()}.
refer(D, Req, Res, Opts) ->
    chappe_sip_focus_refer:refer(D, Req, Res, Opts).

%% The <referred> of an endpoint called for a REFER:
%% chappe_sip_focus_refer:referred/1.
-spec referred(chappe_sip_refer:refer()) -> #{by => binary()}.
referred(Refer) ->
    chappe_sip_focus_refer:referred(Refer).

%% The <referred> of an endpoint that joined with a Referred-By:
%% chappe_sip_focus_refer:referred_by/1.
-spec referred_by(chappe_sip_req:req()) -> #{by => binary()}.
referred_by(Req) ->
    chappe_sip_focus_refer:referred_by(Req).

%% The <media> of an endpoint from the SDP it negotiated: one per m= line
%% it did not reject, numbered from 1, with the SDP media type (RFC 4575
%% 5.8.2), the direction, the label of the conference's available media
%% stream of that type when there is one (5.8.3), and the SSRC the
%% endpoint sends, from the stream's first a=ssrc, as src-id (5.8.4).
-spec media(binary(), [#{label := binary(), type := atom()}]) ->
    [chappe_sip_confinfo:media()].
media(Sdp, Available) ->
    {Session, Streams} = sdp_streams(Sdp),
    [
        with_src_id(
            ssrc(Attrs),
            stream_media(
                I,
                Type,
                direction(Attrs, direction(Session, sendrecv)),
                Available
            )
        )
     || {I, {Type, Port, Attrs}} <- lists:enumerate(Streams), Port =/= <<"0">>
    ].

with_src_id(undefined, M) -> M;
with_src_id(Ssrc, M) -> M#{src_id => Ssrc}.

%% the first a=ssrc:<id> of a stream (RFC 5576 4.1); attributes are kept
%% last first
ssrc(Attrs) ->
    Ids = [
        Id
     || <<"ssrc:", V/binary>> <- lists:reverse(Attrs),
        Id <- [hd(binary:split(V, <<" ">>))],
        Id =/= <<>>,
        is_ssrc(Id)
    ],
    case Ids of
        [Id | _] -> Id;
        [] -> undefined
    end.

is_ssrc(Id) ->
    try binary_to_integer(Id) of
        N -> N >= 0 andalso N =< 16#FFFFFFFF
    catch
        error:badarg -> false
    end.

%% connected, or on_hold when the peer sends and receives nothing from us:
%% every stream it keeps is sendonly or inactive (RFC 3264 8.4)
-spec leg_status(binary()) -> connected | on_hold.
leg_status(Sdp) ->
    {Session, Streams} = sdp_streams(Sdp),
    Dirs = [
        direction(Attrs, direction(Session, sendrecv))
     || {_, Port, Attrs} <- Streams, Port =/= <<"0">>
    ],
    case Dirs =/= [] andalso lists:all(fun held/1, Dirs) of
        true -> on_hold;
        false -> connected
    end.

held(D) -> D =:= sendonly orelse D =:= inactive.

stream_media(I, Type, Dir, Available) ->
    Id = integer_to_binary(I),
    M0 = #{id => Id, status => Dir},
    case media_type(Type) of
        undefined ->
            M0;
        T ->
            M = M0#{type => T},
            case [L || #{label := L, type := AT} <- Available, AT =:= T] of
                [L | _] -> M#{label => L};
                [] -> M
            end
    end.

media_type(T) ->
    Known = [audio, video, text, application, message, image],
    case [A || A <- Known, atom_to_binary(A) =:= T] of
        [A] -> A;
        [] -> undefined
    end.

%% session attributes, then [{MediaType, Port, Attrs}] per m= line
sdp_streams(Sdp) ->
    Lines = binary:split(Sdp, [<<"\r\n">>, <<"\n">>], [global]),
    {Session, Streams} = lists:foldl(
        fun
            (<<"m=", M/binary>>, {Sess, Acc}) ->
                case binary:split(M, <<" ">>, [global]) of
                    [T, P | _] -> {Sess, [{string:lowercase(T), P, []} | Acc]};
                    _ -> {Sess, Acc}
                end;
            (<<"a=", A/binary>>, {Sess, []}) ->
                {[A | Sess], []};
            (<<"a=", A/binary>>, {Sess, [{T, P, As} | Acc]}) ->
                {Sess, [{T, P, [A | As]} | Acc]};
            (_, Acc) ->
                Acc
        end,
        {[], []},
        Lines
    ),
    {Session, lists:reverse(Streams)}.

direction(Attrs, Default) ->
    case [binary_to_atom(A) || A <- Attrs, lists:member(A, directions())] of
        [D | _] -> D;
        [] -> Default
    end.

directions() ->
    [<<"sendrecv">>, <<"sendonly">>, <<"recvonly">>, <<"inactive">>].

%% ---- subscriptions ----

%% Whether the focus serves this SUBSCRIBE: the conference package (else
%% 489, RFC 6665 4.2.1.1) with an Accept that allows conference-info+xml
%% (else 406, RFC 4575 3.4). No Accept means the package default.
-spec check_subscribe(chappe_sip_req:req()) ->
    ok | {error, 406 | 489, [{binary(), binary()}]}.
check_subscribe(Req) ->
    case event_package(chappe_sip_req:get(<<"event">>, Req)) of
        <<"conference">> ->
            case header_tokens(<<"accept">>, [<<",">>], Req) of
                [] ->
                    ok;
                Types ->
                    case lists:any(fun accepts_conference_info/1, Types) of
                        true ->
                            ok;
                        false ->
                            {error, 406, [{<<"Accept">>, ?CONFERENCE_INFO}]}
                    end
            end;
        _ ->
            {error, 489, [{<<"Allow-Events">>, <<"conference">>}]}
    end.

%% Answer a SUBSCRIBE to the conference, from the handler process. The
%% subscription dialog belongs to Owner, the conference process, which
%% gets {chappe_sip_focus, subscribed, Dialog, Opts} and must pass it to
%% handle_info/2: the full state goes out from there. A refused SUBSCRIBE
%% is answered here. Opts: contact (required, see contact/1), expires (the
%% most granted, default 600), min_expires, headers, and view: what this
%% subscriber sees, a fun from the conference as given to update/2 (the
%% focus's entity and version set) to the conference it may see, in place
%% of the focus-wide call_info policy (RFC 4575 8.2: a moderator may see
%% <call-info>, others not). A subscriber the app does not want to tell
%% anything still gets 200 and believable documents (RFC 6665 6.2): give
%% it a view such as fun(C) -> C#{users => []} end.
-spec subscribe(chappe_sip_req:req(), chappe_sip_res:res(), pid(), #{
    contact := binary(),
    expires => non_neg_integer(),
    min_expires => non_neg_integer(),
    headers => [{binary(), binary()}],
    view => view()
}) ->
    {ok, chappe_sip_dialog:dialog()} | {error, term()}.
subscribe(Req, Res, Owner, #{contact := Contact} = Opts) ->
    case check_subscribe(Req) of
        ok ->
            UasOpts = #{
                owner => Owner,
                expires => maps:get(expires, Opts, 600),
                min_expires => maps:get(min_expires, Opts, 0),
                headers => headers(Contact) ++ maps:get(headers, Opts, [])
            },
            case chappe_sip_dialog:create_uas(Req, Res, UasOpts) of
                {ok, Dialog} ->
                    Owner !
                        {chappe_sip_focus, subscribed, Dialog,
                            maps:with([view], Opts)},
                    {ok, Dialog};
                {error, _} = Err ->
                    Err
            end;
        {error, Status, Headers} ->
            _ = chappe_sip_res:send(Res, Status, #{headers => Headers}),
            {error, Status}
    end.

%% ---- the conference state ----

%% Opts: entity (the conference URI, required), min_interval (ms between
%% two NOTIFYs to one watcher, default 5000), call_info (whether the
%% endpoints' <call-info> goes out: the privacy policy RFC 4575 5.7.9 has
%% the focus consult; default false, it is left out).
-spec new(#{
    entity := binary(),
    min_interval => non_neg_integer(),
    call_info => boolean()
}) ->
    focus().
new(#{entity := Entity} = Opts) ->
    #focus{
        entity = Entity,
        gap = maps:get(min_interval, Opts, 5000),
        call_info = maps:get(call_info, Opts, false),
        model = #{entity => Entity, version => 0, users => []}
    }.

%% The conference as it is now. Its entity and version are the focus's
%% own; every watcher is told what changed.
-spec update(chappe_sip_confinfo:conf(), focus()) -> focus().
update(Conf, #focus{entity = E} = F) ->
    changed(F#focus{model = Conf#{entity => E, version => 0}}).

%% the conference as this watcher may see it: through its own view, else
%% the focus's policy. The entity and version stay the focus's.
sub_view(#{view := View}, #focus{entity = E, model = M}) when
    is_function(View, 1)
->
    (View(M))#{entity => E, version => 0};
sub_view(_Sub, #focus{model = M} = F) ->
    view(M, F).

%% the conference as watchers may see it by default
view(Conf, #focus{call_info = true}) ->
    Conf;
view(#{users := Users} = Conf, _F) ->
    Conf#{
        users => [
            case U of
                #{endpoints := Eps} ->
                    U#{endpoints => [maps:remove(call_info, Ep) || Ep <- Eps]};
                _ ->
                    U
            end
         || U <- Users
        ]
    };
view(Conf, _F) ->
    Conf.

%% A message for the focus: {ok, Focus}, or ignore when it is not one.
-spec handle_info(term(), focus()) -> {ok, focus()} | ignore.
handle_info({chappe_sip_focus, subscribed, Dialog}, F) ->
    handle_info({chappe_sip_focus, subscribed, Dialog, #{}}, F);
handle_info({chappe_sip_focus, subscribed, Dialog, Opts}, F) ->
    {Notifier, Mon} = start_notifier(Dialog),
    Sub = #{
        dialog => Dialog,
        view => maps:get(view, Opts, undefined),
        notifier => Notifier,
        notifier_mon => Mon,
        version => 0,
        sent => undefined,
        last => 0,
        timer => undefined,
        ending => false
    },
    {ok, send_full(chappe_sip_dialog:id(Dialog), Sub, active, F)};
handle_info({chappe_sip_focus, flush, Id}, F) ->
    case maps:find(Id, F#focus.subs) of
        {ok, #{ending := false} = Sub} ->
            {ok, send_partial(Id, Sub#{timer => undefined}, F)};
        _ ->
            {ok, F}
    end;
handle_info({chappe_sip_dialog, D, Event, _Req}, F) ->
    Id = chappe_sip_dialog:id(D),
    case maps:find(Id, F#focus.subs) of
        {ok, Sub} -> {ok, dialog_event(Id, Event, Sub, F)};
        error -> ignore
    end;
handle_info({chappe_sip_dialog, D, _Event, _Req, _Res}, F) ->
    case maps:is_key(chappe_sip_dialog:id(D), F#focus.subs) of
        true -> {ok, F};
        false -> ignore
    end;
handle_info({'DOWN', Mon, process, _Pid, _Reason}, F) ->
    notifier_down(Mon, F);
handle_info(_Msg, _F) ->
    ignore.

%% The conference is over: every subscription ends with one terminated
%% NOTIFY, reason noresource (RFC 4575 3.3).
-spec stop(focus()) -> ok.
stop(#focus{subs = Subs}) ->
    maps:foreach(
        fun
            (_Id, #{ending := true}) ->
                ok;
            (_Id, #{notifier := N, notifier_mon := Mon, timer := T}) ->
                cleanup_sub(N, Mon, T, finish)
        end,
        Subs
    ).

%% ---- internal: subscription events ----

%% a refresh gets the full state again (RFC 4575 3.2)
dialog_event(Id, {refreshed, _Secs}, #{ending := false} = Sub, F) ->
    send_full(Id, Sub, active, F);
%% an unsubscribe gets the full state in a terminated NOTIFY, the last one
dialog_event(Id, unsubscribed, #{ending := false} = Sub, F) ->
    send_full(Id, Sub, {terminated, timeout}, F);
dialog_event(
    Id, destroy, #{notifier := N, notifier_mon := Mon, timer := T}, F
) ->
    cleanup_sub(N, Mon, T, stop),
    F#focus{subs = maps:remove(Id, F#focus.subs)};
dialog_event(_Id, _Event, _Sub, F) ->
    F.

cleanup_sub(N, Mon, T, Action) ->
    cancel(T),
    _ = is_reference(Mon) andalso demonitor(Mon, [flush]),
    case {is_pid(N), Action} of
        {true, finish} -> chappe_sip_notify_sender:finish(N);
        {true, stop} -> chappe_sip_notify_sender:stop(N);
        _ -> ok
    end.

%% ---- internal: documents ----

%% Tell every watcher what changed, at most once per gap: a change coming
%% sooner is held and coalesced into one partial when the gap has passed.
changed(#focus{subs = Subs, gap = Gap} = F) ->
    Now = now_ms(),
    maps:fold(
        fun
            (_Id, #{ending := true}, Acc) ->
                Acc;
            (_Id, #{timer := T}, Acc) when T =/= undefined ->
                Acc;
            (Id, #{last := Last} = Sub, Acc) when Now - Last >= Gap ->
                send_partial(Id, Sub, Acc);
            (Id, #{last := Last} = Sub, Acc) ->
                T = erlang:send_after(
                    Last + Gap - Now, self(), {chappe_sip_focus, flush, Id}
                ),
                put_sub(Id, Sub#{timer => T}, Acc)
        end,
        F,
        Subs
    ).

%% the whole document, as the next version of this subscription
send_full(Id, #{version := V0, timer := T} = Sub0, State, F) ->
    cancel(T),
    #{notifier := N} = Sub = ensure_notifier(Sub0),
    Model = sub_view(Sub, F),
    V = V0 + 1,
    Body = chappe_sip_confinfo:full(Model#{version => V}),
    _ = send_spec(N, spec(State, Body)),
    Ending = State =/= active,
    put_sub(
        Id,
        Sub#{
            version => V,
            sent => Model,
            last => now_ms(),
            timer => undefined,
            ending => Ending
        },
        F
    ).

%% what changed since this subscription's last document, if anything
send_partial(Id, #{sent := undefined} = Sub, F) ->
    send_full(Id, Sub, active, F);
send_partial(Id, #{version := V0, sent := Sent} = Sub0, F) ->
    New = sub_view(Sub0, F),
    case Sent =:= New of
        true ->
            put_sub(Id, Sub0, F);
        false ->
            #{notifier := N} = Sub = ensure_notifier(Sub0),
            V = V0 + 1,
            case
                chappe_sip_confinfo:partial(
                    Sent#{version => V0}, New#{version => V}, V
                )
            of
                {ok, Body} ->
                    case send_spec(N, spec(active, Body)) of
                        ok ->
                            put_sub(
                                Id,
                                Sub#{
                                    version => V, sent => New, last => now_ms()
                                },
                                F
                            );
                        {error, _} ->
                            %% sender overloaded or gone: next flush sends full
                            put_sub(
                                Id, Sub#{sent => undefined, last => now_ms()}, F
                            )
                    end;
                {error, _} ->
                    send_full(Id, Sub, active, F)
            end
    end.

spec(State, Body) ->
    #{state => State, content_type => ?CONFERENCE_INFO, body => Body}.

put_sub(Id, Sub, F) ->
    F#focus{subs = maps:put(Id, Sub, F#focus.subs)}.

cancel(undefined) ->
    ok;
cancel(T) ->
    _ = erlang:cancel_timer(T),
    ok.

now_ms() ->
    erlang:monotonic_time(millisecond).

%% ---- internal: the notifier ----

%% One supervised chappe_sip_notify_sender per watcher: NOTIFYs go out in
%% order under chappe_sip_notify_sender_sup. When the owner or dialog dies,
%% the sender exits normally on its own monitor.
start_notifier(Dialog) ->
    case
        chappe_sip_notify_sender_sup:start_sender(
            self(), Dialog, #{mode => ordered}
        )
    of
        {ok, Pid} -> {Pid, monitor(process, Pid)};
        {error, _} -> {undefined, undefined}
    end.

ensure_notifier(#{notifier := N} = Sub) when is_pid(N) ->
    Sub;
ensure_notifier(#{dialog := Dialog} = Sub) ->
    {N, Mon} = start_notifier(Dialog),
    Sub#{notifier := N, notifier_mon := Mon}.

send_spec(undefined, _Spec) ->
    {error, gone};
send_spec(N, Spec) ->
    chappe_sip_notify_sender:send(N, Spec).

notifier_down(Mon, #focus{subs = Subs} = F) ->
    case find_by_mon(Mon, Subs) of
        {ok, Id, #{ending := true, timer := T}} ->
            cancel(T),
            {ok, F#focus{subs = maps:remove(Id, Subs)}};
        {ok, Id, Sub} ->
            Sub1 = Sub#{
                notifier := undefined,
                notifier_mon := undefined,
                sent := undefined
            },
            {ok, put_sub(Id, Sub1, F)};
        error ->
            ignore
    end.

find_by_mon(Mon, Subs) ->
    maps:fold(
        fun
            (Id, #{notifier_mon := M} = Sub, error) when M =:= Mon ->
                {ok, Id, Sub};
            (_Id, _Sub, Acc) ->
                Acc
        end,
        error,
        Subs
    ).

%% ---- internal: headers ----

event_package(undefined) ->
    undefined;
event_package(V) ->
    string:lowercase(string:trim(hd(binary:split(V, <<";">>)))).

accepts_conference_info(Type) ->
    lists:member(Type, [?CONFERENCE_INFO, <<"application/*">>, <<"*/*">>]).

%% lowercase tokens of every value of a header, split on Seps; for Accept
%% the media type parameters are dropped
header_tokens(Name, Seps, Req) ->
    Values = chappe_sip_msg:get_all(Name, chappe_sip_req:msg(Req)),
    [
        string:lowercase(string:trim(hd(binary:split(T, <<";">>))))
     || V <- Values, T <- binary:split(V, Seps, [global]), T =/= <<>>
    ].
