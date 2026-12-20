%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc RFC 3261 section 16 rules of chappe_sip_proxy that need no state:
%% the best response of a response context (16.7 steps 6 and 7), loop
%% detection (16.3 step 4, 16.6 step 8) and the Request-URI of a branch
%% (16.6 step 2, RFC 5630 5.3).
-module(chappe_sip_proxy_rules).

-export([best_response/1, loop_hash/1, looped/1, new_branch/1, own_hops/1]).
-export([incoming_max_breadth/1, set_max_breadth/2, split_breadth/2]).
-export([retarget/2, is_own_address/1, drop_self_route/1, reason/1]).
-export([timer_c/1, after_ms/2, down_flow/1, up_flow/1, branch_opts/3]).
-export([prepare/2, relay_answered/4, relay/3, respond/3, min_deadline/1]).
-export([record_routes/1, rr_contact/2, next_hop/3, add_record_route/2]).
-export([hop_uri/1]).

%% the reasons 4xx preferred by 16.7 step 6: they let the client retry
-define(RETRY_4XX, [401, 407, 415, 420, 484]).

%% RFC 3261 16.7 step 6: the best of the branches' finals, in arrival
%% order. A 6xx wins; otherwise the lowest class, and in 4xx a response the
%% client can act on (401, 407, 415, 420, 484). The 401/407 challenges of
%% every branch are gathered into the chosen one (16.7 step 7), the 3xx
%% Contacts are merged, and a 503 becomes a 500.
-spec best_response([{100..699, binary() | undefined}]) ->
    {100..699, binary() | undefined}.
best_response(Finals) ->
    {Status, Raw} = choose(Finals),
    case Status of
        503 ->
            {500, undefined};
        _ when Status =:= 401; Status =:= 407 ->
            {Status, merge_headers(Raw, Finals, [401, 407], auth_headers())};
        _ when Status >= 300, Status < 400 ->
            {Status,
                merge_headers(Raw, Finals, lists:seq(300, 399), [
                    <<"contact">>
                ])};
        _ ->
            {Status, Raw}
    end.

choose(Finals) ->
    case [F || {S, _} = F <- Finals, S >= 600] of
        [F6 | _] ->
            F6;
        [] ->
            Class = lists:min([S div 100 || {S, _} <- Finals]),
            InClass = [F || {S, _} = F <- Finals, S div 100 =:= Class],
            Preferred = [
                F
             || {S, _} = F <- InClass,
                Class =:= 4,
                lists:member(S, ?RETRY_4XX)
            ],
            hd(Preferred ++ InClass)
    end.

auth_headers() -> [<<"www-authenticate">>, <<"proxy-authenticate">>].

%% Copy the Names headers of every other final whose status is in Codes
%% into Raw, skipping values Raw already has.
merge_headers(undefined, _Finals, _Codes, _Names) ->
    undefined;
merge_headers(Raw, Finals, Codes, Names) ->
    case chappe_sip_msg:parse(Raw) of
        {ok, M} ->
            Others = [
                O
             || {S, O} <- Finals,
                O =/= Raw,
                is_binary(O),
                lists:member(S, Codes)
            ],
            M1 = lists:foldl(
                fun(O, Acc) -> copy_headers(O, Names, Acc) end, M, Others
            ),
            iolist_to_binary(chappe_sip_msg:encode(M1));
        {error, _} ->
            Raw
    end.

copy_headers(Raw, Names, M) ->
    case chappe_sip_msg:parse(Raw) of
        {ok, O} ->
            lists:foldl(
                fun(N, Acc) ->
                    add_missing(N, chappe_sip_msg:get_all(N, O), Acc)
                end,
                M,
                Names
            );
        {error, _} ->
            M
    end.

%% add the values of header N that M does not have yet
add_missing(N, Values, M) ->
    Have = chappe_sip_msg:get_all(N, M),
    lists:foldl(
        fun(V, A) -> chappe_sip_msg:add(hdr_name(N), V, A) end,
        M,
        [V || V <- Values, not lists:member(V, Have)]
    ).

hdr_name(<<"www-authenticate">>) -> <<"WWW-Authenticate">>;
hdr_name(<<"proxy-authenticate">>) -> <<"Proxy-Authenticate">>;
hdr_name(<<"contact">>) -> <<"Contact">>.

%% ---- loop detection (RFC 3261 16.3/16.6, RFC 5393 4.2) ----

