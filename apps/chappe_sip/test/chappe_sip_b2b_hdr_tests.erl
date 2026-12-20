%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% B2BUA header relay rules (RFC 5876, RFC 8217, RFC 8606, RFC 9366).
-module(chappe_sip_b2b_hdr_tests).
-include_lib("eunit/include/eunit.hrl").

%% RFC 5876 4.1 & 4.5: filter PAI/PPI to at most one sip|sips and one tel
%% URI, drop unknown schemes and duplicates, and never emit both PAI and
%% PPI on the same outgoing request.
%% req: R5876-01 R5876-02
proxy_request_identity_rfc5876_test() ->
    %% Both PAI and PPI present: PAI filtered and kept, PPI dropped (4.1)
    Req1 = make_req([
        {<<"P-Asserted-Identity">>,
            <<"<http://bad.example/>, <sip:a@example.com>, <sips:a@example.com>, <tel:+33123456789>, <tel:+33999999999>">>},
        {<<"P-Preferred-Identity">>, <<"<sip:pref@example.com>">>},
        {<<"X-Keep">>, <<"yes">>}
    ]),
    Out1 = chappe_sip_b2b_hdr:proxy_request_headers(
        Req1, #{proxy_request_headers => all}
    ),
    ?assertEqual(
        [<<"<sip:a@example.com>">>, <<"<tel:+33123456789>">>],
        [V || {<<"P-Asserted-Identity">>, V} <- Out1]
    ),
    ?assertEqual([], [V || {<<"P-Preferred-Identity">>, V} <- Out1]),
    ?assertEqual([<<"yes">>], [V || {<<"X-Keep">>, V} <- Out1]),

    %% Only PPI present (or PAI had only unsupported schemes): PPI filtered
    Req2 = make_req([
        {<<"P-Asserted-Identity">>, <<"<http://bad.example/>">>},
        {<<"P-Preferred-Identity">>,
            <<"<mailto:x@example.com>, <sips:pref@example.com>, <sip:dup@example.com>">>}
    ]),
    Out2 = chappe_sip_b2b_hdr:proxy_request_headers(
        Req2, #{proxy_request_headers => all}
    ),
    ?assertEqual([], [V || {<<"P-Asserted-Identity">>, V} <- Out2]),
    ?assertEqual(
        [<<"<sips:pref@example.com>">>],
        [V || {<<"P-Preferred-Identity">>, V} <- Out2]
    ),

    %% Privacy: id strips both PAI and PPI
    Req3 = make_req([
        {<<"Privacy">>, <<"id">>},
        {<<"P-Asserted-Identity">>, <<"<sip:a@example.com>">>},
        {<<"P-Preferred-Identity">>, <<"<sip:pref@example.com>">>}
    ]),
    Out3 = chappe_sip_b2b_hdr:proxy_request_headers(
        Req3, #{proxy_request_headers => all, privacy => true}
    ),
    ?assertEqual([], [V || {<<"P-Asserted-Identity">>, V} <- Out3]),
    ?assertEqual([], [V || {<<"P-Preferred-Identity">>, V} <- Out3]).

