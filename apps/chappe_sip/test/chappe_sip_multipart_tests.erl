%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

-module(chappe_sip_multipart_tests).
-include_lib("eunit/include/eunit.hrl").

sdp(Tag) ->
    <<
        "v=0\r\no=",
        Tag/binary,
        " 0 0 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
        "t=0 0\r\nm=audio 40000 RTP/AVP 0\r\n"
    >>.

invite_msg(CT, Body, ExtraHdrs) ->
    HdrLines = [
        [N, <<": ">>, V, <<"\r\n">>]
     || {N, V} <- ExtraHdrs
    ],
    CTLine =
        case CT of
            undefined -> <<>>;
            _ -> <<"Content-Type: ", CT/binary, "\r\n">>
        end,
    Raw = iolist_to_binary([
        <<"INVITE sip:bob@example.com SIP/2.0\r\n">>,
        <<"Via: SIP/2.0/UDP 127.0.0.1:5060;branch=z9hG4bKmp1\r\n">>,
        <<"Max-Forwards: 70\r\n">>,
        <<"From: <sip:alice@example.com>;tag=a1\r\n">>,
        <<"To: <sip:bob@example.com>\r\n">>,
        <<"Call-ID: mp-test@example.com\r\n">>,
        <<"CSeq: 1 INVITE\r\n">>,
        HdrLines,
        CTLine,
        <<"Content-Length: ">>,
        integer_to_binary(byte_size(Body)),
        <<"\r\n\r\n">>,
        Body
    ]),
    {ok, Msg} = chappe_sip_msg:parse(Raw),
    Msg.

%% RFC 5621 4.1 & 4.2: nested multipart/mixed containing multipart/alternative;
%% RFC 5621 6.1: multipart/alternative picks the LAST understood SDP part.
%% req: R5621-01
nested_and_alternative_selection_test() ->
    Sdp1 = sdp(<<"first">>),
    Sdp2 = sdp(<<"richest">>),
    AltBody = <<
        "--alt1\r\n"
        "Content-Type: application/sdp\r\n\r\n",
        Sdp1/binary,
        "\r\n--alt1\r\n"
        "Content-Type: application/sdp\r\n\r\n",
        Sdp2/binary,
        "\r\n--alt1\r\n"
        "Content-Type: application/x-future-sdp\r\n\r\n"
        "future\r\n"
        "--alt1--\r\n"
    >>,
    MixedBody = <<
        "--mix1\r\n"
        "Content-Type: application/x-loc\r\n"
        "Content-Disposition: render;handling=optional\r\n\r\n"
        "loc\r\n"
        "--mix1\r\n"
        "Content-Type: multipart/alternative;boundary=alt1\r\n\r\n",
        AltBody/binary,
        "\r\n--mix1--\r\n"
    >>,
    CT = <<"multipart/mixed;boundary=mix1">>,
    {ok, Parts} = chappe_sip_multipart:parse(CT, MixedBody),
    ?assertEqual(4, length(Parts)),
    ?assertEqual({ok, Sdp2}, chappe_sip_multipart:extract_sdp(CT, MixedBody)),
    Msg = invite_msg(CT, MixedBody, []),
    ?assertEqual(ok, chappe_sip_multipart:check_session_body(Msg)),
    ?assertEqual({ok, Sdp2}, chappe_sip_multipart:extract_sdp(Msg)).

%% RFC 5621 4.2 & 10: unknown multipart subtypes are treated as multipart/mixed.
%% req: R5621-01
unknown_multipart_subtype_as_mixed_test() ->
    Sdp = sdp(<<"rel">>),
    Body = <<
        "--rel1\r\n"
        "Content-Type: application/sdp\r\n\r\n",
        Sdp/binary,
        "\r\n--rel1\r\n"
        "Content-Type: application/x-extra\r\n"
        "Content-Disposition: render;handling=optional\r\n\r\n"
        "extra\r\n"
        "--rel1--\r\n"
    >>,
    CT = <<"multipart/related;boundary=rel1">>,
    Msg = invite_msg(CT, Body, []),
    ?assertEqual(ok, chappe_sip_multipart:check_session_body(Msg)),
    ?assertEqual({ok, Sdp}, chappe_sip_multipart:extract_sdp(Msg)).

