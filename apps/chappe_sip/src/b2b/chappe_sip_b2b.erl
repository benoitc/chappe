%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Back-to-back user agent.
%%
%% create_b2bua bridges an incoming INVITE (the A/UAS leg) to a new
%% outgoing INVITE (the B/UAC leg). It runs in the request worker, so it
%% can react to an A-side CANCEL while B is still ringing. It returns
%% {ok, #{uas := ADialog, uac := BDialog}} once both legs are up.
%%
%% While B rings, its provisionals reach A with their body (early media).
%% Each leg does 100rel on its own (RFC 3262): B's reliable 1xx is PRACKed
%% by the B leg, A gets a reliable 1xx when it asked for 100rel, and a 2xx
%% waits for A's PRACK of a reliable 1xx that carried SDP.
%%
%% relay/1,2 then carries the call (see chappe_sip_b2b_relay): a re-INVITE
%% or UPDATE with a new offer goes to the other leg and its answer (or
%% failure, 491 included) comes back; an offerless re-INVITE goes to the
%% other leg offerless, and the answer in the ACK follows it; an unchanged
%% offer or an UPDATE without one (a session refresh, RFC 4028) is answered
%% by its own leg, which also runs its own session timer (RFC 4028 4: a
%% B2BUA is a UA on each side). When either leg is torn down the other is
%% too, with the BYE's Reason (RFC 3326). Both legs are created with modify
%% and update handled by their owner, so the owner must run relay/1,2 (or
%% answer those events itself).
%%
%% Media is direct (the SDP passes through, RTP flows between the
%% endpoints) or anchored in rtpengine through a chappe_sip_media session
%% (see chappe_sip_b2b_media); set_media/2 switches a live call.
%%
%% A {parallel, Dests} target rings every destination at once, one UAC per
%% branch, under one To-tag toward A: the first 2xx wins, the other
%% branches are CANCELled (a 2xx of theirs that still comes is ACKed and
%% BYEd), and when every branch fails A gets the best final (RFC 3261 16.7,
%% shared with chappe_sip_proxy). Timer C covers the whole fork. A
%% destination may carry its own flow, headers and anchor_params. Anchored,
%% each branch answers the rtpengine offer of its flags under its own
%% To-tag: one offer when every branch takes the same flags, else one per
%% distinct set, each under a via-branch of its own. The result names the
%% destination that answered (winner).
%%
%% On a live call, hangup/2 ends both legs with a Reason, and replace_b/3
%% swaps leg B for a new callee, or the first of a fork to answer, behind
%% rtpengine without A seeing a re-INVITE.
%%
%% While a fork rings, every branch's provisionals reach A under its one
%% To-tag, so A plays the early media of whichever branch sent the last
%% 1xx with SDP, and an UPDATE from A goes to the last early dialog a
%% branch formed. Once a branch answers, rtpengine drops the other
%% branches' early media sessions.
-module(chappe_sip_b2b).

-include("chappe_sip.hrl").
-include("chappe_sip_uac.hrl").

-export([create_b2bua/4, relay/1, relay/2, relay_async/2, set_media/2, info/1]).
-export([hangup/2, replace_b/3, replace_leg/4, music/3, music_to_peer/2]).
-export([set_conference/2, set_conference/3]).
-export([call/2, call/3, contact/0, contact/1]).
%% helpers of the chappe_sip_b2b_* modules
-export([timer_c/1, remote_tag/1, remote_sdp/1, local_sdp/1]).
-export([destroy_quietly/2]).
-export([offers/4, offers/5, dest_bopts/2]).
-export([parties/1, codecs/1]).

-export_type([b2b/0, legs/0, target/0, dest/0, branch_opts/0, winner/0]).

%% A running call, for set_media/2 and info/1: the process that runs
%% relay/1,2 and the reference its events carry.
-type b2b() :: {pid(), reference()}.
-type legs() :: #{
    uas := chappe_sip_dialog:dialog(),
    uac := chappe_sip_dialog:dialog(),
    b2b => b2b(),
    media => chappe_sip_b2b_media:state(),
    late => true,
    requests => [request()],
    relay_info => boolean(),
    winner => winner(),
    call_ref => binary(),
    principal => #{a | b => term()},
    transfer => {chappe_sip_b2b_transfer:mode(), map()}
}.
%% Where leg B goes: a destination, a list of them, or a group of
%% OPTIONS-monitored peers (chappe_sip_peers); a list or a group is tried
%% in turn while one fails with 408, 503 or a transport error.
%% {parallel, Dests} rings them all at once.
-type target() ::
    dest() | [dest()] | {peer_group, term()} | {parallel, [dest()]}.
%% A destination: a URI, or a URI with options of its own.
-type dest() :: binary() | {binary(), branch_opts()}.
%% What one destination changes over the call's options:
%%   flow          the registered flow its INVITE goes over (the call's
%%                 flow option when absent or undefined)
%%   route_set     Route values its INVITE goes through (a binding
%%                 another node of a cluster holds: the route set of its
%%                 binding, chappe_sip:bindings/1)
%%   headers       added to its INVITE after the call's b_headers
%%   anchor_params #{a | b => map()}, merged flag by flag over the call's
%%                 anchor_params for that leg
-type branch_opts() :: #{
    flow => chappe_sip_engine:flow() | undefined,
    route_set => [binary()],
    headers => [{binary(), iodata()}],
    anchor_params => #{a | b => map()}
}.
%% The destination that answered: its URI, its branch options (#{} for a
%% bare URI) and its place in the target, from 1 (for a peer group, in the
%% candidates of the call).
-type winner() :: #{
    uri := binary(), index := pos_integer(), opts := branch_opts()
}.
%% in-dialog requests the requests option hands to the notify process
-type request() :: refer | info | message | notify | options.
-export_type([request/0]).

%% options of create_b2bua/4 that go to the B leg's UAC as they are
-define(B_UAC_OPTS, [
    proxy,
    auth,
    flow,
    call_ref,
    call_ref_header,
    related,
    follow_redirects,
    keep_uri_on_redirect,
    session_expires,
    min_se,
    session_refresher
]).

%% in-dialog events relay/2 answers
-define(RELAYED, [modify, update]).

