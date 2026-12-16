%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Protocol-path NOTIFY authorization (RFC 6665 4.1.3).
%%
%% Enforces peer and authentication policy directly on incoming NOTIFY
%% requests in chappe_sip_subscriber and chappe_sip_refer_notify before
%% dialog state changes or owner delivery.
%%
%% Supported notify_auth options (per subscription/REFER or via the
%% chappe_sip application env key `notify_auth'):
%%   - `peer' (default): binds the subscription to the expected peer
%%     transport flow (when originated over a flow), TLS non-downgrade
%%     (for sips:/transport=tls targets), and expected peer IP address(es).
%%   - `#{realm := Realm, secret := PwFun}': RFC 3261 22.2 Digest
%%     authentication; unauthenticated NOTIFYs are challenged 401 with
%%     WWW-Authenticate and never delivered.
%%   - `fun((Req) -> ok | true | {ok, User} | false | {reject, Code, Reason}
%%                   | {reject, Code, Reason, Hdrs})': custom verifier
%%     (fail-closed to 403 on false or exception).
-module(chappe_sip_notify_auth).

-export([policy/2, dialog_policy/2, authorize/3]).
-export_type([policy/0, auth_opt/0]).

-type auth_opt() ::
    peer
    | #{
        realm := binary(),
        secret := fun((binary()) -> {ok, binary()} | {ha1, binary()} | error)
    }
    | fun(
        (chappe_sip_req:req()) ->
            ok
            | true
            | {ok, term()}
            | false
            | {reject, 400..699, binary()}
            | {reject, 400..699, binary(), [{binary(), binary()}]}
    ).

-type policy() :: #{
    mode := auth_opt(),
    flow := non_neg_integer() | undefined,
    tls_required := boolean(),
    ips := [binary()]
}.

-spec policy(binary(), map()) -> policy().
policy(Uri, Opts) ->
    Hop = first_hop(Uri, Opts),
    #{
        mode => auth_mode(Opts),
        flow => maps:get(flow, Opts, undefined),
        tls_required => chappe_sip_uri:is_secure(Hop),
        ips => uri_ips(Hop)
    }.

-spec dialog_policy(chappe_sip_dialog:dialog(), map()) -> policy().
dialog_policy(Dialog, Opts) ->
    Contact = chappe_sip_dialog:local_contact(Dialog),
    Tls = is_binary(Contact) andalso chappe_sip_uri:is_secure(Contact),
    #{
        mode => auth_mode(Opts),
        flow => maps:get(flow, Opts, undefined),
        tls_required => Tls,
        ips => []
    }.