%% Bounded recursion: depth > 4 and > 16 total parts across nested levels fail.
depth_and_total_part_bounds_test() ->
    Wrap = fun(N, Inner) ->
        B = <<"b", (integer_to_binary(N))/binary>>,
        Body = <<
            "--",
            B/binary,
            "\r\n"
            "Content-Type: multipart/mixed;boundary=b",
            (integer_to_binary(N + 1))/binary,
            "\r\n\r\n",
            Inner/binary,
            "\r\n--",
            B/binary,
            "--\r\n"
        >>,
        Body
    end,
    Leaf = <<"--b5\r\nContent-Type: application/sdp\r\n\r\nv=0\r\n--b5--\r\n">>,
    Deep = Wrap(1, Wrap(2, Wrap(3, Wrap(4, Leaf)))),
    ?assertEqual(
        {error, max_depth},
        chappe_sip_multipart:parse(<<"multipart/mixed;boundary=b1">>, Deep)
    ),
    %% 17 leaf parts split across 2 nested multiparts exceeds total MAX_PARTS=16
    MakeParts = fun(B, Count) ->
        iolist_to_binary([
            [
                <<"--", B/binary, "\r\nContent-Type: text/plain\r\n\r\nx\r\n">>
             || _ <- lists:seq(1, Count)
            ],
            <<"--", B/binary, "--\r\n">>
        ])
    end,
    NestedOver = <<
        "--o\r\nContent-Type: multipart/mixed;boundary=i1\r\n\r\n",
        (MakeParts(<<"i1">>, 9))/binary,
        "\r\n--o\r\nContent-Type: multipart/mixed;boundary=i2\r\n\r\n",
        (MakeParts(<<"i2">>, 9))/binary,
        "\r\n--o--\r\n"
    >>,
    ?assertEqual(
        {error, too_many_parts},
        chappe_sip_multipart:parse(<<"multipart/mixed;boundary=o">>, NestedOver)
    ).

%% RFC 5621 8.3: multipart/alternative uses outer handling, ignoring inner.
%% req: R5621-02
alternative_outer_handling_test() ->
    Sdp = sdp(<<"alt">>),
    %% Unknown part marked handling=required inside multipart/alternative is
    %% fine because the SDP alternative is understood.
    AltOk = <<
        "--a1\r\n"
        "Content-Type: application/x-unknown\r\n"
        "Content-Disposition: session;handling=required\r\n\r\n"
        "nope\r\n"
        "--a1\r\n"
        "Content-Type: application/sdp\r\n"
        "Content-Disposition: session;handling=optional\r\n\r\n",
        Sdp/binary,
        "\r\n--a1--\r\n"
    >>,
    ?assertEqual(
        ok,
        chappe_sip_multipart:check_session_body(
            invite_msg(<<"multipart/alternative;boundary=a1">>, AltOk, [])
        )
    ),
    %% No understood alternative: required outer -> unsupported (415),
    %% optional outer -> ok.
    AltBad = <<
        "--a2\r\n"
        "Content-Type: application/x-one\r\n"
        "Content-Disposition: session;handling=optional\r\n\r\n"
        "1\r\n"
        "--a2\r\n"
        "Content-Type: application/x-two\r\n"
        "Content-Disposition: session;handling=optional\r\n\r\n"
        "2\r\n"
        "--a2--\r\n"
    >>,
    ?assertEqual(
        {error, unsupported},
        chappe_sip_multipart:check_session_body(
            invite_msg(<<"multipart/alternative;boundary=a2">>, AltBad, [])
        )
    ),
    ?assertEqual(
        ok,
        chappe_sip_multipart:check_session_body(
            invite_msg(
                <<"multipart/alternative;boundary=a2">>,
                AltBad,
                [{<<"Content-Disposition">>, <<"session;handling=optional">>}]
            )
        )
    ).

%% RFC 5621 8.4 & 9.4: unsupported inner encoding/type/disposition and
%% unreferenced by-reference parts with handling=required fail (415), while
%% handling=optional or referenced by-reference parts pass.
%% req: R5621-03 R5621-04
by_reference_and_disposition_test() ->
    Sdp = sdp(<<"br">>),
    UnrefReq = <<
        "--m1\r\nContent-Type: application/sdp\r\n\r\n",
        Sdp/binary,
        "\r\n--m1\r\n"
        "Content-Type: application/resource-lists+xml\r\n"
        "Content-Disposition: by-reference\r\n"
        "Content-ID: <list1@example.com>\r\n\r\n"
        "<list/>\r\n"
        "--m1--\r\n"
    >>,
    CT = <<"multipart/mixed;boundary=m1">>,
    ?assertEqual(
        {error, unsupported},
        chappe_sip_multipart:check_session_body(invite_msg(CT, UnrefReq, []))
    ),
    ?assertEqual(
        ok,
        chappe_sip_multipart:check_session_body(
            invite_msg(CT, UnrefReq, [
                {<<"Call-Info">>, <<"<cid:list1@example.com>">>}
            ])
        )
    ),
    UnrefOpt = binary:replace(
        UnrefReq,
        <<"by-reference">>,
        <<"by-reference;handling=optional">>
    ),
    ?assertEqual(
        ok,
        chappe_sip_multipart:check_session_body(invite_msg(CT, UnrefOpt, []))
    ),
    %% Incompatible required disposition on SDP (render) -> unsupported
    ?assertEqual(
        {error, unsupported},
        chappe_sip_multipart:check_session_body(
            invite_msg(
                <<"application/sdp">>,
                Sdp,
                [{<<"Content-Disposition">>, <<"render;handling=required">>}]
            )
        )
    ),
    %% Inner non-identity Content-Encoding with required handling -> unsupported
    BadEnc = <<
        "--m1\r\nContent-Type: application/sdp\r\n"
        "Content-Encoding: gzip\r\n\r\n",
        Sdp/binary,
        "\r\n--m1--\r\n"
    >>,
    ?assertEqual(
        {error, unsupported},
        chappe_sip_multipart:check_session_body(invite_msg(CT, BadEnc, []))
    ).