%% A fun given as an option runs in the process that runs create_b2bua/4,
%% on its node (auth runs in the B leg's UAC process, on the same node).
%% Opts:
%%   local_sdp_b   => offer sent to B: value | fun(SdpA) (default: A's
%%                    INVITE body, the fun's argument)
%%   local_sdp_a   => answer sent to A: value | fun(SdpB) (default: SdpB);
%%                    also applied to early media SDP
%%   b_headers   => [{Name, Value}] added to the INVITE to B (a correlation
%%                  header for the far end, say); a destination's own
%%                  headers come after them
%%   from        => the From of the INVITE to B (default: A's display name
%%                  and URI, anonymous under user or header privacy). A
%%                  malformed one (chappe_sip_hdr:valid_name_addr/1) reaches
%%                  no leg: {error, badarg}, and A gets a 500 unless
%%                  pass_failure is false
%%   contact_params => #{a | b => binary()}: what follows the `>' of our
%%                  Contact on that leg: A's 2xx (a) and B's INVITE (b),
%%                  such as <<";isfocus">> for the member legs of a
%%                  conference (RFC 4579 4.2); a Contact in a_headers
%%                  replaces A's whole Contact
%%   a_headers   => [{Name, Value}] added to the final response to A, the
%%                  2xx or a failure (drachtio's responseHeaders), after
%%                  the ones proxy_response_headers copies
%%   proxy_request_headers  => [Name] | all | {all, [ExcludeName]}
%%   proxy_response_headers => [Name] | all | {all, [ExcludeName]}
%%                    (copied from B's 2xx to A's)
%%   pass_failure          => boolean (default true). false: when B fails
%%                            (its final, Timer C, a transport error, a
%%                            target that cannot be called) A is not
%%                            answered and {error, _} comes back, so the
%%                            app can try elsewhere with the same Req, Res
%%   requests              => [refer | info | message | notify | options]:
%%                            these in-dialog requests, from either leg,
%%                            go to the notify process as {chappe_sip_b2b,
%%                            Ref, {request, a | b, Method, Req, Res}};
%%                            answer them with chappe_sip_res:send/3.
%%                            Without a notify process the relay answers
%%                            them as a dialog does: REFER 603, others 200
%%   transfer              => off (default) | auto | notify. auto: a REFER from
%%                            either leg is carried out by the B2BUA
%%                            itself (chappe_sip_b2b_transfer): the
%%                            target replaces the leg that sent it, the
%%                            other leg keeps its media and sees no
%%                            re-INVITE. Needs anchored media (a REFER on
%%                            a direct call gets 488). requests' refer is
%%                            then ignored. notify: the notify process
%%                            gets {chappe_sip_b2b, Ref, {refer, Info}}
%%                            and decides with chappe_sip_b2b_transfer:
%%                            accept/2 or reject/2 (603 after
%%                            transfer_opts timeout, 10000 ms)
%%   transfer_opts         => #{policy => fun((Info) -> boolean() |
%%                            {reject, Code}), domains => [Host],
%%                            max_transfers => N}: policy decides who may
%%                            transfer where (it runs in the transfer's
%%                            process, on the call's node); without one a
%%                            target must be a sip or sips URI with a user
%%                            and no maddr, on one of domains (Host: any
%%                            port, Host:Port: that one; default this
%%                            node's listen addresses). At most
%%                            max_transfers (5) per call
%%   principal             => #{a | b => term()}: who your app
%%                            authenticated on that leg (the digest
%%                            user of A, the registered user B is, say).
%%                            An attended transfer that joins two calls
%%                            of this node needs the same principal on
%%                            the referrer's leg of both, or a policy
%%                            that allows it (RFC 3891 3); the policy
%%                            sees both as principal and
%%                            replaces_principal. A leg that a transfer
%%                            or replace_b/3 gives a new party loses its
%%                            principal
%%   relay_info            => boolean (default false): an INFO from one
%%                            leg (DTMF, RFC 6086) goes to the other, and
%%                            its final comes back
%%   pass_provisional_responses => boolean (default true)
%%   proxy, auth           => passed to the B-leg UAC (auth may be a fun
%%                            of the challenge, chappe_sip_uac:start/2)
%%   follow_redirects, keep_uri_on_redirect => passed to the B-leg UAC
%%                            (chappe_sip_uac:start/2): B's 3xx is followed
%%                            there, A never sees it
%%   session_expires, min_se, session_refresher => each leg's session timer
%%   timer_c               => Timer C on the B leg in ms (RFC 3261 16.6
%%                            step 11): how long B may ring, restarted by
%%                            each provisional (of any branch of a fork);
%%                            on expiry B is CANCELled and A gets 408
%%                            (default: the timer_c_ms config, 185000).
%%                            `timeout' is the old name.
%%   media                 => direct | anchor | fun((CallInfo) -> direct | anchor)
%%                            direct (default) passes SDP through; anchor
%%                            puts rtpengine in the media path. CallInfo:
%%                            #{req, uri, sdp, source} (source: the
%%                            caller's signalling address). An offerless
%%                            INVITE (late offer) is anchored as well: B's
%%                            offer in its 2xx and A's answer in its ACK
%%                            go through rtpengine.
%%   anchor_params         => #{a | b => map()} rtpengine flags for the SDP
%%                            sent to that leg, over the defaults (ICE and
%%                            DTLS-SRTP for a WebRTC leg, plain RTP else);
%%                            prefer_wideband => true there is the option
%%                            below for offers toward that leg (a 16 kHz
%%                            room's, chappe_sip_media:mixer_params/2)
%%   prefer_wideband       => boolean() (default false): anchored, the
%%                            call's first offer reaches rtpengine with
%%                            each audio section's Opus, G.722 and L16 at
%%                            16 kHz or more first, in the caller's order,
%%                            so a phone that lists PCMU before G.722 is
%%                            answered in wideband. The caller's own SDP
%%                            is not changed; an offer with no wideband
%%                            codec goes as it is; re-offers and moves
%%                            keep the codec their party uses. Not a
%%                            boolean: as a bad from
%%   rewrite_sdp           => fun(Leg, offer | answer, Sdp) -> Sdp | {reject, Code}
%%                            (or the older fun(Leg, Sdp) -> Sdp): every
%%                            SDP from Leg before it goes on, as the leg
%%                            sent it; relay/2 takes it over
%%   hold_music            => binary() | undefined: a media file
%%                            rtpengine can read (default undefined, no
%%                            music; anything else than undefined or a
%%                            non-empty binary is {error, {bad_option,
%%                            hold_music}} and A gets 500). On an
%%                            anchored call, while
%%                            one party holds by its own offer and the
%%                            other does not, rtpengine plays it to the
%%                            other party, from its answer to the hold,
%%                            looped; a hold sent as a=inactive reaches
%%                            that party as a=sendonly. The music stops
%%                            before the resume goes on, when the call
%%                            ends and while a party changes (replace_b/3,
%%                            replace_leg/4, a transfer), and follows the
%%                            call again after the change. None goes to a
%%                            conference (see conference). A refused hold
%%                            or resume changes nothing. The notify
%%                            process gets {music, Leg, on | off}, and
%%                            {music_failed, Leg, Why} when rtpengine
%%                            refuses the file; the hold goes through
%%                            either way. Without it the SDP of a hold
%%                            passes as before
%%   conference            => boolean() (default false): B is a
%%                            conference (a mixer room). No music ever goes
%%                            to a conference, as every member would hear
%%                            it: a hold toward it passes as without
%%                            hold_music, and music/3 toward it is
%%                            {error, conference}. A party whose Contact
%%                            says isfocus (RFC 4579 4.2: A's INVITE, B's
%%                            2xx) is one without the option; see also
%%                            set_conference/3. Not a boolean: as a bad
%%                            from
%%   t38                   => passthrough (default) | reject | gateway | force
%%                            | #{mode => ..., immediate => boolean(),
%%                                fallback => boolean(), flags => [atom()]}:
%%                            T.38 fax relay and rtpengine T.38/G.711
%%                            gateway policy (see chappe_sip_b2b_t38).
%%   notify                => pid(): gets {chappe_sip_b2b, Ref, Event}.
%%                            While B rings it also gets, per branch:
%%                            {b_request, #{call_id, uri, method, cseq,
%%                            uac}} each time B's INVITE goes out (uac:
%%                            the chappe_sip_uac:uac_ref() to CANCEL it
%%                            with chappe_sip_uac:cancel/1,2), {b_early,
%%                            Dialog} for each early dialog B forms, and
%%                            {b_provisional, Msg} for each 1xx
%%                            (chappe_sip_msg:msg())
%%   peer_policy           => priority | round_robin | weighted, for a
%%                            {peer_group, G} target (default priority)
%%   call_ref              => binary(): the call this B2BUA serves
%%                            (chappe_sip_call), for a ref an upstream node
%%                            gave; default the request's
%%                            (chappe_sip_req:call_ref/1). It goes to B as
%%                            X-Chappe-Call (unless b_headers carries one,
%%                            or call_ref_header is false), in both legs'
%%                            call records and in HEP, and finds the call
%%                            with chappe_sip:calls/1. A's own
%%                            X-Chappe-Call is never copied to B. Not a
%%                            token of 1 to 128 characters: as a bad from
%%   call_ref_header       => boolean() (default true)
%%   related               => binary(): the call_ref of the call a transfer
%%                            brought this one from, in the call records
%%   privacy               => true | #{session => boolean()}: act as an
%%                            RFC 3323 privacy service for A's Privacy
%%                            header (see chappe_sip_b2b_hdr:privacy/2).
%%                            A critical level it cannot apply (session,
%%                            unless session => true says the app
%%                            anonymizes the media, or an unknown token)
%%                            gets 500 before B is called, and
%%                            {error, {privacy, Unsupported}} is returned.
%% The result also carries b2b (the handle of set_media/2 and info/1, the
%% reference in its events), the media state relay/1,2 continues with,
%% winner, the destination that answered (winner()), and call_ref. The media fun's
%% CallInfo uri is the first destination's.
-spec create_b2bua(chappe_sip_req:req(), chappe_sip_res:res(), target(), map()) ->
    {ok, legs()} | {error, term()}.
create_b2bua(Req, Res, Uri, Opts) ->
    case
        chappe_sip_b2b_hdr:valid_from(Opts) andalso
            chappe_sip_call:valid_opts(Opts) andalso
            chappe_sip_b2b_transfer:valid(Opts) andalso
            valid_prack_opts(Opts) andalso
            is_boolean(maps:get(conference, Opts, false)) andalso
            is_boolean(maps:get(prefer_wideband, Opts, false))
    of
        true -> check_music(Req, Res, Uri, Opts);
        false -> chappe_sip_b2b_fork:refuse(Res, badarg, Opts)
    end.

valid_prack_opts(Opts) ->
    valid_pos_opt(max_reliable_provisionals, Opts) andalso
        valid_pos_opt(prack_timeout, Opts) andalso
        valid_owner_opt(Opts).

valid_pos_opt(Key, Opts) ->
    case maps:find(Key, Opts) of
        error -> true;
        {ok, N} when is_integer(N), N > 0 -> true;
        _ -> false
    end.

valid_owner_opt(Opts) ->
    case maps:find(owner, Opts) of
        error -> true;
        {ok, Pid} when is_pid(Pid) -> true;
        _ -> false
    end.

check_music(Req, Res, Uri, Opts) ->
    case chappe_sip_b2b_music:valid(Opts) of
        true ->
            check_t38(Req, Res, Uri, Opts);
        false ->
            chappe_sip_b2b_fork:refuse(Res, {bad_option, hold_music}, Opts)
    end.

check_t38(Req, Res, Uri, Opts) ->
    case chappe_sip_b2b_t38:valid(Opts) of
        true ->
            check_privacy(Req, Res, Uri, with_call_ref(Req, Opts));
        false ->
            chappe_sip_b2b_fork:refuse(Res, {bad_option, t38}, Opts)
    end.

%% the call the B2BUA serves: the app's call_ref, else the request's
with_call_ref(_Req, #{call_ref := _} = Opts) ->
    Opts;
with_call_ref(Req, Opts) ->
    case chappe_sip_req:call_ref(Req) of
        undefined -> Opts#{call_ref => chappe_sip_call:new_ref()};
        Ref -> Opts#{call_ref => Ref}
    end.

check_privacy(Req, Res, Uri, Opts) ->
    case chappe_sip_b2b_hdr:privacy_unsupported(Req, Opts) of
        [] ->
            start_b2bua(Req, Res, Uri, Opts);
        Unsupported ->
            %% RFC 3323 5: fail the request, naming what could not be done
            _ = chappe_sip_res:send(Res, 500, #{
                reason => chappe_sip_b2b_hdr:privacy_failure(Unsupported)
            }),
            {error, {privacy, Unsupported}}
    end.

start_b2bua(Req, Res, Target, Opts) ->
    case chappe_sip_b2b_fork:targets(Target, Opts) of
        {_Fork, []} ->
            _ = chappe_sip_res:send(Res, 503, #{
                reason => <<"Service Unavailable">>
            }),
            {error, none_up};
        {Fork, [First | _] = Dests} ->
            Ref = make_ref(),
            #{call_ref := CallRef} = Opts,
            M = chappe_sip_b2b_media:new(
                media_init(Req, First, Ref, Opts), Opts
            ),
            %% the call is found by its call_ref while it rings, and while
            %% the relay carries it
            ok = chappe_sip_b2b_media:serve(M),
            Result =
                case chappe_sip_b2b_media:start(M) of
                    {ok, M1} ->
                        offer_b(Req, Res, {Fork, Dests}, Opts, M1);
                    {error, Why} ->
                        _ = chappe_sip_res:send(Res, 500, #{
                            reason => <<"Server Internal Error">>
                        }),
                        {error, {media, Why}}
                end,
            case Result of
                {ok, _} -> ok;
                {error, _} -> chappe_sip_call:leave(CallRef, b2b)
            end,
            Result
    end.

media_init(Req, #{uri := Uri} = First, Ref, Opts) ->
    Sdp = chappe_sip_req:body(Req),
    Info = #{
        req => Req,
        uri => Uri,
        sdp => Sdp,
        source => chappe_sip_req:source_ip(Req)
    },
    Mode =
        case maps:get(media, Opts, direct) of
            F when is_function(F, 1) -> F(Info);
            Mode0 -> Mode0
        end,
    #{
        mode => Mode,
        call_id => chappe_sip_req:call_id(Req),
        a_tag => chappe_sip_req:from_tag(Req),
        a_webrtc => Sdp =/= <<>> andalso chappe_sip_sdp:webrtc(Sdp),
        %% a conference focus calling (RFC 4579 4.2) gets no music
        a_focus => chappe_sip_msg:focus(chappe_sip_req:msg(Req)),
        b_webrtc => webrtc(First, Opts),
        ref => Ref,
        call_ref => maps:get(call_ref, Opts),
        related => maps:get(related, Opts, undefined)
    }.

%% a destination over a WebSocket (its URI or its flow) is a browser:
%% WebRTC media
webrtc(#{uri := Uri, opts := BranchOpts}, Opts) ->
    Flow =
        case BranchOpts of
            #{flow := F} when F =/= undefined -> F;
            _ -> maps:get(flow, Opts, undefined)
        end,
    ws_uri(Uri) orelse is_integer(Flow).

%% the media side of a destination: its WebRTC flag and its anchor params
%% merged flag by flag over the call's
profile(#{opts := BranchOpts} = Dest, Opts) ->
    Params = maps:fold(
        fun(Leg, P, Acc) ->
            Acc#{Leg => maps:merge(maps:get(Leg, Acc, #{}), P)}
        end,
        maps:get(anchor_params, Opts, #{}),
        maps:get(anchor_params, BranchOpts, #{})
    ),
    #{webrtc => webrtc(Dest, Opts), params => Params}.

ws_uri(Uri) when not is_binary(Uri) ->
    false;
ws_uri(Uri) ->
    case chappe_sip_uri:parse(Uri) of
        {ok, #{params := #{<<"transport">> := T}}} when is_binary(T) ->
            lists:member(string:lowercase(T), [<<"ws">>, <<"wss">>]);
        _ ->
            false
    end.

%% the offer to B: A's (or local_sdp_b) through the hook and the anchor,
%% one per media profile of the destinations
offer_b(Req, Res, {Fork, Dests}, Opts, M) ->
    SdpA = chappe_sip_req:body(Req),
    Offer = iolist_to_binary(
        case maps:get(local_sdp_b, Opts, SdpA) of
            F when is_function(F, 1) -> F(SdpA);
            Sdp -> Sdp
        end
    ),
    case offers(Offer, Dests, Opts, M) of
        {ok, Dests1, M1} ->
            start_b(Req, Res, {Fork, Dests1}, Opts, Offer =:= <<>>, M1);
        {reject, Code} ->
            offer_rejected(Res, Code, M);
        {reject, Code, offered} ->
            offer_rejected(Res, Code, M)
    end.

offer_rejected(Res, Code, M) ->
    _ = chappe_sip_b2b_media:stop(M),
    _ = chappe_sip_res:send(Res, Code, #{}),
    {error, {rejected, Code}}.

%% Each destination with its media side (profile) and the SDP it gets
%% from rtpengine's offer of Offer (sdp).
-spec offers(
    binary(),
    [chappe_sip_b2b_fork:dest()],
    map(),
    chappe_sip_b2b_media:state()
) ->
    {ok, [chappe_sip_b2b_fork:dest()], chappe_sip_b2b_media:state()}
    | {reject, 300..699}
    | {reject, 300..699, offered}.
offers(Offer, Dests, Opts, M) ->
    offers(Offer, Dests, Opts, M, none).

%% offers/4 keeping A's codec as Keep says (a move,
%% chappe_sip_b2b_media:offer/4).
-spec offers(
    binary(),
    [chappe_sip_b2b_fork:dest()],
    map(),
    chappe_sip_b2b_media:state(),
    chappe_sip_b2b_media:keep()
) ->
    {ok, [chappe_sip_b2b_fork:dest()], chappe_sip_b2b_media:state()}
    | {reject, 300..699}
    | {reject, 300..699, offered}.
offers(Offer, Dests, Opts, M, Keep) ->
    Profiles = [profile(D, Opts) || D <- Dests],
    case chappe_sip_b2b_media:fork_offer(Offer, Profiles, M, Keep) of
        {ok, Offers, M1} ->
            {ok,
                lists:zipwith(
                    fun(D, {P, Sdp}) -> D#{profile => P, sdp => Sdp} end,
                    Dests,
                    Offers
                ),
                M1};
        Rej ->
            Rej
    end.

start_b(Req, Res, {Fork, Dests}, Opts, LateOffer, M) ->
    Worker = self(),
    %% A's X-Chappe-Call names A's upstream call, not this one: B gets the
    %% call's own (from the UAC, unless b_headers carries one)
    ReqHeaders =
        not_call_ref(chappe_sip_b2b_hdr:proxy_request_headers(Req, Opts)) ++
            maps:get(b_headers, Opts, []),
    ARel = rel100(Req),
    %% a late offer: B's 2xx carries the offer, and its ACK must wait for
    %% A's answer (in A's ACK, see chappe_sip_b2b_relay)
    Late = [{no_ack, true} || LateOffer],
    BOpts0 = maps:merge(maps:from_list(Late), #{
        from => chappe_sip_b2b_hdr:b_from(Req, Opts),
        headers => ReqHeaders,
        notify => Worker,
        owner => Worker,
        handled_events => handled(Opts),
        report_answer => true
    }),
    %% B may send reliable 1xx only if A can take them on its own leg;
    %% hold B-side PRACK until the B2BUA accepts the provisional into its
    %% bounded relay queue so an overflowing 1xx is never acknowledged
    BOpts1 =
        case ARel of
            none -> BOpts0;
            _ -> BOpts0#{rel100 => supported, prack_mode => manual}
        end,
    %% flow' lets the B-leg originate over a registered flow (a WS or an
    %% RFC 5626 TCP/TLS/UDP one)
    %% the call records of the two legs name each other
    ACdr = chappe_sip_cdr:relabel(Req, b2b_a),
    ok = chappe_sip_cdr:update(ACdr, maps:with([call_ref, related], Opts)),
    BOpts = maps:merge(
        BOpts1#{
            cdr => #{role => b2b_b, link => ACdr},
            contact_params => leg_contact_params(b, Opts)
        },
        maps:with(?B_UAC_OPTS, Opts)
    ),
    W = init_wait(Fork, Req, Res, Opts, BOpts, ARel, M),
    Dests1 = [D#{bopts => dest_bopts(D, BOpts)} || D <- Dests],
    case Fork of
        serial ->
            attempt(Dests1, W);
        parallel ->
            fork_next(
                chappe_sip_b2b_fork:start(
                    Dests1, chappe_sip_b2b_fork:ringing(W)
                )
            )
    end.

init_wait(Fork, Req, Res, Opts, BOpts, ARel, M) ->
    %% pre-choose the A-leg dialog tag so relayed provisionals and the
    %% final 2xx share one To-tag (otherwise nta auto-tags the first
    %% provisional and the leg tag never matches); an earlier attempt on
    %% this request (a hunt) chose it already
    A = a_side(Res),
    ATag = maps:get(atag, A, chappe_sip_dialog:gen_tag()),
    W0 = #{
        fork => Fork,
        timer_c => timer_c(Opts),
        req => Req,
        res => Res,
        opts => Opts,
        bopts => BOpts,
        atag => ATag,
        arel => ARel,
        %% a reliable 1xx to A not PRACKed yet: {true, CarriedSdp}
        prack_wait => false,
        prack_deadline => undefined,
        prack_timeout => prack_timeout(Opts),
        queue => queue:new(),
        queue_len => 0,
        max_queue => max_reliable_provisionals(Opts),
        branch_mons => #{},
        owner_mon => monitor_owner(Opts),
        media => M,
        %% an UPDATE relayed in the early dialogs, waiting for its answer
        early_up => undefined,
        %% the finals of the branches that failed, in reverse arrival order
        finals => []
    },
    maps:merge(W0, maps:with([aleg, acseq], A)).

not_call_ref(Hdrs) ->
    Name = chappe_sip_lib:lower(chappe_sip_call:header()),
    [{N, V} || {N, V} <- Hdrs, chappe_sip_lib:lower(N) =/= Name].

%% The UAC options of a destination: its offer, its flow, and its headers
%% after the call's.
-spec dest_bopts(chappe_sip_b2b_fork:dest(), map()) -> map().
dest_bopts(#{opts := BranchOpts, sdp := Sdp}, #{headers := Hdrs} = BOpts) ->
    B1 = BOpts#{
        local_sdp => Sdp,
        headers := Hdrs ++ maps:get(headers, BranchOpts, [])
    },
    B2 =
        case BranchOpts of
            #{route_set := [_ | _] = RS} -> B1#{route_set => RS};
            _ -> B1
        end,
    case BranchOpts of
        #{flow := Flow} when Flow =/= undefined -> B2#{flow => Flow};
        _ -> B2
    end.

%% Call the next target. Timer C: B may ring as long as it keeps sending
%% provisionals, each one restarting the timer.
attempt([#{uri := Uri, bopts := BOpts} = Dest | Rest], W0) ->
    W = chappe_sip_b2b_fork:clear_queue(W0),
    case chappe_sip_uac:start(Uri, BOpts) of
        {ok, BRef} ->
            W1 = chappe_sip_b2b_fork:monitor_branch(
                BRef, chappe_sip_b2b_fork:ringing(W)
            ),
            b2b_wait(W1#{
                bref => BRef,
                branches => #{BRef => chappe_sip_b2b_fork:branch(Dest)},
                rest => Rest
            });
        {error, _} when Rest =/= [] ->
            attempt(Rest, W);
        {error, Reason} ->
            %% the last target could not even be called: A gets its answer
            %% now (unless pass_failure is false), not the engine's 500
            chappe_sip_b2b_fork:fail(Reason, W)
    end.

%% a fork goes on while a branch rings (see chappe_sip_b2b_fork)
fork_next({wait, W}) -> b2b_wait(W);
fork_next({failed, Error, W}) -> chappe_sip_b2b_fork:fail(Error, W).

%% the in-dialog events each leg leaves to its owner (the relay); a call
%% that carries transfers takes its REFERs
handled(Opts) ->
    Refer = [refer || chappe_sip_b2b_transfer:mode(Opts) =/= off],
    chappe_sip_b2b_requests:handled(
        maps:get(requests, Opts, []) ++ Refer, maps:get(relay_info, Opts, false)
    ).

st_opts() -> [session_expires, min_se, session_refresher].

%% Timer C of Opts (timer_c, or its old name timeout), in ms.
-spec timer_c(map()) -> pos_integer().
timer_c(Opts) ->
    case maps:get(timer_c, Opts, maps:get(timeout, Opts, undefined)) of
        T when is_integer(T), T > 0 -> T;
        _ -> chappe_sip_config:get(timer_c_ms)
    end.

%% a provisional other than 100 restarts Timer C (RFC 3261 16.7 step 2)
restart_timer_c(BMsg, #{timer_c := TimerC} = W) ->
    case chappe_sip_msg:status(BMsg) of
        100 ->
            W;
        _ ->
            W#{deadline := erlang:monotonic_time(millisecond) + TimerC}
    end.

max_reliable_provisionals(Opts) ->
    maps:get(
        max_reliable_provisionals,
        Opts,
        chappe_sip_config:get(b2b_max_reliable_provisionals)
    ).

prack_timeout(Opts) ->
    maps:get(
        prack_timeout, Opts, chappe_sip_config:get(b2b_prack_timeout_ms)
    ).

monitor_owner(#{owner := Pid}) when is_pid(Pid), Pid =/= self() ->
    erlang:monitor(process, Pid);
monitor_owner(_Opts) ->
    undefined.

wait_timeout(#{deadline := Deadline, prack_deadline := undefined}) ->
    max(0, Deadline - erlang:monotonic_time(millisecond));
wait_timeout(#{deadline := Deadline, prack_deadline := PrackDeadline}) ->
    max(0, min(Deadline, PrackDeadline) - erlang:monotonic_time(millisecond)).

b2b_wait(
    #{
        res := Res,
        branches := Branches,
        branch_mons := BranchMons,
        owner_mon := OwnerMon
    } = W
) ->
    keep_a_side(W),
    ATxn = chappe_sip_res:req_txn(Res),
    ALeg = maps:get(aleg, W, none),
    receive
        {chappe_sip_uac, BRef, Event} when is_map_key(BRef, Branches) ->
            b_event(BRef, Event, W);
        {'DOWN', OwnerMon, process, _Pid, _Reason} when
            OwnerMon =/= undefined
        ->
            abort_b2b(owner_down, 487, <<"Request Terminated">>, W);
        {'DOWN', Mon, process, _Pid, Reason} when is_map_key(Mon, BranchMons) ->
            branch_down(Mon, Reason, W);
        {'DOWN', Mon, process, _Pid, Reason} ->
            case chappe_sip_b2b_early:down(Mon, Reason, W) of
                {matched, W1} -> b2b_wait(W1);
                {ignore, W1} -> b2b_wait(W1)
            end;
        {chappe_sip_dialog, BEarly, update, UReq, URes} ->
            %% an UPDATE in an early dialog of B (of a branch, when forking)
            b2b_wait(
                chappe_sip_b2b_early:b_update(UReq, URes, W#{bearly := BEarly})
            );
        {chappe_sip_indialog, ALeg, TxnH, _Meta, Raw} ->
            b2b_wait(chappe_sip_b2b_early:a_request(TxnH, Raw, W));
        {chappe_sip_op, ALeg, _} ->
            b2b_wait(W);
        {chappe_sip_b2b_early, ERef, Result} ->
            b2b_wait(chappe_sip_b2b_early:result(ERef, Result, W));
        {chappe_sip_response, TxnH, #{status := St}, Raw} when
            map_get(early_up, W) =/= undefined
        ->
            b2b_wait(chappe_sip_b2b_early:a_response(TxnH, St, Raw, W));
        {chappe_sip_prack, ATxn, _Raw} ->
            %% A acknowledged our reliable 1xx: the next one may go, or the
            %% 2xx that waited for it
            pracked(W#{prack_wait := false, prack_deadline := undefined});
        {chappe_sip_prack, ATxn, _Raw, PrackH} ->
            %% an offer in A's PRACK (RFC 3262 5) is not carried to a
            %% ringing B: refuse it, the 1xx is acknowledged all the same
            _ = chappe_sip_res:send(
                chappe_sip_res:prack_res(Res, PrackH), 488, #{}
            ),
            pracked(W#{prack_wait := false, prack_deadline := undefined});
        {chappe_sip_cancel, ATxn, CancelReq} ->
            cancel_a(CancelReq, W)
    after wait_timeout(W) ->
        on_wait_timeout(W)
    end.

cancel_a(CancelReq, #{res := Res} = W) ->
    %% RFC 3326 2: the CANCEL to B carries A's Reason
    cancel_b(W, chappe_sip_b2b_hdr:reason_headers(CancelReq)),
    _ = chappe_sip_b2b_early:cleanup(
        chappe_sip_b2b_fork:demonitor_all(chappe_sip_b2b_fork:clear_queue(W))
    ),
    ok = chappe_sip_b2b_hunt:erase(chappe_sip_res:req_txn(Res)),
    _ = chappe_sip_res:send(Res, 487, #{reason => <<"Request Terminated">>}),
    _ = chappe_sip_b2b_media:stop(maps:get(media, W)),
    {error, cancelled}.

on_wait_timeout(#{prack_deadline := PD, queue_len := Len} = W) when
    is_integer(PD)
->
    case erlang:monotonic_time(millisecond) >= PD of
        true ->
            chappe_sip_metrics:b2b_overflow(prack_timeout),
            notify({b_prack_timeout, #{queued => Len}}, W),
            abort_b2b(prack_timeout, 504, <<"Server Time-out">>, W);
        false ->
            abort_b2b(timeout, 408, <<"Request Timeout">>, W)
    end;
on_wait_timeout(W) ->
    abort_b2b(timeout, 408, <<"Request Timeout">>, W).

abort_b2b(Reason, Status, Phrase, #{res := Res, opts := Opts} = W) ->
    cancel_b(W, []),
    _ = chappe_sip_b2b_early:cleanup(
        chappe_sip_b2b_fork:demonitor_all(chappe_sip_b2b_fork:clear_queue(W))
    ),
    _ =
        maps:get(pass_failure, Opts, true) andalso
            chappe_sip_res:send(Res, Status, #{reason => Phrase}),
    _ = chappe_sip_b2b_media:stop(maps:get(media, W)),
    {error, Reason}.

branch_down(Mon, Reason, #{branch_mons := Mons, branches := Bs} = W0) ->
    {BRef, Mons1} = maps:take(Mon, Mons),
    W1 = W0#{branch_mons := Mons1},
    case is_map_key(BRef, Bs) of
        true -> b_failed(BRef, {uac_down, Reason}, W1);
        false -> b2b_wait(W1)
    end.

%% an event of the UAC of a branch; the notify process hears of B's
%% INVITE, its early dialogs and its provisionals (drachtio's cbRequest,
%% cbProvisional and cbFinalizedUac)
b_event(BRef, {request_sent, Info}, W) ->
    notify({b_request, Info#{uac => BRef}}, W),
    b2b_wait(W);
b_event(_BRef, {early_dialog, D}, W) ->
    %% an UPDATE in it goes to A's early dialog (RFC 3311); the 2xx hands
    %% over the same dialog
    notify({b_early, D}, W),
    b2b_wait(W#{bearly := D});
b_event(BRef, {provisional, BMsg}, W) ->
    notify({b_provisional, BMsg}, W),
    W1 = chappe_sip_b2b_fork:sdp(BRef, BMsg, restart_timer_c(BMsg, W)),
    case provisional(BRef, BMsg, W1) of
        {ok, W2} ->
            maybe_prack_b(BRef, BMsg, W2),
            b2b_wait(W2);
        {overflow, #{queue_len := Len, max_queue := Max} = W2} ->
            chappe_sip_metrics:b2b_overflow(reliable_provisional),
            notify(
                {b_provisional_overflow, #{queued => Len, limit => Max}}, W2
            ),
            abort_b2b(
                reliable_provisional_overflow,
                500,
                <<"Server Internal Error">>,
                W2
            )
    end;
b_event(BRef, {answer, BMsg}, W) ->
    b2b_wait(
        chappe_sip_b2b_fork:answer(
            BRef, BMsg, chappe_sip_b2b_fork:sdp(BRef, BMsg, W)
        )
    );
b_event(BRef, {ok, BDialog}, W) ->
    answered(chappe_sip_b2b_fork:won(BRef, BDialog, W));
b_event(BRef, {error, SipError}, W) ->
    b_failed(BRef, SipError, W);
b_event(_BRef, _Other, W) ->
    b2b_wait(W).

notify(Ev, #{media := M}) ->
    chappe_sip_b2b_media:event(Ev, M).

%% B answered after all: its dialog is torn down, not cancelled
cancel_b(#{ready := BDialog}, Hdrs) when BDialog =/= undefined ->
    _ = chappe_sip_dialog:destroy(BDialog, #{headers => Hdrs}),
    ok;
cancel_b(#{fork := serial, bref := BRef}, Hdrs) ->
    chappe_sip_uac:cancel(BRef, #{headers => Hdrs});
cancel_b(W, Hdrs) ->
    chappe_sip_b2b_fork:cancel(W, Hdrs).

%% RFC 3262 3: a 2xx waits for the PRACK of a reliable 1xx carrying SDP;
%% once a final response is ready, queued provisionals are discarded and
%% never relayed after the 2xx.
answered(#{prack_wait := {true, true}} = W) ->
    b2b_wait(chappe_sip_b2b_fork:clear_queue(W));
answered(#{ready := BDialog} = W) ->
    W1 = chappe_sip_b2b_early:cleanup(
        chappe_sip_b2b_fork:demonitor_all(chappe_sip_b2b_fork:clear_queue(W))
    ),
    answer_a(W1, BDialog).

pracked(#{ready := BDialog} = W) when BDialog =/= undefined ->
    answered(W);
pracked(#{queue := Q, queue_len := Len, branches := Bs} = W) when Len > 0 ->
    {{value, {BRef, Next}}, Rest} = queue:out(Q),
    W1 = W#{queue := Rest, queue_len := Len - 1},
    case is_map_key(BRef, Bs) of
        true ->
            b2b_wait(
                send_provisional(Next, chappe_sip_b2b_fork:media(BRef, W1))
            );
        false ->
            pracked(W1)
    end;
pracked(W) ->
    b2b_wait(W).

%% B may hang up the moment it has our ACK, before A is answered: A still
%% gets the 2xx, and relay/2 then passes B's BYE (and its Reason) on
answer_a(W0, BDialog) ->
    %% the call goes on with the flags of the branch that answered
    #{opts := Opts, media := M0} =
        W = chappe_sip_b2b_fork:media(maps:get(bref, W0), W0),
    SdpBAnswer =
        case remote_sdp(BDialog) of
            <<>> -> maps:get(b_sdp, W);
            Sdp -> Sdp
        end,
    M = focus_b(
        maps:get(answer, W, undefined),
        chappe_sip_b2b_media:set_tag(b, remote_tag(BDialog), M0)
    ),
    case b_sdp_to_a(W, SdpBAnswer, M) of
        {ok, Out, M1} ->
            create_a(W#{media := M1}, BDialog, compute_sdp_a(Opts, Out));
        {reject, Code} ->
            _ = destroy_quietly(BDialog, []),
            _ = chappe_sip_b2b_media:stop(M),
            _ = chappe_sip_res:send(maps:get(res, W), Code, #{}),
            {error, {rejected, Code}}
    end.

%% B answered as a conference focus (isfocus in its 2xx Contact, RFC 4579
%% 4.2): it gets no music
focus_b(undefined, M) ->
    M;
focus_b(Answer, M) ->
    case chappe_sip_msg:focus(Answer) of
        true -> chappe_sip_b2b_music:mark(b, true, M);
        false -> M
    end.

%% B's SDP in its 2xx: the answer to A's offer, or, for a late offer, B's
%% own offer
b_sdp_to_a(#{bopts := #{no_ack := true}}, Sdp, M) ->
    chappe_sip_b2b_media:offer(b, Sdp, M);
b_sdp_to_a(#{fork := parallel}, Sdp, M) ->
    chappe_sip_b2b_media:final_answer(b, Sdp, M);
b_sdp_to_a(_W, Sdp, M) ->
    chappe_sip_b2b_media:answer(b, Sdp, M).

late(#{bopts := #{no_ack := true}}) -> true;
late(_W) -> false.

create_a(
    #{req := Req, res := Res, opts := Opts, atag := ATag, media := M} = W,
    BDialog,
    SdpAAnswer
) ->
    RespHeaders = chappe_sip_b2b_hdr:proxy_response_headers(
        maps:get(answer, W), Opts
    ),
    UasOpts0 = maps:merge(maps:with(st_opts(), Opts), #{
        local_sdp => SdpAAnswer,
        headers => RespHeaders ++ maps:get(a_headers, Opts, []),
        local_tag => ATag,
        contact_params => leg_contact_params(a, Opts),
        owner => self(),
        handled_events => handled(Opts),
        call_ref => maps:get(call_ref, Opts)
    }),
    %% A's early leg becomes its dialog, past the CSeq numbers it used
    UasOpts1 =
        case W of
            #{aleg := Leg, acseq := N} when is_integer(Leg) ->
                UasOpts0#{leg => Leg, cseq => max(1, N)};
            _ ->
                UasOpts0
        end,
    UasOpts = nat_flow(Req, UasOpts1),
    Winner = chappe_sip_b2b_fork:winner(W),
    case chappe_sip_dialog:create_uas(Req, Res, UasOpts) of
        {ok, ADialog} ->
            ok = chappe_sip_b2b_hunt:erase(chappe_sip_res:req_txn(Res)),
            Legs = #{
                uas => ADialog,
                uac => BDialog,
                b2b => {self(), maps:get(ref, M)},
                media => M,
                requests => maps:get(requests, Opts, []),
                relay_info => maps:get(relay_info, Opts, false),
                transfer => {
                    chappe_sip_b2b_transfer:mode(Opts),
                    maps:get(transfer_opts, Opts, #{})
                },
                winner => Winner,
                call_ref => maps:get(call_ref, Opts),
                principal => maps:get(principal, Opts, #{})
            },
            {ok, maps:merge(Legs, maps:from_list([{late, true} || late(W)]))};
        {error, Reason} ->
            ok = chappe_sip_b2b_hunt:erase(chappe_sip_res:req_txn(Res)),
            %% B may be gone already
            _ = destroy_quietly(BDialog, []),
            _ = chappe_sip_b2b_media:stop(M),
            {error, Reason}
    end.

leg_contact_params(Leg, Opts) ->
    maps:get(Leg, maps:get(contact_params, Opts, #{}), <<>>).

%% A's To-tag and early leg, kept in chappe_sip_b2b_hunt across the
%% create_b2bua/4 calls of a hunt (pass_failure => false), so the 1xx a
%% first target made A see and the 2xx of a later one share a dialog.
a_side(Res) ->
    chappe_sip_b2b_hunt:get(chappe_sip_res:req_txn(Res)).

keep_a_side(#{res := Res} = W) ->
    chappe_sip_b2b_hunt:put(
        chappe_sip_res:req_txn(Res), maps:with([atag, aleg, acseq], W)
    ).

%% A caller behind a NAT sends a Contact it cannot be reached at: the
%% requests of its dialog (our re-INVITE, BYE) go to where its INVITE came
%% from instead (RFC 3581, Kamailio's fix_nated_contact)
nat_flow(Req, Opts) ->
    Flow = chappe_sip_flow:received_flow(chappe_sip_req:meta(Req)),
    case chappe_sip_flow:nated(chappe_sip_req:get(<<"contact">>, Req), Flow) of
        true -> Opts#{flow => Flow};
        false -> Opts
    end.

%% Tear a leg down (with Hdrs on its BYE), whether or not it is still
%% there.
-spec destroy_quietly(chappe_sip_dialog:dialog(), [{binary(), iodata()}]) ->
    ok | {error, term()}.
destroy_quietly(Dialog, Hdrs) ->
    try chappe_sip_dialog:destroy(Dialog, #{headers => Hdrs}) of
        R -> R
    catch
        exit:_ -> ok
    end.

%% A list or a peer group moves on to its next target on 408, 503 or a
%% failure below SIP (RFC 3263 4.3 treats a 503 the same way). A fork
%% waits for its last branch, or a 6xx (RFC 3261 16.7 step 5), then
%% answers A with the best final (16.7 step 6).
b_failed(BRef, SipError, #{fork := serial, rest := [_ | _] = Rest} = W0) ->
    W = chappe_sip_b2b_fork:demonitor_branch(BRef, W0),
    case chappe_sip_b2b_fork:failover(SipError) of
        true -> attempt(Rest, W);
        false -> chappe_sip_b2b_fork:fail(SipError, W)
    end;
b_failed(BRef, SipError, #{fork := serial} = W) ->
    chappe_sip_b2b_fork:fail(
        SipError, chappe_sip_b2b_fork:demonitor_branch(BRef, W)
    );
b_failed(BRef, SipError, W) ->
    fork_next(chappe_sip_b2b_fork:failed(BRef, SipError, W)).

%% ---- provisionals ----

provisional(
    BRef,
    BMsg,
    #{opts := Opts, queue := Q, queue_len := Len, max_queue := Max} = W
) ->
    case
        maps:get(pass_provisional_responses, Opts, true) andalso
            chappe_sip_msg:status(BMsg) =/= 100
    of
        false ->
            % never relay 100 Trying
            {ok, W};
        true ->
            case {reliable(BMsg, W), maps:get(prack_wait, W)} of
                {true, {true, _}} when Len < Max ->
                    %% RFC 3262 3: one unacknowledged reliable 1xx at a time
                    {ok, W#{
                        queue := queue:in({BRef, BMsg}, Q),
                        queue_len := Len + 1
                    }};
                {true, {true, _}} ->
                    {overflow, W};
                _ ->
                    {ok,
                        send_provisional(
                            BMsg, chappe_sip_b2b_fork:media(BRef, W)
                        )}
            end
    end.

%% A gets a reliable 1xx when it requires 100rel, or supports it and B's
%% was reliable (RFC 3262 3)
reliable(_BMsg, #{arel := require}) ->
    true;
reliable(BMsg, #{arel := supported}) ->
    chappe_sip_msg:get(<<"rseq">>, BMsg) =/= undefined;
reliable(_BMsg, _W) ->
    false.

maybe_prack_b(_BRef, _BMsg, #{arel := none}) ->
    ok;
maybe_prack_b(BRef, BMsg, _W) ->
    case
        chappe_sip_uac_early:reliable_rseq(chappe_sip_msg:status(BMsg), BMsg)
    of
        undefined ->
            ok;
        RSeq ->
            chappe_sip_uac:prack(BRef, chappe_sip_msg:to_tag(BMsg), RSeq)
    end.

%% relay B's 1xx to A under the pre-chosen tag, with its body (early media)
send_provisional(BMsg, #{req := Req, res := Res, atag := ATag} = W0) ->
    Status = chappe_sip_msg:status(BMsg),
    Reason = default_reason(chappe_sip_msg:reason(BMsg)),
    {CT, Body, W} = early_body(BMsg, W0),
    Reliable = reliable(BMsg, W),
    %% every relayed 1xx carries A's To-tag, so it establishes an early
    %% dialog and needs our Contact (RFC 3261 12.1.1)
    Hdrs = CT ++ [{<<"Contact">>, contact(Req)}],
    %% A's early leg exists before the 1xx leaves, so an UPDATE A sends as
    %% soon as it has it finds the leg (RFC 3311 5.1)
    W1 = chappe_sip_b2b_early:leg(W),
    _ = chappe_sip_res:send(Res, Status, #{
        reason => Reason,
        headers => Hdrs,
        body => Body,
        to_tag => ATag,
        reliable => Reliable
    }),
    case Reliable of
        true ->
            PrackDeadline =
                erlang:monotonic_time(millisecond) +
                    maps:get(prack_timeout, W1),
            W1#{
                prack_wait := {true, Body =/= <<>>},
                prack_deadline := PrackDeadline
            };
        false ->
            W1
    end.

%% early media SDP goes through the hook and the anchor as B's answer; a
%% hook refusing it leaves the 1xx without a body
early_body(BMsg, #{opts := Opts, media := M0} = W) ->
    case
        {
            chappe_sip_msg:body(BMsg),
            chappe_sip_msg:get(<<"content-type">>, BMsg)
        }
    of
        {<<>>, _} ->
            {[], <<>>, W};
        {Body, CT} ->
            case chappe_sip_multipart:extract_sdp(BMsg) of
                {ok, Sdp} ->
                    M = chappe_sip_b2b_media:set_tag(
                        b, chappe_sip_msg:to_tag(BMsg), M0
                    ),
                    case chappe_sip_b2b_media:answer(b, Sdp, M) of
                        {ok, Out, M1} ->
                            Early = iolist_to_binary(compute_sdp_a(Opts, Out)),
                            {
                                [{<<"Content-Type">>, <<"application/sdp">>}],
                                Early,
                                W#{media := M1}
                            };
                        {reject, _} ->
                            {[], <<>>, W#{media := M}}
                    end;
                error ->
                    {[{<<"Content-Type">>, CT}], Body, W}
            end
    end.

%% The Contact a B2BUA puts on what it sends A for request Req: the
%% listen address Req came to (several listen addresses), as that peer
%% should see it: behind 1:1 NAT, the local address for a peer inside
%% local_nets and the public one for everyone else
%% (chappe_sip_binds:for_peer/2).
-spec contact(chappe_sip_req:req()) -> binary().
contact(Req) ->
    Local = chappe_sip_binds:local(chappe_sip_req:meta(Req)),
    case chappe_sip_binds:contact_or_primary(Local, false) of
        undefined ->
            contact();
        C ->
            Uri = chappe_sip_binds:for_peer(
                bare(C), chappe_sip_req:source_ip(Req)
            ),
            <<"<", Uri/binary, ">">>
    end.

bare(C) ->
    case chappe_sip_hdr:name_addr(C) of
        {ok, #{uri := Uri}} -> Uri;
        _ -> C
    end.

%% The Contact a B2BUA puts on what it sends: the stack's own address.
-spec contact() -> binary().
contact() ->
    case chappe_sip_engine:contact() of
        undefined ->
            <<"<sip:anonymous.invalid>">>;
        C ->
            case chappe_sip_hdr:name_addr(C) of
                {ok, #{uri := Uri}} -> <<"<", Uri/binary, ">">>;
                _ -> <<"<", C/binary, ">">>
            end
    end.

rel100(Req) ->
    case {has_tag(<<"require">>, Req), has_tag(<<"supported">>, Req)} of
        {true, _} -> require;
        {false, true} -> supported;
        _ -> none
    end.

has_tag(Name, Req) ->
    lists:member(
        <<"100rel">>,
        [
            string:lowercase(string:trim(T))
         || V <- chappe_sip_req:get_all(Name, Req),
            T <- binary:split(V, <<",">>, [global])
        ]
    ).

compute_sdp_a(Opts, SdpB) ->
    case maps:get(local_sdp_a, Opts, undefined) of
        undefined -> SdpB;
        Fun when is_function(Fun, 1) -> Fun(SdpB);
        Val -> Val
    end.

%% ---- relay ----

%% Link the two dialogs and carry offers across. Runs in the process that
%% owns both dialogs (the worker). See relay/2.
-spec relay(legs()) -> {done, a_bye | b_bye | term()}.
relay(Legs) ->
    relay(Legs, #{}).

%% Block until either leg is torn down, then destroy the other with the
%% BYE's Reason. Meanwhile relay offers (re-INVITE, UPDATE) between the
%% legs and answer set_media/2 and info/1. Opts:
%%   rewrite_sdp => fun(Leg, offer | answer, Sdp) -> Sdp | {reject, Code},
%%                  or fun(Leg, Sdp) -> Sdp: applied to every offer or
%%                  answer coming from Leg before it goes to the other
%%                  (default: the one given to create_b2bua/4, else none)
%%   notify      => pid(): gets {chappe_sip_b2b, Ref, {hold | unhold, Leg}}
%%                  when Leg's offer puts the call on hold or takes it off,
%%                  and the reverse event when that offer fails (the
%%                  other leg, rtpengine or the hook refuses it, or its
%%                  answer): the call keeps its hold as it was
%%   anchor_params, hold_music => as for create_b2bua/4 (hold_music =>
%%                  undefined turns the call's music off); a hold_music
%%                  that is neither undefined nor a non-empty binary ends
%%                  the call (a BYE to each leg, the rtpengine session
%%                  released) and relay/2 returns {error, {bad_option,
%%                  hold_music}}
%%   requests, relay_info => as for create_b2bua/4 (the default: the ones
%%                  given to it)
-spec relay(legs(), map()) ->
    {done, a_bye | b_bye | hangup | term()} | {error, {bad_option, hold_music}}.
relay(Legs, Opts) ->
    case chappe_sip_b2b_music:valid(Opts) of
        true ->
            try
                chappe_sip_b2b_relay:run(Legs, Opts)
            after
                %% the call is over: this process no longer serves it
                chappe_sip_call:leave(maps:get(call_ref, Legs, undefined), b2b)
            end;
        false ->
            refuse_relay(Legs)
    end.

%% relay/2 or relay_async/2 refused its options: the call it was to carry
%% ends, so nothing of it stays up (a BYE to each leg, the rtpengine
%% session released, the call left)
refuse_relay(#{uas := A, uac := B} = Legs) ->
    _ =
        case Legs of
            #{media := M} -> chappe_sip_b2b_media:stop(M);
            #{} -> ok
        end,
    %% both BYEs at once, as hangup/2 sends them
    Mons = [
        element(2, spawn_monitor(fun() -> destroy_quietly(D, []) end))
     || D <- [A, B]
    ],
    _ = [
        receive
            {'DOWN', Mon, process, _, _} -> ok
        end
     || Mon <- Mons
    ],
    %% this process owns the dialogs: each told it of its end before its
    %% destroy returned
    _ = [
        receive
            {chappe_sip_dialog, D, destroy, _} -> ok
        after 0 -> ok
        end
     || D <- [A, B]
    ],
    chappe_sip_call:leave(maps:get(call_ref, Legs, undefined), b2b),
    {error, {bad_option, hold_music}}.

%% Carry the call in a process of its own, so the caller is free (to
%% drive a media server on the call, say): relay/2 runs there with Opts,
%% both dialogs and the call's rtpengine session move to it, and its
%% handle comes back. The notify process (Opts' notify, else the one
%% given to create_b2bua/4) gets {chappe_sip_b2b, Ref, {done, Result}},
%% Result as relay/2 returns it, when the call ends. Call it from the
%% process create_b2bua/4 ran in. The process is a child of
%% chappe_sip_b2b_sup; Opts' owner => pid() | none (default none) is
%% monitored, and the call is hung up when it dies. If the
%% relay process itself dies, its dialogs end the call: monitor the b2b()
%% pid to hear of it. A bad hold_music ends the call as relay/2 does.
-spec relay_async(legs(), map()) -> {ok, b2b()} | {error, term()}.
relay_async(Legs, Opts) ->
    case chappe_sip_b2b_music:valid(Opts) of
        true -> chappe_sip_b2b_async:run(Legs, Opts);
        false -> refuse_relay(Legs)
    end.

%% Switch a live call between direct and anchored media. It re-INVITEs A
%% without an offer, sends A's new offer to B (through rtpengine when it
%% now anchors), and ACKs A with B's answer. {error, busy} while another
%% offer of the call is pending. Returns once the switch is done.
-spec set_media(b2b(), direct | anchor) -> ok | {error, term()}.
set_media(B2b, Mode) when Mode =:= direct; Mode =:= anchor ->
    call(B2b, {set_media, Mode}).

%% What the call is doing: #{media := direct | anchor, hold := #{a, b},
%% call_id := binary(), session := chappe_sip_media:session() | undefined,
%% pending := boolean(), winner := winner() | undefined, call_ref :=
%% binary() | undefined, related := binary() | undefined, parties :=
%% #{a, b => binary() | undefined}, codecs := #{a, b => [binary()]},
%% music := #{a | b => binary()}}. music names the file playing toward
%% a leg (hold_music, music/3).
%% parties names who is on each leg: A's From and B's To, as name-addrs
%% with their tags. codecs names the audio codecs each leg agreed on
%% (chappe_sip_sdp:codecs/2 of what the party last sent, cut to what the
%% relay last sent it, chappe_sip_sdp:answered/2; after a move, the new
%% party's), [] for a leg gone. winner is the
%% destination leg B is now: the one that answered create_b2bua/4 or a
%% replace_b/3 fork (undefined for legs made another way, or after
%% replace_b/3 to a URI or a dialog).
-spec info(b2b()) -> map() | {error, term()}.
info(B2b) ->
    call(B2b, info).

%% End the call: both legs get a BYE carrying Opts' headers, and reason
%% (a Reason header value, RFC 3326, such as <<"Q.850;cause=16">>) as a
%% Reason header. relay/1,2 returns {done, hangup}. Opts:
%%   #{headers => [{binary(), iodata()}], reason => binary()}
-spec hangup(b2b(), #{headers => [{binary(), iodata()}], reason => binary()}) ->
    ok | {error, term()}.
hangup(B2b, Opts) ->
    call(B2b, {hangup, Opts}).

%% Replace leg B of an anchored call. Target is a URI, called with a fresh
%% INVITE, or {dialog, D}, a confirmed dialog of yours that gets a
%% re-INVITE (create it with owner => the B2b pid, so its events reach the
%% relay). Either way the offer is rtpengine's for A's side of the
%% session, so A keeps its media addresses and sees no re-INVITE. On a 2xx
%% the relay carries the call with the new B and the old B gets a BYE; on
%% a failure the call keeps the old B. Opts:
%%   headers  => [{binary(), iodata()}] on the INVITE to a URI
%%   from     => the From of the INVITE to a URI or to every destination of
%%               a fork, as for create_b2bua/4, with no default from A: the
%%               INVITE otherwise names this node. A re-INVITE stays in its
%%               dialog and keeps its identity (RFC 3261 12.2.1.1), so
%%               {dialog, D} ignores it, like the other options of a new
%%               INVITE. A malformed one is refused for every target
%%   proxy, auth, flow, session_expires, min_se, session_refresher => as
%%               for create_b2bua/4
%%   timer_c  => how long the new B may ring, in ms (default: timer_c_ms)
%%   anchor_params => #{a | b => map()}: rtpengine flags for that leg from
%%               now on, over the call's (the new B on another network,
%%               a media server behind another rtpengine interface, say);
%%               on a failure the call keeps the ones it had
%%   conference => boolean() (default false): the new B is a conference
%%               (a mixer room). No music ever goes to it, as every member
%%               would hear it: a hold of A passes as without hold_music,
%%               music/3 toward it is {error, conference}, and the hold
%%               music playing to the old B stays off. A new party whose
%%               2xx Contact says isfocus (RFC 4579 4.2) is one without
%%               the option, and so is a leg an attended transfer joins
%%               from a call where it was one. A later replace of a plain
%%               party makes B a plain party again, and the hold's music
%%               comes back if A still holds; a failed move keeps the
%%               mark B had
%% {error, not_anchored} when the call's media is direct, {error, busy}
%% while another offer of the call is pending. The notify process gets
%% {chappe_sip_b2b, Ref, {replaced, b}}. The ACK of a re-INVITE needs no
%% hook here: a dialog's owner gets {chappe_sip_dialog, D, ack, AckReq, _}.
%%
%% {parallel, Dests} rings every destination at once (dest(), as for
%% create_b2bua/4, each with its own flow, headers and anchor_params): the
%% first 2xx wins and {ok, #{winner := winner()}} comes back, the other
%% branches are CANCELled (a 2xx of theirs that still comes gets a BYE).
%% When every branch fails the call keeps the old B and {error, _} carries
%% the best final (a 486 when all are busy), {error, timeout} on Timer C,
%% which covers the whole fork and no provisional restarts. {error,
%% none_up} for an empty list. Destinations with different flags need one
%% rtpengine offer each; on a call whose first offer came from B (a late
%% offer) that gives {error, {rejected, 488}}.
%%
%% {error, badarg} for a malformed Target or Opts, and the call goes on.
-spec replace_b(
    b2b(),
    binary() | {dialog, chappe_sip_dialog:dialog()} | {parallel, [dest()]},
    map()
) ->
    ok | {ok, #{winner := winner()}} | {error, term()}.
replace_b(B2b, Target, Opts) ->
    case chappe_sip_b2b_replace:valid(Target, Opts) of
        true -> call(B2b, {replace_b, Target, Opts}, timer_c(Opts) + 10000);
        false -> {error, badarg}
    end.

%% Replace the party on Leg of an anchored call, as replace_b/3 does for
%% leg B; a transfer replaces the leg that sent the REFER. Target is a URI
%% or {dialog, D} (a fork only for leg B). Opts are replace_b/3's, plus
%% keep_old => true: the old party is not hung up but handed to the
%% caller (its dialog's owner from then on), which ends it, and
%% on_progress => fun(Status): called with each 1xx above 100 the new
%% party sends (a URI target), in the relay's helper process.
-spec replace_leg(
    b2b(), a | b, binary() | {dialog, chappe_sip_dialog:dialog()}, map()
) ->
    ok | {ok, #{winner := winner()}} | {error, term()}.
replace_leg(B2b, b, Target, Opts) ->
    replace_b(B2b, Target, Opts);
replace_leg(_B2b, a, {parallel, _}, _Opts) ->
    {error, badarg};
replace_leg(B2b, a, Target, Opts) ->
    case chappe_sip_b2b_replace:valid(Target, Opts) of
        true -> call(B2b, {replace, a, Target, Opts}, timer_c(Opts) + 10000);
        false -> {error, badarg}
    end.

%% Play File (a media file rtpengine can read) to the party on Leg of an
%% anchored call, looped until you stop it, in place of what plays there;
%% stop ends what plays there. The notify process gets {music, Leg, on |
%% off}, or {music_failed, Leg, Why} with the error when rtpengine
%% refuses the file. {error, not_anchored} on a direct call, {error,
%% busy} while a party of the call changes, {error, badarg} for an empty
%% file name, {error, conference} toward a conference (replace_b/3's
%% conference option), where every member would hear it. A hold or a
%% resume leaves music started here playing, what
%% the other party sends blocked meanwhile; the end of the call and a
%% change of party stop it. Over the hold's music it plays in its place;
%% once stopped, the hold's music comes back while the hold is on.
-spec music(b2b(), a | b, binary() | stop) -> ok | {error, term()}.
music(B2b, Leg, What) when
    (Leg =:= a orelse Leg =:= b) andalso
        (What =:= stop orelse (is_binary(What) andalso What =/= <<>>))
->
    call(B2b, {music, Leg, What});
music(_B2b, _Leg, _What) ->
    {error, badarg}.

%% music/3 toward the party facing the leg that carries Dialog, in the
%% call that carries it now (the dialog's owner): a dialog an attended
%% transfer moved into another call plays there, to whoever faces it.
%% Use it when you hold a leg's dialog but not the call (chappe_mrf's
%% hold/2 plays to an endpoint's caller this way). The result is
%% rtpengine's answer to the play or the stop: {error, Why} when it
%% refuses the file. {error, not_found} when that process carries it on
%% no leg, {error, noproc} once the dialog or its call is gone, {error,
%% timeout} past 10 s in all (a leg lent to a transfer under way; a play
%% the call still makes then may start afterwards). A party change of
%% the call keeps the music while the new party rings, if it plays to
%% the party that stays; the calling process gets {chappe_sip_b2b,
%% music_to_peer, {ended, Why}} when the music stops other than by a
%% request of its own: moved (a party of the call changed: the music
%% to the party that left, or to the one that stayed once the new one
%% answered), conference (the listener became a conference) or replaced
%% (music/3 or another music_to_peer/2 stopped it or played in its
%% place).
-spec music_to_peer(chappe_sip_dialog:dialog(), binary() | stop) ->
    ok | {error, term()}.
music_to_peer(D, What) when
    What =:= stop orelse (is_binary(What) andalso What =/= <<>>)
->
    leg_ask(D, {music_to_peer, What}, 10000);
music_to_peer(_D, _What) ->
    {error, badarg}.

%% Mark the party on Leg of a call as a conference (Is true) or a plain
%% party (false), as create_b2bua/4's and replace_b/3's conference option
%% do when the party joins: a party you move into a room some other way
%% (an endpoint you join to a FreeSWITCH conference, say). The music that
%% plays to a conference stops, and none goes there until the mark goes;
%% then the hold's music comes back if the hold calls for it. {error,
%% busy} while a party of the call changes, {error, badarg} for a leg
%% other than a or b or a mark other than a boolean.
-spec set_conference(b2b(), a | b, boolean()) -> ok | {error, term()}.
set_conference(B2b, Leg, Is) when
    (Leg =:= a orelse Leg =:= b) andalso is_boolean(Is)
->
    call(B2b, {conference, Leg, Is});
set_conference(_B2b, _Leg, _Is) ->
    {error, badarg}.

%% set_conference/3 for the leg that carries Dialog, in the call that
%% carries it now (the dialog's owner): a dialog an attended transfer
%% moved into another call is marked there, on whichever leg it is.
%% {error, not_found} when that process carries it on no leg, {error,
%% noproc} once the dialog or its call is gone, {error, timeout} past
%% 5 s (a leg lent to a transfer under way).
-spec set_conference(chappe_sip_dialog:dialog(), boolean()) ->
    ok | {error, term()}.
set_conference(D, Is) when is_boolean(Is) ->
    leg_ask(D, {conference, Is}, 5000);
set_conference(_D, _Is) ->
    {error, badarg}.

%% Req to the leg that carries D, in the call that carries it now: the
%% relay that owns the dialog finds the leg (chappe_sip_b2b_relay). The
%% dialog's answer and the relay's share Timeout ms.
-spec leg_ask(chappe_sip_dialog:dialog(), term(), non_neg_integer()) ->
    term().
leg_ask(D, Req, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    try chappe_sip_dialog:owner(D, Timeout) of
        Owner ->
            Left = Deadline - erlang:monotonic_time(millisecond),
            ask(Owner, {leg, D}, Req, max(0, Left))
    catch
        exit:{timeout, _} -> {error, timeout};
        exit:_ -> {error, noproc}
    end.

%% A request to the relay loop of a call.
-spec call(b2b(), term()) -> term().
call(B2b, Req) ->
    call(B2b, Req, 80000).

-spec call(b2b(), term(), timeout()) -> term().
call({Pid, _Ref}, _Req, _Timeout) when Pid =:= self() ->
    %% the relay loop runs in this process: it cannot answer itself
    {error, relay_process};
call({Pid, Ref}, Req, Timeout) ->
    ask(Pid, Ref, Req, Timeout).

%% Req to the relay Pid, addressed To its call's ref or {leg, Dialog}
ask(Pid, To, Req, Timeout) ->
    MRef = erlang:monitor(process, Pid),
    Pid ! {chappe_sip_b2b, To, {call, {self(), MRef}, Req}},
    receive
        {MRef, Reply} ->
            erlang:demonitor(MRef, [flush]),
            Reply;
        {'DOWN', MRef, process, _, _} ->
            {error, noproc}
    after Timeout ->
        erlang:demonitor(MRef, [flush]),
        {error, timeout}
    end.

%% A leg's remote SDP, <<>> once it is gone.
-spec remote_sdp(chappe_sip_dialog:dialog()) -> binary().
remote_sdp(Dlg) ->
    try chappe_sip_dialog:remote_sdp(Dlg) of
        Sdp -> Sdp
    catch
        exit:_ -> <<>>
    end.

%% The SDP the relay last sent on a leg, <<>> once it is gone.
-spec local_sdp(chappe_sip_dialog:dialog()) -> binary().
local_sdp(Dlg) ->
    try chappe_sip_dialog:local_sdp(Dlg) of
        Sdp -> Sdp
    catch
        exit:_ -> <<>>
    end.

%% Who is on each leg of the relay state S, for info/1: A's From and B's
%% To; undefined for a leg whose dialog is gone.
-spec parties(#{
    a := chappe_sip_dialog:dialog(), b := chappe_sip_dialog:dialog(), _ => _
}) ->
    #{a := binary() | undefined, b := binary() | undefined}.
parties(#{a := A, b := B}) ->
    #{a => remote_addr(A), b => remote_addr(B)}.

%% The audio codecs each leg of the relay state S agreed on, for info/1:
%% what the party last sent, cut to what the relay last sent it
%% (chappe_sip_sdp:answered/2), whichever side offered, so a re-offer that
%% lists every codec (a hold, a resume) does not count as used; what the
%% party sent when the two share none; [] for a leg gone.
-spec codecs(#{
    a := chappe_sip_dialog:dialog(), b := chappe_sip_dialog:dialog(), _ => _
}) ->
    #{a := [binary()], b := [binary()]}.
codecs(#{a := A, b := B}) ->
    #{a => agreed(A), b => agreed(B)}.

agreed(Leg) ->
    Sent = remote_sdp(Leg),
    chappe_sip_sdp:codecs(
        chappe_sip_sdp:answered(Sent, local_sdp(Leg)), <<"audio">>
    ).

remote_addr(Dlg) ->
    try
        chappe_sip_dialog:remote_addr(Dlg)
    catch
        exit:_ -> undefined
    end.

-spec remote_tag(chappe_sip_dialog:dialog()) -> binary() | undefined.
remote_tag(Dlg) ->
    try chappe_sip_dialog:remote_tag(Dlg) of
        Tag -> Tag
    catch
        exit:_ -> undefined
    end.

default_reason(undefined) -> <<"Session Progress">>;
default_reason(<<>>) -> <<"Session Progress">>;
default_reason(R) -> R.
