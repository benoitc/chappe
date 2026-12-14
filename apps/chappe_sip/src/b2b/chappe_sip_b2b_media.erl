%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The SDP path of a B2BUA call: the app's rewrite_sdp hook, then the
%% media anchor.
%%
%% Every offer and answer that crosses from one leg to the other goes
%% through offer/3 or answer/3 here. The hook sees the SDP as the leg sent
%% it; in anchor mode the result then goes through the call's rtpengine
%% session (chappe_sip_media), so the far leg sees rtpengine's address. In
%% direct mode the SDP passes as the hook left it. An offer whose streams
%% all stop receiving (RFC 3264 8.4) puts its leg on hold, and the notify
%% process, when there is one, gets {chappe_sip_b2b, Ref, {hold | unhold,
%% Leg}} on each change, once the answer to that offer is taken
%% (chappe_sip_b2b_hold).
%%
%% rtpengine names the parties by tag: the caller is leg A's From tag, the
%% callee leg B's To tag, and an offer from B is a callee-initiated one.
%%
%% The branches of a fork may need different flags toward B (a browser
%% and a desk phone). fork_offer/3 then sends one rtpengine offer per
%% distinct set of flags, each under its own via-branch, and branch/2
%% points the state at a branch's flags before its answer goes through.
%%
%% A party keeps the codec it was answered with when the offer made from
%% its SDP is answered by someone it never hears from (a move), or when
%% rtpengine converts it (a re-offer toward a leg whose flags mask every
%% codec): see keep() and offer/4.
%%
%% The call's first offer may go to rtpengine with its wideband codecs
%% first (chappe_sip_sdp:prefer_wideband/1), when the call's
%% prefer_wideband option or the flags toward the other leg (a 16 kHz
%% room's, chappe_sip_media:mixer_params/2) ask for it: rtpengine answers
%% with the first codec it can use, so a phone that lists PCMU before
%% G.722 is answered G.722. The party never sees its own offer changed.
%% Moves and re-offers keep the codec their party uses (keep()) and are
%% never reordered.
%%
%% Music on hold (the hold_music option) rides on the offers and answers
%% here: see chappe_sip_b2b_music. A leg whose party is a conference
%% (replace_b/3's conference option) gets no music.
-module(chappe_sip_b2b_media).

-export([new/2, start/1, stop/1, mode/1, set_mode/2, session/1]).
-export([set_tag/3, offer/3, offer/4, answer/3, final_answer/3, rejected/3]).
-export([t38_gateway_offer/3, rejected/4]).
-export([hook/1, fork_offer/3, fork_offer/4, branch/2, unhold/2]).
-export([b_flags/1, flags/2, unanswered/1, revert/2]).
-export([serve/1, call_opts/1, event/2]).

-export_type([state/0, mode/0, leg/0, profile/0, keep/0]).

-type mode() :: direct | anchor.
-type leg() :: a | b.
%% How an offer keeps the codec its party uses (offer/4):
%%   none                     the offer as the hook leaves it;
%%   {move, Answered}         the party never sees the answer (a move);
%%                            Answered is what it was answered with;
%%   {reoffer, {Local, Remote}} the party re-offers; Local and Remote
%%                            are the last SDPs its dialog sent and got.
-type keep() ::
    none | {move, binary()} | {reoffer, {binary(), binary()}}.
-type state() :: #{
    mode := mode(),
    session := chappe_sip_media:session() | undefined,
    call_id := binary(),
    tags := #{leg() => binary() | undefined},
    webrtc := #{leg() => boolean()},
    %% the RTP profile each leg's last SDP used, undefined before one
    proto := #{leg() => binary() | undefined},
    hold := #{leg() => boolean()},
    rewrite := fun(
        (leg(), offer | answer, binary()) -> iodata() | {reject, 300..699}
    ),
    params := #{leg() => map()},
    notify := pid() | undefined,
    ref := reference(),
    call_ref := binary() | undefined,
    related := binary() | undefined,
    last := {leg(), binary() | undefined, binary(), binary()} | undefined,
    origin := leg() | undefined,
    via := binary() | undefined,
    %% the file rtpengine plays to a party the other one holds
    hold_music := binary() | undefined,
    %% whether a leg's party is a conference (the conference option of
    %% create_b2bua/4 or replace_b/3, set_conference/3, or a party whose
    %% Contact says isfocus; chappe_sip_b2b_music:mark/3): no music goes
    %% there, every member would hear it
    conference := #{leg() => boolean()},
    %% what plays to each party, who started it (a hold or the app) and
    %% the party's tag it plays to
    music := #{leg() => {chappe_sip_b2b_music:origin(), binary(), binary()}},
    %% the hold's file rtpengine refused for a party, until that hold ends
    refused := #{leg() => binary()},
    %% a party is changing (replace_b/3, replace_leg/4): the music waits
    moving := boolean(),
    %% the hold flag of the leg whose offer is on its way, as it was
    %% before that offer: it goes back when the offer is refused, and the
    %% change is announced when the offer is answered
    undo := {leg(), boolean()} | undefined,
    %% the offer on its way whose inactive audio went to the other party
    %% as sendonly: its leg and those m-lines (from 1), which every answer
    %% to it keeps inactive
    inactive := {leg(), [pos_integer()]} | undefined,
    %% {PreferWideband, FirstOffer}: the call's first offer goes with its
    %% wideband codecs first when PreferWideband or the peer's flags ask
    wideband := {boolean(), boolean()},
    %% T.38 relay and rtpengine gateway state (chappe_sip_b2b_t38)
    t38 := chappe_sip_b2b_t38:state()
}.
%% The media side of a fork branch: whether B is a WebRTC endpoint, the
%% anchor params of the call with the branch's over them, and the
%% via-branch of its rtpengine offer when the fork needed several.
-type profile() :: #{
    webrtc := boolean(),
    params := #{leg() => map()},
    via => binary() | undefined
}.