%% A hash of the fields a loop leaves unchanged and a spiral changes: the
%% Request-URI, Route headers (RFC 5393 4.2.1), tags, Call-ID, CSeq number
%% (never method), Proxy-Require and Proxy-Authorization as received.
-spec loop_hash(chappe_sip_msg:msg()) -> binary().
loop_hash(Msg) ->
    CSeq =
        case chappe_sip_msg:cseq(Msg) of
            {ok, #{seq := N}} -> integer_to_binary(N);
            _ -> <<>>
        end,
    Fields = [
        nb(chappe_sip_msg:uri(Msg)),
        lists:join(<<",">>, chappe_sip_route:routes(Msg)),
        nb(chappe_sip_msg:from_tag(Msg)),
        nb(chappe_sip_msg:to_tag(Msg)),
        nb(chappe_sip_msg:call_id(Msg)),
        CSeq,
        lists:join(<<",">>, chappe_sip_msg:get_all(<<"proxy-require">>, Msg)),
        lists:join(
            <<",">>, chappe_sip_msg:get_all(<<"proxy-authorization">>, Msg)
        )
    ],
    Data = iolist_to_binary(lists:join(<<"|">>, Fields)),
    binary:encode_hex(binary:part(crypto:hash(sha256, Data), 0, 8), lowercase).

nb(undefined) -> <<>>;
nb(B) -> B.

%% the request carries a Via of ours whose branch holds this request's hash
looped(Msg) ->
    Hash = loop_hash(Msg),
    Own = own_addresses(),
    lists:any(
        fun(V) ->
            case chappe_sip_hdr:via(V) of
                {ok, #{host := H, params := #{<<"branch">> := Branch}} = Via} ->
                    Host = chappe_sip_uri:normalize_host(H),
                    lists:member({Host, via_port(Via)}, Own) andalso
                        branch_hash(Branch) =:= Hash;
                _ ->
                    false
            end
        end,
        vias(Msg)
    ).

%% How many times the request already went through this proxy: the Vias
%% of ours (our address, our branch) it carries. A spiral or a redirect
%% to one of our own URIs brings it back with one more.
-spec own_hops(chappe_sip_msg:msg()) -> non_neg_integer().
own_hops(Msg) ->
    Own = own_addresses(),
    length([
        V
     || V <- vias(Msg),
        {ok, #{host := H, params := #{<<"branch">> := B}} = Via} <- [
            chappe_sip_hdr:via(V)
        ],
        branch_hash(B) =/= undefined,
        lists:member({chappe_sip_uri:normalize_host(H), via_port(Via)}, Own)
    ]).

via_port(#{port := Port}) ->
    Port;
via_port(#{proto := Proto}) ->
    case chappe_sip_lib:lower(Proto) of
        <<"tls">> -> 5061;
        <<"wss">> -> 5061;
        _ -> 5060
    end.

%% ---- Max-Breadth (RFC 5393 5.3) ----

%% Parse and clamp Incoming Max-Breadth (RFC 5393 5.3.1, 5.3.3, 5.8).
%% Absent defaults to proxy_max_breadth (60); values above the configured
%% maximum are clamped to it; zero, non-digits, or repeated headers are
%% rejected.
-spec incoming_max_breadth(chappe_sip_msg:msg()) ->
    {ok, pos_integer()} | {error, bad_max_breadth}.
incoming_max_breadth(Msg) ->
    Limit = max_breadth_limit(),
    case chappe_sip_msg:get_all(<<"max-breadth">>, Msg) of
        [] ->
            {ok, Limit};
        [Raw] ->
            Trim = chappe_sip_lib:trim(Raw),
            case chappe_sip_lib:all_digits(Trim) of
                true ->
                    case binary_to_integer(Trim) of
                        N when N >= 1 -> {ok, min(N, Limit)};
                        _ -> {error, bad_max_breadth}
                    end;
                false ->
                    {error, bad_max_breadth}
            end;
        _ ->
            {error, bad_max_breadth}
    end.

max_breadth_limit() ->
    case chappe_sip_config:get(proxy_max_breadth) of
        N when is_integer(N), N >= 1 -> N;
        _ -> 60
    end.

%% Set a single Max-Breadth header value on an outgoing proxied request.
-spec set_max_breadth(pos_integer(), chappe_sip_msg:msg()) ->
    chappe_sip_msg:msg().
set_max_breadth(N, Msg) when is_integer(N), N >= 1 ->
    chappe_sip_msg:set(<<"Max-Breadth">>, integer_to_binary(N), Msg).

%% Divide Avail Max-Breadth evenly across Count concurrent branches so each
%% branch gets at least 1 and the sum equals Avail.
-spec split_breadth(non_neg_integer(), non_neg_integer()) ->
    {ok, [pos_integer()]} | insufficient.
split_breadth(_Avail, 0) ->
    {ok, []};
split_breadth(Avail, Count) when Avail < Count ->
    insufficient;
split_breadth(Avail, Count) ->
    Base = Avail div Count,
    Rem = Avail rem Count,
    {ok, lists:duplicate(Rem, Base + 1) ++ lists:duplicate(Count - Rem, Base)}.

vias(Msg) ->
    lists:append([
        chappe_sip_hdr:split_list(V)
     || V <- chappe_sip_msg:get_all(<<"via">>, Msg)
    ]).

branch_hash(<<"z9hG4bKcx", Hash:16/binary, _/binary>>) -> Hash;
branch_hash(_) -> undefined.

new_branch(Hash) ->
    Rand = binary:encode_hex(crypto:strong_rand_bytes(6), lowercase),
    <<"z9hG4bKcx", Hash/binary, ".", Rand/binary>>.

own_addresses() ->
    [
        A
     || C <- [
            chappe_sip_engine:contact(),
            chappe_sip_engine:tls_contact()
            | chappe_sip_binds:own_uris()
        ],
        {ok, A} <- [hostport(C)]
    ].

is_own_address(Uri) ->
    case hostport(Uri) of
        {ok, A} -> lists:member(A, own_addresses());
        error -> false
    end.

hostport(undefined) ->
    error;
hostport(Bin) ->
    case chappe_sip_uri:parse(chappe_sip_hdr:name_addr_uri(Bin)) of
        {ok, #{host := H} = U} ->
            Default =
                case maps:get(scheme, U, sip) of
                    sips -> 5061;
                    _ -> 5060
                end,
            {ok, {chappe_sip_uri:normalize_host(H), maps:get(port, U, Default)}};
        _ ->
            error
    end.

%% A full URI is the new Request-URI; a bare host[:port] keeps the user
%% and parameters of the Request-URI and replaces its host and port. RFC
%% 5630 5.3: a SIPS request is only forwarded to a SIPS target, and a SIP
%% request to a SIPS target keeps a SIP Request-URI but goes over TLS (the
%% third element is that TLS next hop, or undefined). A SIPS target whose
%% transport parameter names UDP is refused (RFC 3261 19.1.1).
retarget({ws, _}, Msg) ->
    {ok, Msg, undefined};
retarget({route, Uri, _RouteSet}, Msg) ->
    retarget(Uri, Msg);
retarget({flow, Uri, _Flow}, Msg) ->
    %% a binding reached over its flow: the Request-URI is its contact
    retarget(Uri, Msg);
retarget(<<"sip:", _/binary>> = Uri, Msg) ->
    case chappe_sip_uri:is_sips(chappe_sip_msg:uri(Msg)) of
        true -> {error, sips_required};
        false -> {ok, chappe_sip_msg:set_uri(Uri, Msg), undefined}
    end;
retarget(<<"sips:", Rest/binary>> = Uri, Msg) ->
    case
        {
            chappe_sip_uri:is_sips_unreliable(Uri),
            chappe_sip_uri:is_sips(chappe_sip_msg:uri(Msg))
        }
    of
        {true, _} ->
            {error, sips_unreliable_transport};
        {false, true} ->
            {ok, chappe_sip_msg:set_uri(Uri, Msg), undefined};
        {false, false} ->
            {ok, chappe_sip_msg:set_uri(<<"sip:", Rest/binary>>, Msg), Uri}
    end;
retarget(HostPort, Msg) ->
    {ok, retarget_host(HostPort, Msg), undefined}.

retarget_host(HostPort, Msg) ->
    case
        {
            chappe_sip_uri:parse(chappe_sip_msg:uri(Msg)),
            chappe_sip_uri:parse(<<"sip:", HostPort/binary>>)
        }
    of
        {{ok, U}, {ok, #{host := H} = D}} ->
            U1 = maps:remove(port, U#{host := H}),
            U2 =
                case D of
                    #{port := Port} -> U1#{port => Port};
                    _ -> U1
                end,
            chappe_sip_msg:set_uri(chappe_sip_uri:format(U2), Msg);
        _ ->
            chappe_sip_msg:set_uri(<<"sip:", HostPort/binary>>, Msg)
    end.

is_loose(Uri) ->
    case chappe_sip_uri:parse(Uri) of
        {ok, #{params := #{<<"lr">> := _}}} -> true;
        _ -> false
    end.

%% proxy_request/3 asked to stay in the path (record_route, or the old
%% remain_in_dialog)
-spec record_routes(map()) -> boolean().
record_routes(Opts) ->
    maps:get(record_route, Opts, maps:get(remain_in_dialog, Opts, false)).

%% 16.6 step 4 (and RFC 5630): the Record-Route is a SIPS URI, our TLS
%% address, when the forwarded request's Request-URI or top Route is a SIPS
%% URI, and a SIP URI otherwise, also for a request that came over TLS
-spec rr_contact(chappe_sip_msg:msg(), binary() | undefined) ->
    binary() | undefined.
rr_contact(Msg, Local) ->
    Top =
        case chappe_sip_route:routes(Msg) of
            [R | _] -> chappe_sip_hdr:name_addr_uri(R);
            [] -> undefined
        end,
    Secure =
        chappe_sip_uri:is_sips(chappe_sip_msg:uri(Msg)) orelse
            chappe_sip_uri:is_sips(Top),
    case Secure andalso chappe_sip_binds:contact_or_primary(Local, true) of
        Tls when is_binary(Tls) -> Tls;
        _ -> chappe_sip_binds:contact_or_primary(Local, false)
    end.

%% a WS target goes over its flow. Otherwise the top Route is the next hop
%% when there is one: a loose router (;lr) keeps the Request-URI, a strict
%% one takes it, the Request-URI going to the end of the Route set (16.6
%% step 6). With no Route the Request-URI is the next hop, or the SIPS
%% target a SIP request goes to over TLS.
-spec next_hop(term(), binary() | undefined, chappe_sip_msg:msg()) ->
    {term(), chappe_sip_msg:msg()}.
next_hop({ws, _} = D, _Via, Msg) ->
    {D, Msg};
next_hop({flow, _Uri, Flow}, _Via, Msg) ->
    %% RFC 5626 5.3: a binding's flow is the way to reach it
    {chappe_sip_flow:flow_route(Flow), Msg};
next_hop({route, _Uri, RouteSet}, Via, Msg) ->
    %% RFC 3261 16.6 step 6: a route set toward the target goes ahead of
    %% the Route headers the request still carries
    Msg1 = chappe_sip_route:set_routes(
        RouteSet ++ chappe_sip_route:routes(Msg), Msg
    ),
    next_hop(undefined, Via, Msg1);
next_hop(_Dest, Via, Msg) ->
    case chappe_sip_route:routes(Msg) of
        [] when is_binary(Via) ->
            {Via, Msg};
        [] ->
            {chappe_sip_msg:uri(Msg), Msg};
        [Top | Rest] ->
            TopUri = chappe_sip_hdr:name_addr_uri(Top),
            case is_loose(TopUri) of
                true ->
                    {TopUri, Msg};
                false ->
                    RUri = chappe_sip_msg:uri(Msg),
                    Msg1 = chappe_sip_route:set_routes(
                        Rest ++ [<<"<", RUri/binary, ">">>],
                        chappe_sip_msg:set_uri(TopUri, Msg)
                    ),
                    {TopUri, Msg1}
            end
    end.

%% 16.6 step 4 and RFC 5658: our Record-Route names the address each side
%% reaches us at. When the request came to one address (or transport, or
%% the local side of a NAT) and leaves from another, two Record-Routes go
%% in, the inbound one first and the outbound one on top (RFC 5658 5), so
%% neither side's route set is rewritten in the responses.
-spec add_record_route(map(), chappe_sip_msg:msg()) -> chappe_sip_msg:msg().
add_record_route(
    #{
        opts := Opts,
        flows := Flows,
        route := Route,
        out_local := OutLocal,
        in_tls := InTls,
        local := Local,
        source := Source
    },
    Msg
) ->
    case record_routes(Opts) of
        true ->
            CallId = chappe_sip_msg:call_id(Msg),
            Out = chappe_sip_binds:for_peer(
                rr_contact(Msg, OutLocal),
                hop_host(Route)
            ),
            In = in_contact(InTls, Local, Source),
            RRs =
                case same_address(In, Out) of
                    true -> [Out];
                    false -> [In, Out]
                end,
            lists:foldl(
                fun(C, M) ->
                    chappe_sip_msg:prepend(
                        <<"Record-Route">>,
                        chappe_sip_route:record_route(C, Flows, CallId),
                        M
                    )
                end,
                Msg,
                RRs
            );
        false ->
            Msg
    end.

in_contact(InTls, Local, Source) ->
    C =
        case chappe_sip_binds:contact_or_primary(Local, InTls) of
            undefined -> chappe_sip_binds:contact_or_primary(Local, false);
            U -> U
        end,
    chappe_sip_binds:for_peer(C, Source).

same_address(A, B) when is_binary(A), is_binary(B) ->
    chappe_sip_hdr:name_addr_uri(A) =:= chappe_sip_hdr:name_addr_uri(B);
same_address(_, _) ->
    true.

%% the next hop as a URI, and its host, when it is one
-spec hop_uri(term()) -> binary() | undefined.
hop_uri(Route) when is_binary(Route) -> Route;
hop_uri(_Route) -> undefined.

hop_host(Route) when is_binary(Route) ->
    case chappe_sip_uri:parse(chappe_sip_hdr:name_addr_uri(Route)) of
        {ok, #{host := H}} -> H;
        _ -> undefined
    end;
hop_host(_Route) ->
    undefined.

-spec drop_self_route(chappe_sip_msg:msg()) -> chappe_sip_msg:msg().
drop_self_route(Msg) ->
    case chappe_sip_route:routes(Msg) of
        [Top | Rest] ->
            case is_own_address(chappe_sip_hdr:name_addr_uri(Top)) of
                true -> chappe_sip_route:set_routes(Rest, Msg);
                false -> Msg
            end;
        [] ->
            Msg
    end.

-spec reason(100..699) -> binary().
reason(408) -> <<"Request Timeout">>;
reason(440) -> <<"Max-Breadth Exceeded">>;
reason(500) -> <<"Server Internal Error">>;
reason(_) -> <<>>.

-spec timer_c(map()) -> pos_integer().
timer_c(Opts) ->
    case maps:get(timer_c, Opts, undefined) of
        T when is_integer(T), T > 0 -> T;
        _ -> chappe_sip_config:get(timer_c_ms)
    end.

-spec after_ms(integer(), pos_integer() | undefined) -> integer() | undefined.
after_ms(_Now, undefined) -> undefined;
after_ms(Now, Ms) -> Now + Ms.

%% the WS flow a target is reached over, if any
-spec down_flow(term()) -> integer() | undefined.
down_flow({ws, F}) -> F;
down_flow({flow, _Uri, F}) when is_integer(F) -> F;
down_flow(_Dest) -> undefined.

%% the WS flow the request came in on, if any
-spec up_flow(chappe_sip_req:req()) -> integer() | undefined.
up_flow(Req) ->
    case maps:get(flow, chappe_sip_req:meta(Req), undefined) of
        Flow when is_integer(Flow) -> Flow;
        _ -> undefined
    end.

%% send_request options for one proxy branch
-spec branch_opts(term(), binary(), binary() | undefined) -> map().
branch_opts(Dest, Hash, Local) ->
    Opts0 =
        case down_flow(Dest) of
            undefined -> #{branch => new_branch(Hash)};
            _ -> #{}
        end,
    case Local of
        undefined -> Opts0;
        _ -> Opts0#{local => Local}
    end.

%% 16.6 steps 3 and 4: Max-Forwards, Max-Breadth (RFC 5393 5.3.3), our own
%% Route off the top (16.4), then the media anchor.
-spec prepare(chappe_sip_msg:msg(), map()) ->
    {ok, chappe_sip_msg:msg(), pos_integer()} | {error, term()}.
prepare(Msg, Opts) ->
    case chappe_sip_msg:decr_max_forwards(Msg) of
        {ok, M1} ->
            case incoming_max_breadth(M1) of
                {ok, MB} ->
                    M1a = drop_self_route(M1),
                    case chappe_sip_proxy_dialog:anchor_request(Opts, M1a) of
                        {ok, M2} -> {ok, M2, MB};
                        Err -> Err
                    end;
                {error, bad_max_breadth} ->
                    {error, bad_max_breadth}
            end;
        {error, loop_detected} ->
            {error, loop_detected}
    end.

-spec relay_answered(non_neg_integer(), map(), 100..699, binary()) -> term().
relay_answered(ServerTxn, Opts, Status, Raw) ->
    relay(
        ServerTxn,
        Status,
        chappe_sip_route:strip_via(
            chappe_sip_proxy_dialog:answer_sdp(Opts, Status, Raw)
        )
    ).

-spec relay(non_neg_integer(), 100..699, binary()) -> term().
relay(ServerTxn, Status, Raw) ->
    chappe_sip_engine:relay_response(ServerTxn, Status, Raw).

-spec respond(non_neg_integer(), 100..699, binary()) -> term().
respond(ServerTxn, Status, Reason) ->
    chappe_sip_engine:dialog_respond(
        ServerTxn, Status, Reason, <<>>, <<>>, <<>>
    ).

-spec min_deadline([integer() | undefined]) -> integer() | undefined.
min_deadline(List) ->
    case [T || T <- List, is_integer(T)] of
        [] -> undefined;
        Ts -> lists:min(Ts)
    end.