%% Check an incoming NOTIFY against Policy. On failure, sends the SIP
%% rejection response (401/403/400) directly and returns `rejected'.
-spec authorize(chappe_sip_req:req(), chappe_sip_res:res(), policy()) ->
    {ok, binary() | term() | undefined} | rejected.
authorize(
    Req, Res, #{flow := Flow, tls_required := TlsReq, mode := Mode} = Pol
) ->
    case check_transport(Req, Flow, TlsReq) of
        ok ->
            check_mode(Mode, Req, Res, Pol);
        {reject, Code, Reason} ->
            _ = chappe_sip_res:send(Res, Code, #{reason => Reason}),
            rejected
    end.

auth_mode(Opts) ->
    case maps:find(notify_auth, Opts) of
        {ok, Mode} -> Mode;
        error -> application:get_env(chappe_sip, notify_auth, peer)
    end.

check_transport(Req, Flow, TlsReq) ->
    Meta = chappe_sip_req:meta(Req),
    case check_flow(Flow, maps:get(flow, Meta, undefined)) of
        ok -> check_tls(TlsReq, maps:get(transport, Meta, undefined));
        Err -> Err
    end.

check_flow(undefined, _Got) ->
    ok;
check_flow(Flow, Flow) ->
    ok;
check_flow(_Flow, _Other) ->
    {reject, 403, <<"Forbidden">>}.

check_tls(false, _Tr) ->
    ok;
check_tls(true, <<"tls">>) ->
    ok;
check_tls(true, <<"wss">>) ->
    ok;
check_tls(true, _Other) ->
    {reject, 403, <<"Forbidden">>}.

check_mode(#{realm := _, secret := _} = Digest, Req, Res, _Pol) ->
    case chappe_sip_esc:authenticate(Digest, Req) of
        {ok, User} ->
            {ok, User};
        {reject, 401, Hdrs} ->
            _ = chappe_sip_res:send(Res, 401, #{
                reason => <<"Unauthorized">>, headers => Hdrs
            }),
            rejected;
        {reject, 400, Hdrs} ->
            _ = chappe_sip_res:send(Res, 400, #{
                reason => <<"Bad Request">>, headers => Hdrs
            }),
            rejected
    end;
check_mode(Fun, Req, Res, _Pol) when is_function(Fun, 1) ->
    Result =
        try
            Fun(Req)
        catch
            _:_ -> false
        end,
    case Result of
        ok ->
            {ok, undefined};
        true ->
            {ok, undefined};
        {ok, User} ->
            {ok, User};
        {reject, Code, Reason} when is_integer(Code), is_binary(Reason) ->
            _ = chappe_sip_res:send(Res, Code, #{reason => Reason}),
            rejected;
        {reject, Code, Reason, Hdrs} when
            is_integer(Code), is_binary(Reason), is_list(Hdrs)
        ->
            _ = chappe_sip_res:send(Res, Code, #{
                reason => Reason, headers => Hdrs
            }),
            rejected;
        _ ->
            _ = chappe_sip_res:send(Res, 403, #{reason => <<"Forbidden">>}),
            rejected
    end;
check_mode(_Peer, Req, Res, #{ips := Expected}) ->
    case check_source_ip(chappe_sip_req:source_ip(Req), Expected) of
        ok ->
            {ok, undefined};
        reject ->
            _ = chappe_sip_res:send(Res, 403, #{reason => <<"Forbidden">>}),
            rejected
    end.

check_source_ip(_Src, []) ->
    ok;
check_source_ip(undefined, _Expected) ->
    ok;
check_source_ip(Src, Expected) when is_binary(Src) ->
    case lists:member(canonical_ip(Src), Expected) of
        true -> ok;
        false -> reject
    end.

first_hop(_Uri, #{proxy := Proxy}) when is_binary(Proxy) ->
    Proxy;
first_hop(Uri, #{route_set := [First | _]}) when is_binary(First) ->
    case chappe_sip_hdr:name_addr_uri(First) of
        <<>> -> Uri;
        U -> U
    end;
first_hop(Uri, _Opts) ->
    Uri.

uri_ips(Uri) ->
    case chappe_sip_uri:parse(Uri) of
        {ok, #{host := Host}} -> resolve_host(Host);
        _ -> []
    end.

resolve_host(Host) ->
    Str = binary_to_list(strip_brackets(Host)),
    case inet:parse_address(Str) of
        {ok, Addr} ->
            [ip_bin(Addr)];
        {error, _} ->
            V4 = lookup_addrs(Str, inet),
            V6 = lookup_addrs(Str, inet6),
            lists:usort([ip_bin(A) || A <- V4 ++ V6])
    end.

lookup_addrs(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Addrs} -> Addrs;
        {error, _} -> []
    end.

canonical_ip(Bin) ->
    Str = binary_to_list(strip_brackets(Bin)),
    case inet:parse_address(Str) of
        {ok, Addr} -> ip_bin(Addr);
        {error, _} -> Bin
    end.

%% Normalize IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) to IPv4 so
%% dual-stack sockets match IPv4 targets cleanly.
ip_bin({0, 0, 0, 0, 0, 16#FFFF, Hi, Lo}) ->
    ip_bin({Hi bsr 8, Hi band 16#FF, Lo bsr 8, Lo band 16#FF});
ip_bin(Addr) ->
    list_to_binary(inet:ntoa(Addr)).

strip_brackets(<<"[", Rest/binary>>) ->
    case binary:split(Rest, <<"]">>) of
        [Inner, _] -> Inner;
        _ -> Rest
    end;
strip_brackets(Bin) ->
    Bin.