%% Init: #{mode, call_id, a_tag, b_webrtc, a_webrtc, a_focus, ref,
%% call_ref, related} plus the app's Opts (rewrite_sdp, anchor_params,
%% notify, hold_music, conference, prefer_wideband). A is a conference
%% when its INVITE's Contact says isfocus (a_focus), B when Opts'
%% conference says so.
-spec new(map(), map()) -> state().
new(Init, Opts) ->
    #{
        mode => maps:get(mode, Init),
        session => undefined,
        call_id => maps:get(call_id, Init),
        tags => #{a => maps:get(a_tag, Init), b => undefined},
        webrtc => #{
            a => maps:get(a_webrtc, Init, false),
            b => maps:get(b_webrtc, Init, false)
        },
        proto => #{a => undefined, b => undefined},
        hold => #{a => false, b => false},
        rewrite => hook(maps:get(rewrite_sdp, Opts, undefined)),
        params => maps:get(anchor_params, Opts, #{}),
        notify => maps:get(notify, Opts, undefined),
        ref => maps:get(ref, Init),
        call_ref => maps:get(call_ref, Init, undefined),
        related => maps:get(related, Init, undefined),
        last => undefined,
        origin => undefined,
        via => undefined,
        hold_music => maps:get(hold_music, Opts, undefined),
        conference => #{
            a => maps:get(a_focus, Init, false),
            b => maps:get(conference, Opts, false)
        },
        music => #{},
        refused => #{},
        moving => false,
        undo => undefined,
        inactive => undefined,
        wideband => {maps:get(prefer_wideband, Opts, false), true},
        t38 => chappe_sip_b2b_t38:new(Opts)
    }.