%% RFC 5876 1 & 5: P-Asserted-Identity and P-Preferred-Identity are excluded
%% from proxied responses (both `all' and named lists).
%% req: R5876-01
proxy_response_excludes_identity_rfc5876_test() ->
    {ok, BMsg} = chappe_sip_msg:parse(<<
        "SIP/2.0 200 OK\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bK1\r\n"
        "From: <sip:a@example.com>;tag=a\r\n"
        "To: <sip:b@example.com>;tag=b\r\n"
        "Call-ID: c-resp\r\nCSeq: 1 INVITE\r\n"
        "P-Asserted-Identity: <sip:b@example.com>\r\n"
        "P-Preferred-Identity: <sip:b-pref@example.com>\r\n"
        "X-Tag: ok\r\nContent-Length: 0\r\n\r\n"
    >>),
    OutAll = chappe_sip_b2b_hdr:proxy_response_headers(
        BMsg, #{proxy_response_headers => all}
    ),
    ?assertEqual(
        [],
        [
            N
         || {N, _} <- OutAll,
            lists:member(
                string:lowercase(N),
                [<<"p-asserted-identity">>, <<"p-preferred-identity">>]
            )
        ]
    ),
    ?assertEqual([<<"ok">>], [V || {<<"X-Tag">>, V} <- OutAll]),
    OutNamed = chappe_sip_b2b_hdr:proxy_response_headers(
        BMsg,
        #{
            proxy_response_headers => [
                <<"P-Asserted-Identity">>,
                <<"P-Preferred-Identity">>,
                <<"X-Tag">>
            ]
        }
    ),
    ?assertEqual([{<<"X-Tag">>, <<"ok">>}], OutNamed).

%% RFC 8606 4 & RFC 9366 3: Q.850 Reason location= parameter is preserved
%% intact; duplicate SIP or Q.850 values and invalid protocol tokens are
%% dropped.
%% req: R8606-01 R3326-04
reason_rfc8606_rfc9366_test() ->
    Req = make_req([
        {<<"Reason">>, <<"Q.850;cause=16;location=LN;text=\"Normal\"">>},
        {<<"Reason">>, <<"Q.850;cause=31;location=TN">>},
        {<<"Reason">>, <<"SIP;cause=200;text=\"Call completed elsewhere\"">>},
        {<<"Reason">>, <<"bad proto;cause=1">>}
    ]),
    ?assertEqual(
        [
            {<<"Reason">>, <<"Q.850;cause=16;location=LN;text=\"Normal\"">>},
            {<<"Reason">>,
                <<"SIP;cause=200;text=\"Call completed elsewhere\"">>}
        ],
        chappe_sip_b2b_hdr:reason_headers(Req)
    ).

%% RFC 8217 3: bare From/To addr-spec containing comma, semicolon, or
%% question mark is enclosed in angle brackets when building UAC requests.
%% req: R8217-01
uac_from_to_bracketing_rfc8217_test() ->
    F1 = chappe_sip_uac_req:build_from(
        #{from => <<"sip:a@example.com;user=phone">>}, <<"sip:x@127.0.0.1">>
    ),
    ?assertMatch(<<"<sip:a@example.com;user=phone>;tag=", _/binary>>, F1),
    F2 = chappe_sip_uac_req:build_from(
        #{from => <<"sip:a@example.com?Subject=Hi">>}, <<"sip:x@127.0.0.1">>
    ),
    ?assertMatch(<<"<sip:a@example.com?Subject=Hi>;tag=", _/binary>>, F2),
    F3 = chappe_sip_uac_req:build_from(
        #{from => <<"sip:a,b@example.com">>}, <<"sip:x@127.0.0.1">>
    ),
    ?assertMatch(<<"<sip:a,b@example.com>;tag=", _/binary>>, F3),
    T1 = chappe_sip_uac_req:build_to(
        #{to => <<"sip:b@example.com?Replaces=abc">>}, <<"sip:b@example.com">>
    ),
    ?assertEqual(<<"<sip:b@example.com?Replaces=abc>">>, T1),
    T2 = chappe_sip_uac_req:build_to(
        #{to => <<"sip:b@example.com;user=phone">>}, <<"sip:b@example.com">>
    ),
    ?assertEqual(<<"<sip:b@example.com;user=phone>">>, T2),
    %% plain addr-spec without delimiters or already-bracketed stays valid
    T3 = chappe_sip_uac_req:build_to(
        #{to => <<"\"Bob\" <sip:b@example.com>">>}, <<"sip:b@example.com">>
    ),
    ?assertEqual(<<"\"Bob\" <sip:b@example.com>">>, T3).

make_req(Extra) ->
    Lines = iolist_to_binary([[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Extra]),
    Raw = <<
        "INVITE sip:b@example.com SIP/2.0\r\n"
        "Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bK1\r\n"
        "From: <sip:a@example.com>;tag=a\r\n"
        "To: <sip:b@example.com>\r\n"
        "Call-ID: c-b2b-hdr\r\nCSeq: 1 INVITE\r\n",
        Lines/binary,
        "Content-Length: 0\r\n\r\n"
    >>,
    {ok, Msg} = chappe_sip_msg:parse(Raw),
    chappe_sip_req:new(Msg, 1, #{}).
