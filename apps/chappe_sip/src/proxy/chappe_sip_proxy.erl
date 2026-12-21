%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Stateful forking proxy (RFC 3261 16).
%%
%% proxy_request forwards an incoming request to one or more targets and
%% relays responses back upstream. It runs in the request worker. Forking is
%% sequential (try in order until a 2xx) or parallel (all at once, first 2xx
%% wins and the rest are CANCELled). Provisionals are relayed; the best final
%% (16.7 step 6) is relayed when no branch answers 2xx.
%%
%% Each branch rewrites the Request-URI to its target (16.6 step 2) and goes
%% to the top Route when the request carries one (16.6 step 7), else to the
%% Request-URI. Each INVITE branch runs Timer C (16.6 step 11), reset by
%% every provisional: on expiry it is CANCELled and counts as a 408.
%%
%% The first 2xx is relayed on the server transaction. The proxy then hands
%% the client transactions to a process that stays in the RFC 6026 Accepted
%% state for 64*T1: every further 2xx with a new To-tag (a fork downstream)
%% is forwarded statelessly upstream, retransmissions are absorbed.
%%
%% Loop detection (16.3 step 4): the branch of each Via we insert carries a
%% hash of the request as we received it. A request that comes back with
%% one of our Vias and the same hash looped (482); a different hash is a
%% spiral and is forwarded again.
-module(chappe_sip_proxy).

-export([proxy_request/3, forward_indialog/2, forward_indialog_ack/2]).
-export_type([dest/0]).

-type dest() ::
    binary()
    | {ws, integer()}
    | {flow, binary(), chappe_sip_engine:flow()}
    | {route, binary(), [binary()]}.

-record(br, {
    dest :: dest(),
    %% Timer C deadline (monotonic ms), set once the branch is sent
    timer_c :: integer() | undefined,
    %% provisional_timeout: dropped when nothing (not even a 100) came by
    %% then; final_timeout: CANCELled or dropped when no final came by then
    prov_by :: integer() | undefined,
    final_by :: integer() | undefined,
    %% 3xx deep this target came from (0: one the app gave)
    depth = 0 :: non_neg_integer(),
    provisional = false :: boolean(),
    %% Timer C fired after a provisional: CANCELled, its final is a 408
    expired = false :: boolean(),
    %% the listen address this branch leaves from, with several
    local :: binary() | undefined,
    %% Max-Breadth allocated to this active branch (RFC 5393 5.3)
    breadth = 0 :: non_neg_integer()
}).

-record(px, {
    server :: non_neg_integer(),
    %% the request to fork: Max-Forwards decremented, our Route popped,
    %% media anchored
    msg :: chappe_sip_msg:msg(),
    pending = #{} :: #{non_neg_integer() => #br{}},
    remaining = [] :: [dest()],
    opts :: map(),
    mode :: sequential | parallel,
    %% non-2xx finals of the branches: {Status, Raw | undefined}
    finals = [] :: [{100..699, binary() | undefined}],
    responses = [] :: [100..699],
    hash :: binary(),
    up_flow :: integer() | undefined,
    %% the request came over TLS
    in_tls = false :: boolean(),
    %% the address the request came from (the inbound Record-Route)
    source :: binary() | undefined,
    %% the listen address it came to, with several (our Record-Route)
    local :: binary() | undefined,
    timer_c :: pos_integer(),
    %% no new branch: upstream CANCEL or a 6xx (16.7 step 5, 16.10)
    closed = false :: boolean(),
    %% upstream CANCELled; the INVITE's call record (chappe_sip_cdr)
    cancelled = false :: boolean(),
    cdr :: binary() | undefined,
    %% per branch: no response at all, no final (ms; undefined: none)
    prov_timeout :: pos_integer() | undefined,
    final_timeout :: pos_integer() | undefined,
    %% follow_redirects: undefined, or the bounds and the policy
    follow :: chappe_sip_proxy_redirect:follow() | undefined,
    %% the URIs in the target set (16.5: each added once), the targets
    %% 3xx Contacts added so far, and the depth of those not launched yet
    tried = [] :: [binary()],
    added = 0 :: non_neg_integer(),
    depths = #{} :: #{dest() => pos_integer()},
    %% the hops the request made through this proxy before (its Vias of
    %% ours): the depth the app's targets start at
    hops = 0 :: non_neg_integer(),
    %% RFC 5393 5.3.2: {IncomingMaxBreadth, OutgoingMaxBreadth}
    breadth = {60, 0} :: {pos_integer(), non_neg_integer()}
}).