%% The calling process serves the call of M as its B2BUA, under the
%% b2b() handle of M's reference (chappe_sip_call).
-spec serve(state()) -> ok.
serve(#{call_ref := CallRef, ref := Ref}) ->
    chappe_sip_call:join(CallRef, b2b, {self(), Ref}).

%% The call_ref and related of M, as options of a new leg's UAC.
-spec call_opts(state()) -> map().
call_opts(M) ->
    maps:filter(
        fun(_K, V) -> V =/= undefined end, maps:with([call_ref, related], M)
    ).

%% The rewrite_sdp hook as a 3-arity fun: fun(Leg, offer | answer, Sdp),
%% the 2-arity fun(Leg, Sdp) of earlier releases, or none.
-spec hook(fun() | undefined) ->
    fun((leg(), offer | answer, binary()) -> term()).
hook(undefined) ->
    fun(_Leg, _Kind, Sdp) -> Sdp end;
hook(F) when is_function(F, 3) ->
    F;
hook(F) when is_function(F, 2) ->
    fun(Leg, _Kind, Sdp) -> F(Leg, Sdp) end.

%% Start the rtpengine session of an anchored call.
-spec start(state()) -> {ok, state()} | {error, term()}.
start(#{mode := anchor, session := undefined} = M) ->
    #{call_id := CallId, tags := #{a := ATag}} = M,
    Id = #{call_id => CallId, from_tag => ATag},
    case chappe_sip_media:session(Id, #{capability => anchor}) of
        {ok, S} ->
            %% the session is found by the call's ref while it lives
            _ =
                case chappe_sip_media:pid(S) of
                    Pid when is_pid(Pid) ->
                        chappe_sip_call:join(
                            maps:get(call_ref, M), media, S, Pid
                        );
                    undefined ->
                        ok
                end,
            {ok, M#{session := S, last := undefined, origin := undefined}};
        {error, _} = Err ->
            Err
    end;
start(M) ->
    {ok, M}.

%% Release the session: the call ended or went direct.
-spec stop(state()) -> state().
stop(#{session := undefined} = M) ->
    M;
stop(#{session := S, music := Music} = M) ->
    try chappe_sip_media:stop(S) of
        _ -> ok
    catch
        exit:_ -> ok
    end,
    %% the delete took any music with it
    _ = [event({music, L, off}, M) || L <- maps:keys(Music)],
    M#{
        session := undefined,
        last := undefined,
        origin := undefined,
        music := #{},
        refused := #{},
        inactive := undefined
    }.

-spec mode(state()) -> mode().
mode(#{mode := Mode}) -> Mode.

-spec set_mode(mode(), state()) -> state().
set_mode(Mode, M) -> M#{mode := Mode}.

-spec session(state()) -> chappe_sip_media:session() | undefined.
session(#{session := S}) -> S.

%% Leg B's To tag, once B answers.
-spec set_tag(leg(), binary() | undefined, state()) -> state().
set_tag(_Leg, undefined, M) ->
    M;
set_tag(Leg, Tag, #{tags := Tags} = M) ->
    M#{tags := Tags#{Leg => Tag}}.

%% An offer from leg X on its way to the other leg.
-spec offer(leg(), binary(), state()) ->
    {ok, binary(), state()} | {reject, 300..699}.
offer(X, Sdp, M) ->
    offer(X, Sdp, M, none).

%% offer/3, keeping the codec X uses as Keep says. The app's hook runs
%% first, on the SDP as X sent it; anchored, what it returns is then cut
%% to the codecs X uses (chappe_sip_sdp:answered/2), so a codec the hook
%% took out never comes back.
%%
%% {move, Answered}: X never sees the answer, so rtpengine must not pick
%% its codec. From its whole offer rtpengine would answer it with whatever
%% codec the new party picks (or, when the flags toward the other leg mask
%% every codec, the first one it can convert), which X would then receive
%% without having agreed to it: silence or noise on some phones. The cut
%% is always made, and rtpengine is asked to transcode the codecs it took
%% out, on this offer only: the new party is offered the same codecs as
%% before, X's own first, and rtpengine converts only when it picks one X
%% was not answered with. Codec flags of the app's own toward the other
%% leg rule: then only the cut applies.
%%
%% {reoffer, {Local, Remote}}: X sees the answer. When the flags toward the
%% other leg mask every codec, rtpengine converts X (in front of a 16 kHz
%% mixer, say) and would answer X's whole offer with the first codec it
%% can convert, so a phone that lists PCMU before G.722 and resumes from
%% hold would come back narrowband. The re-offer is then cut to the codecs
%% in both Local and Remote, the ones X uses whichever side made the last
%% offer; one that no longer lists them stays whole. Without a mask the
%% re-offer goes as it is.
-spec offer(leg(), binary(), state(), keep()) ->
    {ok, binary(), state()} | {reject, 300..699}.
offer(X, Sdp, M0, Keep) ->
    M = (chappe_sip_b2b_t38:seen(
        X, Sdp, chappe_sip_b2b_hold:offered(X, Sdp, Keep, M0)
    ))#{
        inactive := undefined
    },
    %% a refusal returns no state: the caller keeps M0, and its hold
    maybe
        <<_/binary>> = Out ?= run_hook(X, offer, Sdp, M),
        {ok, MT} ?= chappe_sip_b2b_t38:check_offer(X, Out, M),
        {ok, Out1, #{wideband := {Pref, First}} = M1} ?=
            anchor_offer(X, Out, MT, Keep),
        M2 = M1#{wideband := {Pref, First andalso Sdp =:= <<>>}},
        {ok, Out1, chappe_sip_b2b_music:offered(M2)}
    end.

%% Retry a refused T.38 offer from leg X through rtpengine's T.38/G.711
%% gateway (`T.38 => [decode | Flags]').
-spec t38_gateway_offer(leg(), binary(), state()) ->
    {ok, binary(), state()} | {reject, 300..699}.
t38_gateway_offer(X, Offer, M0) ->
    anchor_offer(
        X, Offer, chappe_sip_b2b_t38:start_gateway(X, Offer, M0), none
    ).

%% Leg Y's answer to the other leg's offer.
-spec answer(leg(), binary(), state()) ->
    {ok, binary(), state()} | {reject, 300..699}.
answer(Y, Sdp, M) ->
    answer(Y, Sdp, M, #{}).

answer(Y, Sdp, M0, Extra) ->
    M = chappe_sip_b2b_t38:seen(Y, Sdp, M0),
    maybe
        <<_/binary>> = Out ?= run_hook(Y, answer, Sdp, M),
        Held = chappe_sip_b2b_music:holder_answer(Y, Out, M),
        {ok, Out1, M1} ?= anchor_answer(Y, Held, M, Extra),
        M2 = chappe_sip_b2b_t38:answered(Y, Out, Out1, M1),
        {ok, Out1,
            chappe_sip_b2b_music:settle(chappe_sip_b2b_hold:answered(M2))}
    end.

%% The answer of the winning branch of a fork: anchored, rtpengine takes
%% it as the final one. Branches with an offer of their own (a via-branch)
%% are deleted; branches answered on the one offer share the callee's
%% monologue, which this answer takes over. The call's later answers
%% carry no via-branch.
-spec final_answer(leg(), binary(), state()) ->
    {ok, binary(), state()} | {reject, 300..699}.
final_answer(Y, Sdp, M) ->
    case answer(Y, Sdp, M, #{final => true}) of
        {ok, Out, M1} -> {ok, Out, M1#{via := undefined}};
        Rej -> Rej
    end.

%% Point the state at a fork branch's profile: its answers go through
%% with its flags (and its via-branch), and once it wins the call keeps
%% them.
-spec branch(profile(), state()) -> state().
branch(P, #{webrtc := W, proto := Protos} = M) ->
    M#{
        webrtc := W#{b := maps:get(webrtc, P)},
        %% a new B has used no profile yet: the old B's says nothing of it
        proto := Protos#{b := undefined},
        params := maps:get(params, P),
        via := maps:get(via, P, undefined)
    }.

%% A's offer to the branches of a fork, one profile per branch. The hook
%% runs once; anchored, rtpengine gets one offer per distinct set of
%% flags toward B, under a via-branch of its own when there are several.
%% Returns, in the order of Profiles, each profile (with its via-branch)
%% and the SDP its branch gets. {reject, Code} when rtpengine took no offer,
%% {reject, Code, offered} when it took some of them before one failed.
-spec fork_offer(binary(), [profile(), ...], state()) ->
    {ok, [{profile(), binary()}], state()}
    | {reject, 300..699}
    | {reject, 300..699, offered}.
fork_offer(Sdp, Ps, M) ->
    fork_offer(Sdp, Ps, M, none).

%% fork_offer/3 keeping A's codec as Keep says (offer/4): the transcode
%% of a move goes on each branch's flags toward B, but for a branch with
%% codec flags of its own.
-spec fork_offer(binary(), [profile(), ...], state(), keep()) ->
    {ok, [{profile(), binary()}], state()}
    | {reject, 300..699}
    | {reject, 300..699, offered}.
fork_offer(Sdp, [P0 | _] = Ps, M0, Keep) ->
    Keys = [toward(b, branch(P, M0)) || P <- Ps],
    case lists:uniq(Keys) of
        [_, _ | _] = Distinct when map_get(mode, M0) =:= anchor, Sdp =/= <<>> ->
            M = (chappe_sip_b2b_t38:seen(
                a, Sdp, chappe_sip_b2b_hold:offered(a, Sdp, Keep, M0)
            ))#{
                inactive := undefined
            },
            case run_hook(a, offer, Sdp, M) of
                {reject, _} = Rej ->
                    Rej;
                Out ->
                    {Cut, Extra} = keep(Keep, Out, #{}),
                    With = fun(K) ->
                        wideband(maps:merge(K, extra(K, Extra)), Keep, M0)
                    end,
                    profile_offers(
                        Cut,
                        Ps,
                        lists:map(With, Keys),
                        lists:uniq(lists:map(With, Distinct)),
                        M
                    )
            end;
        _ ->
            case offer(a, Sdp, branch(P0, M0), Keep) of
                {ok, Out, M1} -> {ok, [{P, Out} || P <- Ps], M1};
                Rej -> Rej
            end
    end.

%% The flags rtpengine writes the SDP toward B with.
-spec b_flags(state()) -> map().
b_flags(M) -> flags(b, M).

%% The flags rtpengine writes the SDP toward Leg with (prefer_wideband,
%% which changes the SDP only, is none of them).
-spec flags(leg(), state()) -> map().
flags(Leg, M) -> maps:remove(prefer_wideband, toward(Leg, M)).

%% Leg now has another party behind it, which is not on hold.
-spec unhold(leg(), state()) -> state().
unhold(Leg, #{hold := H} = M) ->
    case maps:get(Leg, H) of
        true ->
            event({unhold, Leg}, M),
            M#{hold := H#{Leg => false}};
        false ->
            M
    end.

%% Leg Y refused the offer relayed to it: rtpengine already took that
%% offer, so give it back Y's last good SDP as the answer. Without it the
%% session stays half-open and the next offer fails (glare).
-spec rejected(leg(), binary(), state()) -> state().
rejected(Y, LastSdp, M0) ->
    rejected(Y, LastSdp, undefined, M0).

%% rejected/3 with an explicit rejection Reason (e.g. SIP status code) so
%% a refused T.38 offer notifies the app before rolling back.
-spec rejected(leg(), binary(), term(), state()) -> state().
rejected(Y, LastSdp, Reason, M0) ->
    M1 = chappe_sip_b2b_hold:undo(M0#{inactive := undefined}),
    M = chappe_sip_b2b_t38:rejected(Y, Reason, M1),
    case M of
        #{session := undefined} ->
            M;
        _ when LastSdp =:= <<>> ->
            chappe_sip_b2b_music:settle(M);
        #{session := S} ->
            Answer = chappe_sip_b2b_music:holder_answer(Y, LastSdp, M),
            #{params := AP0} = AOpts = answer_opts(Y, M),
            AP = chappe_sip_b2b_t38:restore_params(Y, LastSdp, AP0, M1),
            _ = chappe_sip_media:answer(S, Answer, AOpts#{params := AP}),
            chappe_sip_b2b_music:settle(M#{last := undefined})
    end.

%% ---- internal ----

%% one rtpengine offer per distinct Key, the first one opening the
%% session's offer/answer exchange. Not on a call whose first offer was
%% B's (replace_b/3 after a late offer): rtpengine's caller is B there,
%% so A's offers are callee-initiated and have no via-branch form.
profile_offers(_Sdp, _Ps, _Keys, _Distinct, #{origin := b}) ->
    {reject, 488};
profile_offers(Sdp, Ps, Keys, Distinct, #{session := S} = M0) ->
    M = M0#{origin := a},
    Indexed = lists:zip(Distinct, lists:seq(1, length(Distinct))),
    Sent = lists:map(
        fun({Key, N}) ->
            Via = <<"chappe-", (integer_to_binary(N))/binary>>,
            Opts = (offer_opts(a, M))#{
                params => Key#{via_branch => Via}, branch => N > 1
            },
            {Key, Via, chappe_sip_media:offer(S, Sdp, Opts)}
        end,
        Indexed
    ),
    case
        {[Why || {_, _, {error, Why}} <- Sent], [ok || {_, _, {ok, _}} <- Sent]}
    of
        {[], _} ->
            {ByKey, M1} = lists:foldl(
                fun({Key, Via, {ok, Out0}}, {Acc, MA}) ->
                    {Out, MB} = chappe_sip_b2b_music:sendable(a, Out0, MA),
                    {Acc#{Key => {Via, Out}}, MB}
                end,
                {#{}, M},
                Sent
            ),
            #{wideband := {Pref, _}} = M1,
            {ok,
                [
                    {P#{via => Via}, Out}
                 || {P, Key} <- lists:zip(Ps, Keys),
                    {Via, Out} <- [maps:get(Key, ByKey)]
                ],
                M1#{last := undefined, wideband := {Pref, false}}};
        {[Why | _], []} ->
            logger:warning("chappe_sip_b2b: rtpengine offer failed: ~p", [Why]),
            {reject, 500};
        {[Why | _], _} ->
            logger:warning("chappe_sip_b2b: rtpengine offer failed: ~p", [Why]),
            {reject, 500, offered}
    end.

run_hook(Leg, Kind, Sdp, #{rewrite := Rw}) ->
    case Rw(Leg, Kind, Sdp) of
        {reject, Code} when is_integer(Code), Code >= 300, Code =< 699 ->
            {reject, Code};
        Out ->
            iolist_to_binary(Out)
    end.

%% Keep: how the offer keeps X's codec (offer/4)
anchor_offer(_X, Sdp, #{mode := direct} = M, _Keep) ->
    {ok, Sdp, M};
anchor_offer(_X, <<>>, M, _Keep) ->
    {ok, <<>>, M};
anchor_offer(X, Sdp0, #{session := S} = M0, Keep) ->
    %% the leg of the session's first offer is rtpengine's caller (B for a
    %% late offer)
    M =
        case M0 of
            #{origin := undefined} -> M0#{origin := X};
            _ -> M0
        end,
    #{params := P0} = Opts = offer_opts(X, M),
    P1 = wideband(P0, Keep, M0),
    P = chappe_sip_b2b_t38:offer_params(P1, M),
    {Sdp, Extra} = keep(Keep, Sdp0, P),
    case
        chappe_sip_media:offer(S, Sdp, Opts#{params := maps:merge(P, Extra)})
    of
        {ok, Out0} ->
            {Out, M1} = chappe_sip_b2b_music:sendable(X, Out0, M),
            {ok, Out, M1#{last := undefined}};
        {error, Why} ->
            logger:warning("chappe_sip_b2b: rtpengine offer failed: ~p", [Why]),
            {reject, 500}
    end.

%% Extra: rtpengine params on top (final => true prunes fork branches)
anchor_answer(_Y, Sdp, #{mode := direct} = M, _Extra) ->
    {ok, Sdp, M};
anchor_answer(_Y, <<>>, M, _Extra) ->
    {ok, <<>>, M};
anchor_answer(Y, Sdp, #{last := {Y, Via, Sdp, Out}, via := Via} = M, Extra) when
    map_size(Extra) =:= 0
->
    %% the same answer again (a 183's SDP repeated in the 2xx)
    {ok, Out, M};
anchor_answer(Y, Sdp, #{session := S} = M, Extra) ->
    #{params := P0} = Opts = answer_opts(Y, M),
    P = chappe_sip_b2b_t38:answer_params(Y, P0, M),
    case
        chappe_sip_media:answer(S, Sdp, Opts#{params := maps:merge(P, Extra)})
    of
        {ok, Out0} ->
            Out = chappe_sip_b2b_music:kept_inactive(Y, Out0, M),
            {ok, Out, M#{last := {Y, maps:get(via, M), Sdp, Out}}};
        {error, Why} ->
            logger:warning("chappe_sip_b2b: rtpengine answer failed: ~p", [Why]),
            {reject, 500}
    end.

%% rtpengine's from-tag is the offering party's; an offer from the leg
%% that did not make the session's first offer is the callee's, which
%% swaps the stored tags
offer_opts(X, #{tags := Tags, origin := Origin} = M) ->
    Params = toward(other(X), M),
    #{
        from_tag => maps:get(X, Tags),
        params =>
            case X of
                Origin -> Params;
                _ -> Params#{initiator => callee}
            end
    }.

%% a fork branch's answer names the via-branch of its offer
answer_opts(Y, #{tags := Tags, via := Via} = M) ->
    Params = toward(other(Y), M),
    #{
        to_tag => maps:get(Y, Tags),
        params =>
            case Via of
                undefined -> Params;
                _ -> Params#{via_branch => Via}
            end
    }.

other(a) -> b;
other(b) -> a.

%% The flags of an offer made toward Flags, as Keep keeps its party's
%% codec (offer/4): prefer_wideband (chappe_sip_media:offer/3 puts the
%% offer's wideband codecs first) on the call's first offer, when the
%% call's option or the flags toward the other leg ask for it; never on
%% a later one, a move or a re-offer, whose party keeps its codec.
wideband(Flags, none, #{wideband := {true, true}}) ->
    Flags#{prefer_wideband => true};
wideband(#{prefer_wideband := true} = Flags, none, #{wideband := {_, true}}) ->
    Flags;
wideband(Flags, _Keep, _M) ->
    maps:remove(prefer_wideband, Flags).

%% The SDP rtpengine gets for the offer Sdp (the hook's output) made
%% toward Flags, and the params added to Flags for it (offer/4)
keep(none, Sdp, _Flags) ->
    {Sdp, #{}};
keep({move, Answered}, Sdp, Flags) ->
    Cut = chappe_sip_sdp:answered(Sdp, Answered),
    {Cut, extra(Flags, transcode(Sdp, Cut))};
keep({reoffer, {Local, Remote}}, Sdp, Flags) ->
    case masks_all(Flags) of
        true ->
            Uses = chappe_sip_sdp:answered(Local, Remote),
            {chappe_sip_sdp:answered(Sdp, Uses), #{}};
        false ->
            {Sdp, #{}}
    end.

%% rtpengine transcodes the codecs of Sdp's audio that Cut, Sdp cut by
%% chappe_sip_sdp:answered/2, took out; none when it took none
transcode(Sdp, Cut) ->
    Kept = chappe_sip_sdp:codecs(Cut, <<"audio">>),
    case
        [
            C
         || C <- chappe_sip_sdp:codecs(Sdp, <<"audio">>),
            not lists:member(C, Kept)
        ]
    of
        [] -> #{};
        Dropped -> #{codec => #{transcode => Dropped}}
    end.

%% Extra, what a move adds to the flags toward a leg, unless Flags (that
%% leg's) carry codec flags of the app's own: those rule
extra(#{codec := _}, _Extra) -> #{};
extra(_Flags, Extra) -> Extra.

%% whether Flags mask every codec of the offer: rtpengine converts its
%% party to what it offers the far side (chappe_sip_media:mixer_params/2)
masks_all(#{codec := #{mask := Mask}}) when is_list(Mask) ->
    lists:any(fun(C) -> lists:member(C, [<<"all">>, <<"full">>]) end, Mask);
masks_all(_Flags) ->
    false.

%% what rtpengine writes for the leg the SDP goes to: the profile that leg
%% used itself (an SRTP leg stays SRTP, RTP/SAVP or RTP/SAVPF, a plain one
%% plain: never a downgrade), else DTLS-SRTP for a WebRTC leg and plain
%% RTP for another; ICE for a WebRTC leg only; the app's anchor_params for
%% that leg go on top
toward(Leg, #{webrtc := W, params := P} = M) ->
    Base =
        case maps:get(Leg, W) of
            true ->
                #{
                    ice => force,
                    transport_protocol => <<"UDP/TLS/RTP/SAVPF">>,
                    rtcp_mux => [offer, require]
                };
            false ->
                #{
                    ice => remove,
                    transport_protocol => <<"RTP/AVP">>,
                    rtcp_mux => [demux]
                }
        end,
    maps:merge(own_profile(Leg, M, Base), maps:get(Leg, P, #{})).

own_profile(Leg, #{proto := Protos}, Base) ->
    case maps:get(Leg, Protos) of
        P when
            P =:= <<"RTP/AVP">>;
            P =:= <<"RTP/AVPF">>;
            P =:= <<"RTP/SAVP">>;
            P =:= <<"RTP/SAVPF">>;
            P =:= <<"UDP/TLS/RTP/SAVP">>;
            P =:= <<"UDP/TLS/RTP/SAVPF">>
        ->
            Base#{transport_protocol => P};
        _ ->
            Base
    end.

%% The offer on its way got no answer the call could take (the app's
%% hook or rtpengine refused the far leg's): a hold it made goes back, as
%% for a refused offer, and the music follows.
-spec unanswered(state()) -> state().
unanswered(M) ->
    chappe_sip_b2b_music:settle(
        chappe_sip_b2b_t38:undo(
            chappe_sip_b2b_hold:undo(M#{inactive := undefined})
        )
    ).

%% The media state goes back to Old after a set_media/2 that failed (M,
%% the state the switch reached): the hold flags are Old's (the switch's
%% offer, never answered, was never announced); the music is what plays
%% now (M's, when the switch kept Old's session), and then follows the
%% flags; the conference marks are M's, as the switch changed no party.
-spec revert(state(), state()) -> state().
revert(Old, M) ->
    Now =
        case session(Old) =:= session(M) of
            true -> maps:with([music, refused, conference], M);
            false -> maps:with([conference], M)
        end,
    chappe_sip_b2b_music:settle(
        maps:merge(Old#{undo := undefined, inactive := undefined}, Now)
    ).

%% Send Ev to the call's notify process, if any, as {chappe_sip_b2b, Ref,
%% Ev}. A party change ({replaced, Leg}) also goes to the call's SIPREC
%% recordings, which tell their recording server (chappe_sip_siprec).
-spec event(term(), state()) -> ok.
event({replaced, _} = Ev, #{ref := Ref, call_ref := CallRef} = M) ->
    _ = [
        Rec ! {chappe_sip_b2b, Ref, Ev}
     || Rec <- chappe_sip_siprec:local(CallRef)
    ],
    notify(Ev, M);
event(Ev, M) ->
    notify(Ev, M).

notify(_Ev, #{notify := undefined}) ->
    ok;
notify(Ev, #{notify := Pid, ref := Ref}) ->
    Pid ! {chappe_sip_b2b, Ref, Ev},
    ok.