-spec proxy_request(chappe_sip_req:req(), dest() | [dest()], map()) ->
    {ok, #{
        final_status := 100..699,
        final_response := binary(),
        responses := [100..699]
    }}
    | {error, term()}.
proxy_request(_Req, [], _Opts) ->
    {error, no_destination};
proxy_request(Req, Dests, Opts) when is_list(Dests) ->
    %% options checked before anything is sent: a bad one leaves the
    %% request to the worker, which answers 500
    case chappe_sip_proxy_redirect:check_opts(Opts) of
        ok -> proxy_checked(Req, Dests, Opts);
        {error, _} = Err -> Err
    end;
proxy_request(Req, Dest, Opts) ->
    proxy_request(Req, [Dest], Opts).

proxy_checked(Req, Dests, Opts) ->
    ServerTxn = chappe_sip_req:txn(Req),
    %% the downstream final (a 487 after a CANCEL, a late 2xx) is ours to
    %% relay: the engine must not answer a CANCEL with its own 487
    _ = chappe_sip_engine:mark_proxied(ServerTxn),
    Msg = chappe_sip_req:msg(Req),
    Result =
        case chappe_sip_proxy_rules:looped(Msg) of
            true ->
                _ = chappe_sip_proxy_rules:respond(
                    ServerTxn, 482, <<"Loop Detected">>
                ),
                {error, looped};
            false ->
                forward(Req, Msg, Dests, Opts)
        end,
    %% the proxy completed the server transaction itself; stop the worker
    %% exit from sending a spurious 500
    ok = chappe_sip_req:mark_final(Req),
    Result.

forward(Req, Msg, Dests, Opts) ->
    ServerTxn = chappe_sip_req:txn(Req),
    case chappe_sip_proxy_rules:prepare(Msg, Opts) of
        {ok, Msg1, MaxBreadth} ->
            P = #px{
                server = ServerTxn,
                msg = Msg1,
                opts = Opts,
                mode = maps:get(forking, Opts, sequential),
                hash = chappe_sip_proxy_rules:loop_hash(Msg),
                up_flow = chappe_sip_proxy_rules:up_flow(Req),
                source = chappe_sip_req:source_ip(Req),
                in_tls =
                    maps:get(transport, chappe_sip_req:meta(Req), undefined) =:=
                        <<"tls">>,
                timer_c = chappe_sip_proxy_rules:timer_c(Opts),
                cdr = chappe_sip_cdr:relabel(Req, proxy),
                local = chappe_sip_binds:local(chappe_sip_req:meta(Req)),
                prov_timeout = maps:get(provisional_timeout, Opts, undefined),
                final_timeout = maps:get(final_timeout, Opts, undefined),
                follow = chappe_sip_proxy_redirect:follow(Opts),
                tried = [U || U <- Dests, is_binary(U)],
                hops = chappe_sip_proxy_rules:own_hops(Msg),
                breadth = {MaxBreadth, 0}
            },
            start(P, Dests);
        {error, bad_max_breadth} ->
            _ = chappe_sip_proxy_rules:respond(
                ServerTxn, 400, <<"Bad Request">>
            ),
            {error, bad_max_breadth};
        {error, {media, _} = MErr} ->
            %% media anchor (offer) failed: fail-closed, do not forward
            _ = chappe_sip_proxy_rules:respond(
                ServerTxn, 500, <<"Server Internal Error">>
            ),
            {error, MErr};
        {error, loop_detected} ->
            _ = chappe_sip_proxy_rules:respond(
                ServerTxn, 483, <<"Too Many Hops">>
            ),
            {error, loop_detected}
    end.

start(#px{mode = parallel, breadth = {MB, _}} = P, Dests) ->
    case chappe_sip_proxy_rules:split_breadth(MB, length(Dests)) of
        insufficient ->
            _ = chappe_sip_proxy_rules:respond(
                P#px.server, 440, <<"Max-Breadth Exceeded">>
            ),
            {error, max_breadth_exceeded};
        {ok, Shares} ->
            P1 = launch_shares(P, lists:zip(Dests, Shares)),
            case map_size(P1#px.pending) of
                % no branch launched: their failures (16.9) make the best final
                0 -> finish(P1);
                _ -> loop(P1)
            end
    end;
start(#px{mode = sequential} = P, Dests) ->
    next_branch(P#px{remaining = Dests}).

%% sequential: launch the next target, skipping those that fail to launch
next_branch(#px{closed = true} = P) ->
    finish(P);
next_branch(#px{remaining = []} = P) ->
    finish(P);
next_branch(#px{remaining = [Dest | Rest], breadth = {MB, Out}} = P) ->
    Avail = max(1, MB - Out),
    case launch(P#px{remaining = Rest}, Dest, Avail) of
        {ok, P1} -> loop(P1);
        {error, P1} -> next_branch(P1)
    end.

loop(#px{server = ServerTxn} = P) ->
    receive
        {chappe_sip_response, TxnH, #{status := Status}, Raw} when
            is_map_key(TxnH, P#px.pending)
        ->
            on_response(P, TxnH, Status, Raw);
        {chappe_sip_op, TxnH, {error, _Reason}} when
            is_map_key(TxnH, P#px.pending)
        ->
            %% branch send failed at nta layer: 16.9, as if it got a 503
            branch_done(P#px{finals = [{503, undefined} | P#px.finals]}, TxnH);
        {chappe_sip_op, _TxnH, _} ->
            loop(P);
        {chappe_sip_response, _TxnH, _Meta, _Raw} ->
            %% a branch already dropped (Timer C)
            loop(P);
        {chappe_sip_cancel, ServerTxn, _CancelReq} ->
            %% 16.10: CANCEL every pending branch, start no new one, and
            %% relay what they answer (487)
            cancel_all(P),
            loop(P#px{closed = true, remaining = [], cancelled = true})
    after next_timeout(P) ->
        loop_or_finish(timer_c_fired(P))
    end.

next_timeout(#px{pending = Pending}) ->
    Now = erlang:monotonic_time(millisecond),
    case [T || B <- maps:values(Pending), T <- [deadline(B)], is_integer(T)] of
        [] -> infinity;
        Ts -> max(0, lists:min(Ts) - Now)
    end.

deadline(#br{timer_c = C, prov_by = P, final_by = F}) ->
    chappe_sip_proxy_rules:min_deadline([C, P, F]).

%% 16.8: a branch whose Timer C fired is CANCELled when it had a
%% provisional, else dropped; either way it counts as a 408 (for INVITE).
%% A non-INVITE never generates 408 (RFC 4320 4.2).
timer_c_fired(#px{pending = Pending} = P) ->
    Now = erlang:monotonic_time(millisecond),
    maps:fold(
        fun(TxnH, B, Acc) ->
            case deadline(B) of
                T when is_integer(T), T =< Now ->
                    expire_branch(Acc, TxnH, B, Now);
                _ ->
                    Acc
            end
        end,
        P,
        Pending
    ).

expire_branch(P, TxnH, #br{provisional = true, expired = false} = B, Now) ->
    %% RFC 3261 9.1: a CANCEL only once a provisional came
    _ = chappe_sip_engine:cancel_txn(TxnH),
    P#px{
        pending = (P#px.pending)#{
            TxnH => B#br{
                expired = true,
                timer_c = Now + chappe_sip_config:t64(),
                prov_by = undefined,
                final_by = undefined
            }
        }
    };
expire_branch(P, TxnH, _B, _Now) ->
    _ = chappe_sip_engine:finish_txn(TxnH),
    {_, P0} = take_branch(TxnH, P),
    case is_invite(P0) of
        true ->
            P0#px{
                finals = [{408, undefined} | P0#px.finals],
                responses = [408 | P0#px.responses]
            };
        false ->
            P0
    end.

on_response(P, TxnH, 100, _Raw) ->
    % never relay 100 Trying; it does not reset Timer C either (16.7 step
    % 2), but it shows the branch is alive (provisional_timeout)
    B = maps:get(TxnH, P#px.pending),
    loop(P#px{pending = (P#px.pending)#{TxnH => B#br{prov_by = undefined}}});
on_response(P, TxnH, Status, Raw) when Status < 200 ->
    on_provisional(P, TxnH, Status, Raw);
on_response(P, TxnH, Status, Raw) when Status < 300 ->
    on_2xx(P, TxnH, Status, Raw);
on_response(P, TxnH, Status, Raw) ->
    _ = chappe_sip_engine:finish_txn(TxnH),
    {#br{expired = Expired, depth = Depth}, P00} = take_branch(TxnH, P),
    {Final, P0} =
        case {is_invite(P00), Expired, Status} of
            {true, true, _} -> {[{408, undefined}], P00};
            {false, _, 408} -> {[], P00};
            _ -> recurse(P00, Status, Raw, Depth)
        end,
    P1 = P0#px{
        finals = Final ++ P0#px.finals,
        responses = [Status | P0#px.responses]
    },
    case Status >= 600 of
        true ->
            %% 16.7 step 5: a 6xx ends the search; CANCEL the rest and
            %% relay the 6xx once they are done
            cancel_all(P1),
            loop_or_finish(P1#px{closed = true, remaining = []});
        false ->
            loop_or_finish(P1)
    end.

on_provisional(#px{server = ServerTxn} = P, TxnH, Status, Raw) ->
    B = maps:get(TxnH, P#px.pending),
    case is_invite(P) of
        true ->
            _ = chappe_sip_proxy_rules:relay_answered(
                ServerTxn, P#px.opts, Status, Raw
            ),
            TC =
                case B#br.expired of
                    true ->
                        B#br.timer_c;
                    false ->
                        erlang:monotonic_time(millisecond) + P#px.timer_c
                end,
            B1 = B#br{prov_by = undefined, provisional = true, timer_c = TC},
            loop(P#px{pending = (P#px.pending)#{TxnH => B1}});
        false ->
            %% RFC 4320 4.1: MUST NOT send 101..199 to a non-INVITE request
            loop(P#px{
                pending = (P#px.pending)#{TxnH => B#br{prov_by = undefined}}
            })
    end.

on_2xx(#px{server = ServerTxn} = P, TxnH, Status, Raw) ->
    RR = chappe_sip_proxy_rules:record_routes(P#px.opts),
    _ = RR andalso chappe_sip_cdr:proxy_answered(P#px.cdr, P#px.opts, Raw),
    _ = chappe_sip_proxy_rules:relay_answered(
        ServerTxn, P#px.opts, Status, Raw
    ),
    _ = RR orelse chappe_sip_cdr:proxy_answered(P#px.cdr, P#px.opts, Raw),
    {_, P0} = take_branch(TxnH, P),
    P1 = P0#px{responses = [Status | P0#px.responses]},
    case is_invite(P1) of
        true ->
            cancel_all(P1),
            accepted(P1, TxnH, Raw);
        false ->
            %% RFC 4320 4.2: MUST NOT forward late non-INVITE responses once
            %% the server transaction is terminated; drop remaining branches
            finish_all(P1)
    end,
    {ok, #{
        final_status => Status,
        final_response => Raw,
        responses => lists:reverse(P1#px.responses)
    }}.

%% RFC 3261 16.7 step 4, with follow_redirects: a 3xx's Contacts join the
%% target set within the bounds of chappe_sip_proxy_redirect:recurse/3,
%% and what is left of the 3xx is a candidate final.
recurse(#px{follow = Follow} = P, Status, Raw, Depth) when
    Follow =/= undefined, Status >= 300, Status < 400
->
    case chappe_sip_msg:parse(Raw) of
        {ok, M} ->
            {Targets, Left} = chappe_sip_proxy_redirect:recurse(
                #{
                    follow => Follow,
                    tried => P#px.tried,
                    added => P#px.added,
                    closed => P#px.closed,
                    sips => chappe_sip_uri:is_sips(
                        chappe_sip_msg:uri(P#px.msg)
                    ),
                    depth => Depth,
                    hops => P#px.hops
                },
                Raw,
                M
            ),
            P1 = P#px{
                tried = Targets ++ P#px.tried,
                added = P#px.added + length(Targets),
                depths = maps:merge(
                    P#px.depths, #{T => Depth + 1 || T <- Targets}
                )
            },
            {[{Status, R} || R <- Left], add_targets(P1, Targets)};
        {error, _} ->
            {[{Status, Raw}], P}
    end;
recurse(P, Status, Raw, _Depth) ->
    {[{Status, Raw}], P}.

%% sequential: the redirect targets are tried next, in q order; parallel:
%% they are launched up to the remaining Max-Breadth and any excess waits
%% for reclaimed breadth as active branches complete (RFC 5393 5.3.3.1, 5.5).
add_targets(#px{mode = sequential} = P, Targets) ->
    P#px{remaining = Targets ++ P#px.remaining};
add_targets(#px{mode = parallel} = P, Targets) ->
    launch_queued(P#px{remaining = P#px.remaining ++ Targets}).

launch_queued(#px{closed = true} = P) ->
    P;
launch_queued(#px{remaining = []} = P) ->
    P;
launch_queued(#px{breadth = {MB, Out}, remaining = Rem} = P) ->
    case MB - Out of
        Avail when Avail > 0 ->
            N = min(Avail, length(Rem)),
            {Now, Later} = lists:split(N, Rem),
            {ok, Shares} = chappe_sip_proxy_rules:split_breadth(Avail, N),
            launch_shares(P#px{remaining = Later}, lists:zip(Now, Shares));
        _ ->
            P
    end.

%% launch each {Dest, Breadth}; one that fails to launch leaves its final
%% (16.9) and does not consume Outgoing Max-Breadth
launch_shares(P, Pairs) ->
    lists:foldl(
        fun({Dest, Breadth}, Acc) ->
            case launch(Acc, Dest, Breadth) of
                {ok, Acc1} -> Acc1;
                {error, Acc1} -> Acc1
            end
        end,
        P,
        Pairs
    ).

%% Reclaim a completed branch's Max-Breadth at most once (RFC 5393 5.4.2).
take_branch(TxnH, #px{pending = Pending, breadth = {MB, Out}} = P) ->
    {#br{breadth = B} = Br, Pending1} = maps:take(TxnH, Pending),
    {Br, P#px{pending = Pending1, breadth = {MB, max(0, Out - B)}}}.

loop_or_finish(P) ->
    case after_branch(P) of
        #px{} = P1 -> loop(P1);
        Done -> Done
    end.

%% a branch reached a final or failed: start the next one (sequential) or
%% reuse reclaimed breadth (parallel), or finish once nothing is pending
branch_done(P, TxnH) ->
    {_, P1} = take_branch(TxnH, P),
    loop_or_finish(P1).

after_branch(#px{mode = parallel, closed = false, remaining = [_ | _]} = P) ->
    P1 = launch_queued(P),
    case map_size(P1#px.pending) > 0 of
        true -> P1;
        false -> after_branch(P1)
    end;
after_branch(#px{pending = Pending} = P) when map_size(Pending) > 0 ->
    P;
after_branch(#px{mode = sequential, closed = false, remaining = [_ | _]} = P) ->
    next_branch(P);
after_branch(P) ->
    finish(P).

%% RFC 6026 Accepted state, off the request worker
accepted(#px{pending = Pending}, WinTxn, WinRaw) ->
    chappe_sip_proxy_accepted:start(WinTxn, WinRaw, maps:keys(Pending)).

%% no 2xx: relay the best final upstream; with no final at all, 408 for
%% INVITE (16.7 step 6) and silent termination for non-INVITE (RFC 4320 4.2)
finish(#px{finals = [], server = ServerTxn} = P) ->
    case is_invite(P) of
        true ->
            _ = chappe_sip_proxy_rules:respond(
                ServerTxn, 408, <<"Request Timeout">>
            ),
            {ok, #{
                final_status => 408,
                final_response => <<>>,
                responses => lists:reverse(P#px.responses)
            }};
        false ->
            ok = chappe_sip_engine:discard(ServerTxn),
            {error, timeout}
    end;
finish(#px{finals = Finals, server = ServerTxn} = P) ->
    {Status, Raw} = chappe_sip_proxy_rules:best_response(lists:reverse(Finals)),
    chappe_sip_cdr:proxy_final(P#px.cdr, P#px.cancelled, Status),
    _ =
        case Raw of
            undefined ->
                chappe_sip_proxy_rules:respond(
                    ServerTxn, Status, chappe_sip_proxy_rules:reason(Status)
                );
            _ ->
                chappe_sip_proxy_rules:relay(
                    ServerTxn, Status, chappe_sip_route:strip_via(Raw)
                )
        end,
    {ok, #{
        final_status => Status,
        final_response =>
            case Raw of
                undefined -> <<>>;
                _ -> Raw
            end,
        responses => lists:reverse(P#px.responses)
    }}.

%% ---- branches ----

%% One client transaction per target: the Request-URI is the target (16.6
%% step 2), a Record-Route of ours when asked (step 4), the next hop is the
%% top Route when there is one (steps 6 and 7), Max-Breadth is apportioned
%% (RFC 5393 5.3.3) and the branch carries the loop hash (step 8).
launch(#px{msg = Msg} = P, Dest, Breadth) ->
    case chappe_sip_proxy_rules:retarget(Dest, Msg) of
        {ok, M1, Via} ->
            {Route, M2} = chappe_sip_proxy_rules:next_hop(Dest, Via, M1),
            OutLocal = chappe_sip_binds:pick_local(
                undefined, chappe_sip_proxy_rules:hop_uri(Route)
            ),
            M3 = chappe_sip_proxy_rules:set_max_breadth(
                Breadth,
                chappe_sip_proxy_rules:add_record_route(
                    #{
                        opts => P#px.opts,
                        flows =>
                            {
                                P#px.up_flow,
                                chappe_sip_proxy_rules:down_flow(Dest)
                            },
                        route => Route,
                        out_local => OutLocal,
                        in_tls => P#px.in_tls,
                        local => P#px.local,
                        source => P#px.source
                    },
                    M2
                )
            ),
            Uri = chappe_sip_msg:uri(M1),
            P1 = P#px{
                tried = [Uri | lists:delete(Uri, P#px.tried)],
                depths = maps:remove(Dest, P#px.depths)
            },
            B = #br{
                dest = Dest,
                local = OutLocal,
                depth = maps:get(Dest, P#px.depths, P#px.hops),
                breadth = Breadth
            },
            send_branch(P1, B, Route, M3);
        {error, _} ->
            %% RFC 5630 5.3: a SIPS request never goes to a SIP target;
            %% RFC 3261 19.1.1: nor to a SIPS target naming UDP
            {error, P#px{
                finals = [{480, undefined} | P#px.finals],
                responses = [480 | P#px.responses]
            }}
    end.

send_branch(
    P, #br{dest = Dest, local = Local, breadth = Breadth} = B0, Route, Msg
) ->
    Raw = iolist_to_binary(chappe_sip_msg:encode(Msg)),
    Opts = chappe_sip_proxy_rules:branch_opts(Dest, P#px.hash, Local),
    case chappe_sip_engine:send_request(Route, Raw, self(), Opts) of
        {ok, TxnH} ->
            Now = erlang:monotonic_time(millisecond),
            TimerC =
                case is_invite(P) of
                    true -> Now + P#px.timer_c;
                    false -> undefined
                end,
            B = B0#br{
                timer_c = TimerC,
                prov_by = chappe_sip_proxy_rules:after_ms(
                    Now, P#px.prov_timeout
                ),
                final_by = chappe_sip_proxy_rules:after_ms(
                    Now, P#px.final_timeout
                )
            },
            {MB, Out} = P#px.breadth,
            {ok, P#px{
                pending = (P#px.pending)#{TxnH => B},
                breadth = {MB, Out + Breadth}
            }};
        {error, _} ->
            %% 16.9: a transport error counts as a 503
            {error, P#px{
                finals = [{503, undefined} | P#px.finals],
                responses = [503 | P#px.responses]
            }}
    end.

cancel_all(#px{pending = Pending}) ->
    maps:foreach(
        fun(TxnH, _) -> chappe_sip_engine:cancel_txn(TxnH) end, Pending
    ).

finish_all(#px{pending = Pending}) ->
    maps:foreach(
        fun(TxnH, _) -> chappe_sip_engine:finish_txn(TxnH) end, Pending
    ).

is_invite(#px{msg = Msg}) ->
    chappe_sip_msg:method(Msg) =:= <<"INVITE">>.

%% ---- in-dialog forwarding: chappe_sip_proxy_dialog ----

%% Forward one in-dialog transit request through our record route.
-spec forward_indialog(chappe_sip_req:req(), chappe_sip_res:res()) -> ok.
forward_indialog(Req, Res) ->
    chappe_sip_proxy_dialog:forward_indialog(Req, Res).

%% Forward a 2xx ACK through our record route, statelessly.
-spec forward_indialog_ack(binary(), udp | {ws, integer()}) -> ok.
forward_indialog_ack(Raw, ArrivedVia) ->
    chappe_sip_proxy_dialog:forward_indialog_ack(Raw, ArrivedVia).
