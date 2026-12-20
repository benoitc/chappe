%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% chappe_sip_sdp (what the stack reads out of SDP) and
%% chappe_sip_media:bypass/2 (direct or anchored media).
-module(chappe_sip_sdp_tests).

-include_lib("eunit/include/eunit.hrl").

sdp(Addr) -> sdp(Addr, <<"RTP/AVP">>, []).

sdp(Addr, Proto, Extra) ->
    Family =
        case binary:match(Addr, <<":">>) of
            nomatch -> <<"IP4">>;
            _ -> <<"IP6">>
        end,
    iolist_to_binary(
        [
            <<"v=0\r\no=- 1 2 IN ">>,
            Family,
            <<" ">>,
            Addr,
            <<"\r\ns=-\r\n">>,
            <<"c=IN ">>,
            Family,
            <<" ">>,
            Addr,
            <<"\r\nt=0 0\r\n">>,
            <<"m=audio 4000 ">>,
            Proto,
            <<" 0\r\n">>,
            [[L, <<"\r\n">>] || L <- Extra]
        ]
    ).

origin_test() ->
    ?assertEqual(
        <<"- 1 2 IN IP4 192.0.2.1">>,
        chappe_sip_sdp:origin(sdp(<<"192.0.2.1">>))
    ),
    ?assertEqual(undefined, chappe_sip_sdp:origin(<<"v=0\r\n">>)).

on_hold_test() ->
    ?assertNot(chappe_sip_sdp:on_hold(sdp(<<"192.0.2.1">>))),
    ?assert(
        chappe_sip_sdp:on_hold(
            sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=sendonly">>])
        )
    ),
    ?assert(
        chappe_sip_sdp:on_hold(
            sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=inactive">>])
        )
    ),
    ?assertNot(
        chappe_sip_sdp:on_hold(
            sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=recvonly">>])
        )
    ),
    %% a session-level direction holds for the m-line
    Sess = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\na=sendonly\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n"
    >>,
    ?assert(chappe_sip_sdp:on_hold(Sess)),
    ?assertNot(chappe_sip_sdp:on_hold(<<>>)).

%% the live audio m-lines that are inactive, from 1: a session-level
%% direction counts, a rejected stream and video do not
inactive_audio_test() ->
    Sdp = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\na=inactive\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\n"
        "m=audio 4000 RTP/AVP 0\r\n"
        "m=audio 0 RTP/AVP 0\r\n"
        "m=video 4002 RTP/AVP 96\r\n"
        "m=audio 4004 RTP/AVP 0\r\na=sendonly\r\n"
        "m=audio 4006 RTP/AVP 0\r\na=inactive\r\n"
    >>,
    ?assertEqual([1, 5], chappe_sip_sdp:inactive_audio(Sdp)),
    ?assertEqual([], chappe_sip_sdp:inactive_audio(sdp(<<"192.0.2.1">>))),
    ?assertEqual([], chappe_sip_sdp:inactive_audio(<<>>)).

%% an m= line too short to parse still counts as a section: the indexes
%% are the ones set_directions/3 rewrites
inactive_audio_malformed_m_line_test() ->
    Sdp = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\n"
        "m=audio\r\n"
        "m=audio 4002 RTP/AVP 0\r\na=inactive\r\n"
    >>,
    ?assertEqual([2], chappe_sip_sdp:inactive_audio(Sdp)),
    Out = chappe_sip_sdp:set_directions(Sdp, [2], <<"sendonly">>),
    ?assertEqual(
        <<
            "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
            "c=IN IP4 192.0.2.1\r\nt=0 0\r\n"
            "m=audio\r\n"
            "m=audio 4002 RTP/AVP 0\r\na=sendonly\r\n"
        >>,
        Out
    ).

%% of two session-level directions the last one holds, for parse/1 as
%% for hold/2
session_direction_last_test() ->
    Sdp = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\na=sendonly\r\na=inactive\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n"
    >>,
    {_, [#{dir := Dir}]} = chappe_sip_sdp:parse(Sdp),
    ?assertEqual(inactive, Dir),
    ?assertEqual([1], chappe_sip_sdp:inactive_audio(Sdp)),
    %% hold/2 reads it as inactive too: unhold makes it recvonly
    {_, [#{dir := Unheld}]} = chappe_sip_sdp:parse(
        chappe_sip_sdp:hold(Sdp, false)
    ),
    ?assertEqual(recvonly, Unheld).

%% m-lines Ns get direction Dir in place, the others and the session as
%% they were
set_directions_test() ->
    Sdp = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\n"
        "m=audio 4000 RTP/AVP 0\r\na=inactive\r\na=ptime:20\r\n"
        "m=audio 4002 RTP/AVP 0\r\na=inactive\r\n"
        "m=audio 4004 RTP/AVP 0\r\n"
    >>,
    Out = chappe_sip_sdp:set_directions(Sdp, [1, 3], <<"sendonly">>),
    ?assertEqual(
        <<
            "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
            "c=IN IP4 192.0.2.1\r\nt=0 0\r\n"
            "m=audio 4000 RTP/AVP 0\r\na=sendonly\r\na=ptime:20\r\n"
            "m=audio 4002 RTP/AVP 0\r\na=inactive\r\n"
            "m=audio 4004 RTP/AVP 0\r\na=sendonly\r\n"
        >>,
        Out
    ),
    ?assertEqual([2], chappe_sip_sdp:inactive_audio(Out)).

webrtc_test() ->
    ?assertNot(chappe_sip_sdp:webrtc(sdp(<<"192.0.2.1">>))),
    ?assert(
        chappe_sip_sdp:webrtc(sdp(<<"192.0.2.1">>, <<"UDP/TLS/RTP/SAVPF">>, []))
    ),
    ?assert(
        chappe_sip_sdp:webrtc(
            sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=ice-ufrag:abcd">>])
        )
    ).

connection_test() ->
    ?assertEqual(
        {192, 0, 2, 1}, chappe_sip_sdp:connection(sdp(<<"192.0.2.1">>))
    ),
    ?assertEqual(
        {16#2001, 16#db8, 0, 0, 0, 0, 0, 1},
        chappe_sip_sdp:connection(sdp(<<"2001:db8::1">>))
    ),
    ?assertEqual(undefined, chappe_sip_sdp:connection(<<"v=0\r\n">>)).

bypass(A, B) -> bypass(A, B, #{}).
bypass(A, B, Opts) -> chappe_sip_media:bypass(#{a => A, b => B}, Opts).

bypass_public_direct_test() ->
    ?assertEqual(direct, bypass(sdp(<<"192.0.2.1">>), sdp(<<"198.51.100.7">>))),
    ?assertEqual(direct, bypass(sdp(<<"192.0.2.1">>), {198, 51, 100, 7})).

bypass_webrtc_anchors_test() ->
    W = sdp(<<"192.0.2.1">>, <<"UDP/TLS/RTP/SAVPF">>, [<<"a=ice-ufrag:x">>]),
    ?assertEqual(anchor, bypass(W, sdp(<<"198.51.100.7">>))),
    ?assertEqual(anchor, bypass(sdp(<<"198.51.100.7">>), W)).

bypass_family_mismatch_anchors_test() ->
    ?assertEqual(anchor, bypass(sdp(<<"192.0.2.1">>), sdp(<<"2001:db8::1">>))).

bypass_unknown_anchors_test() ->
    ?assertEqual(anchor, bypass(sdp(<<"192.0.2.1">>), #{})).

bypass_private_test() ->
    A = sdp(<<"10.1.0.5">>),
    B = sdp(<<"10.1.7.9">>),
    %% private without a network naming both: anchor
    ?assertEqual(anchor, bypass(A, B)),
    ?assertEqual(direct, bypass(A, B, #{networks => [<<"10.1.0.0/16">>]})),
    ?assertEqual(anchor, bypass(A, B, #{networks => [<<"10.1.0.0/24">>]})),
    %% one private, one public: anchor
    ?assertEqual(
        anchor,
        bypass(
            A,
            sdp(<<"198.51.100.7">>),
            #{networks => [<<"10.0.0.0/8">>]}
        )
    ),
    ?assertEqual(
        direct,
        bypass(
            sdp(<<"fd00::1">>),
            sdp(<<"fd00::2">>),
            #{networks => [<<"fd00::/8">>]}
        )
    ),
    %% a malformed network is ignored
    ?assertEqual(
        anchor, bypass(A, B, #{networks => [<<"10.1.0.0/99">>, <<"x">>]})
    ).

bypass_nat_anchors_test() ->
    %% c= says 192.168.1.5, the INVITE came from 203.0.113.9: a NAT
    A = #{sdp => sdp(<<"192.168.1.5">>), source => <<"203.0.113.9">>},
    ?assertEqual(anchor, bypass(A, sdp(<<"198.51.100.7">>))),
    Same = #{sdp => sdp(<<"203.0.113.9">>), source => {203, 0, 113, 9}},
    ?assertEqual(direct, bypass(Same, sdp(<<"198.51.100.7">>))).

%% ---- answered/2 ----

%% an SDP of these media sections, each a list of lines (its m= first)
media_sdp(Sections) ->
    iolist_to_binary([
        <<
            "v=0\r\no=- 1 2 IN IP4 192.0.2.1\r\ns=-\r\nc=IN IP4 192.0.2.1\r\n"
            "t=0 0\r\n"
        >>,
        [[L, <<"\r\n">>] || S <- Sections, L <- S]
    ]).

%% A caller that offered speex/16000 before G.722 and was answered G.722
%% keeps G.722 and the telephone-event of its clock, the others' lines
%% gone, its own lines otherwise as they were.
answered_cuts_to_answer_test() ->
    Offer = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 96 9 120 121">>,
            <<"a=rtpmap:96 speex/16000">>,
            <<"a=fmtp:96 vbr=on">>,
            <<"a=rtpmap:9 G722/8000">>,
            <<"a=rtpmap:120 telephone-event/16000">>,
            <<"a=fmtp:120 0-16">>,
            <<"a=rtpmap:121 telephone-event/8000">>,
            <<"a=fmtp:121 0-16">>,
            <<"a=rtcp-fb:96 nack">>,
            <<"a=rtcp-fb:* ccm fir">>,
            <<"a=sendrecv">>
        ]
    ]),
    Answer = media_sdp([
        [
            <<"m=audio 5000 RTP/AVP 9 121">>,
            <<"a=rtpmap:9 g722/8000">>,
            <<"a=rtpmap:121 telephone-event/8000">>
        ]
    ]),
    ?assertEqual(
        media_sdp([
            [
                <<"m=audio 4000 RTP/AVP 9 121">>,
                <<"a=rtpmap:9 G722/8000">>,
                <<"a=rtpmap:121 telephone-event/8000">>,
                <<"a=fmtp:121 0-16">>,
                <<"a=rtcp-fb:* ccm fir">>,
                <<"a=sendrecv">>
            ]
        ]),
        chappe_sip_sdp:answered(Offer, Answer)
    ).

%% A static payload type without its rtpmap is the same codec as one the
%% answer names with it, under another number too; opus/48000/2 matches
%% case-insensitively.
answered_matches_by_codec_test() ->
    Offer = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 111 0 8">>,
            <<"a=rtpmap:111 opus/48000/2">>
        ]
    ]),
    ?assertEqual(
        media_sdp([[<<"m=audio 4000 RTP/AVP 0">>]]),
        chappe_sip_sdp:answered(
            Offer,
            media_sdp([
                [<<"m=audio 5000 RTP/AVP 0">>, <<"a=rtpmap:0 PCMU/8000">>]
            ])
        )
    ),
    ?assertEqual(
        media_sdp([
            [<<"m=audio 4000 RTP/AVP 111">>, <<"a=rtpmap:111 opus/48000/2">>]
        ]),
        chappe_sip_sdp:answered(
            Offer,
            media_sdp([
                [<<"m=audio 5000 RTP/AVP 96">>, <<"a=rtpmap:96 OPUS/48000/2">>]
            ])
        )
    ).

%% Nothing to go by leaves the offer as it is: no answer, an answer with
%% no media, a section the answer refused or has no counterpart for, one
%% with no codec in common; each section is cut by its own counterpart.
answered_keeps_offer_test() ->
    Offer = media_sdp([
        [<<"m=audio 4000 RTP/AVP 0 8">>],
        [<<"m=video 4002 RTP/AVP 96">>, <<"a=rtpmap:96 VP8/90000">>]
    ]),
    ?assertEqual(Offer, chappe_sip_sdp:answered(Offer, <<>>)),
    ?assertEqual(
        Offer,
        chappe_sip_sdp:answered(
            Offer, <<"v=0\r\no=- 1 2 IN IP4 192.0.2.1\r\ns=-\r\n">>
        )
    ),
    ?assertEqual(
        Offer,
        chappe_sip_sdp:answered(
            Offer, media_sdp([[<<"m=audio 0 RTP/AVP 8">>]])
        )
    ),
    ?assertEqual(
        Offer,
        chappe_sip_sdp:answered(
            Offer, media_sdp([[<<"m=audio 5000 RTP/AVP 18">>]])
        )
    ),
    ?assertEqual(
        media_sdp([
            [<<"m=audio 4000 RTP/AVP 8">>],
            [<<"m=video 4002 RTP/AVP 96">>, <<"a=rtpmap:96 VP8/90000">>]
        ]),
        chappe_sip_sdp:answered(
            Offer, media_sdp([[<<"m=audio 5000 RTP/AVP 8">>]])
        )
    ).

%% A re-offer that no longer lists the codec it was answered with, but
%% still its telephone-event or comfort noise, stays whole: cut to them,
%% it would carry no audio.
answered_keeps_offer_without_media_codec_test() ->
    Offer = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 0 13 101">>,
            <<"a=rtpmap:101 telephone-event/8000">>
        ]
    ]),
    Answer = media_sdp([
        [
            <<"m=audio 5000 RTP/AVP 9 13 101">>,
            <<"a=rtpmap:101 telephone-event/8000">>
        ]
    ]),
    ?assertEqual(Offer, chappe_sip_sdp:answered(Offer, Answer)).

%% ---- codecs/2 ----

%% A static payload type without a=rtpmap is named by RFC 3551 6, a
%% dynamic one by its a=rtpmap as written (channel count included), and
%% telephone-event is a codec like any other. Each codec comes once, in
%% the order of the audio m-lines and as it is first written (case and a
%% channel count of 1 aside, G722/8000 is G722); a dynamic type without
%% a=rtpmap names none.
codecs_test() ->
    Sdp = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 0 9 111 101 98">>,
            <<"a=rtpmap:111 opus/48000/2">>,
            <<"a=fmtp:111 useinbandfec=1">>,
            <<"a=rtpmap:101 telephone-event/8000">>
        ],
        [<<"m=video 4002 RTP/AVP 96">>, <<"a=rtpmap:96 VP8/90000">>],
        [
            <<"m=audio 4004 RTP/AVP 8 9 0">>,
            <<"a=rtpmap:9 G722/8000">>
        ]
    ]),
    ?assertEqual(
        [
            <<"PCMU">>,
            <<"G722">>,
            <<"opus/48000/2">>,
            <<"telephone-event/8000">>,
            <<"PCMA">>
        ],
        chappe_sip_sdp:codecs(Sdp, <<"audio">>)
    ),
    ?assertEqual([<<"VP8/90000">>], chappe_sip_sdp:codecs(Sdp, <<"video">>)).

%% A refused (port 0) or non-RTP media line offers no codec, nor does an
%% SDP without media.
codecs_live_rtp_only_test() ->
    Sdp = media_sdp([
        [<<"m=audio 0 RTP/AVP 0">>],
        [<<"m=audio 4000 udp t38">>],
        [<<"m=audio 4002 RTP/SAVP 8">>]
    ]),
    ?assertEqual([<<"PCMA">>], chappe_sip_sdp:codecs(Sdp, <<"audio">>)),
    ?assertEqual([], chappe_sip_sdp:codecs(<<>>, <<"audio">>)).

%% A section's formats with their codec, in its order: the a=rtpmap's, a
%% static payload type's at 8000, none for a dynamic type without one.
formats_test() ->
    ?assertEqual(
        [
            {<<"9">>, {<<"g722">>, 8000, 1}},
            {<<"96">>, {<<"l16">>, 16000, 1}},
            {<<"0">>, {<<"pcmu">>, 8000, 1}},
            {<<"111">>, {<<"opus">>, 48000, 2}}
        ],
        chappe_sip_sdp:formats([
            <<"m=audio 4000 RTP/AVP 9 96 0 111 97">>,
            <<"a=rtpmap:96 L16/16000">>,
            <<"a=rtpmap:111 opus/48000/2">>
        ])
    ),
    ?assertEqual([], chappe_sip_sdp:formats([])).

split_codec_test() ->
    ?assertEqual({<<"pcmu">>, 8000, 1}, chappe_sip_sdp:split_codec(<<"PCMU">>)),
    ?assertEqual(
        {<<"l16">>, 16000, 1}, chappe_sip_sdp:split_codec(<<" L16/16000/1">>)
    ),
    ?assertEqual(
        {<<"opus">>, 48000, 2}, chappe_sip_sdp:split_codec(<<"opus/48000/2">>)
    ),
    ?assertEqual({<<"x">>, 0, 1}, chappe_sip_sdp:split_codec(<<"x/y">>)).

%% A caller that lists PCMU first: Opus and G.722 come first, in its own
%% order, then the others as listed, telephone-event and comfort noise
%% kept; every other line stays as it was.
prefer_wideband_order_test() ->
    Sdp = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 0 8 9 111 101 13">>,
            <<"a=rtpmap:111 opus/48000/2">>,
            <<"a=fmtp:111 useinbandfec=1">>,
            <<"a=rtpmap:101 telephone-event/8000">>,
            <<"a=fmtp:101 0-16">>,
            <<"a=sendrecv">>
        ]
    ]),
    Want = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 9 111 0 8 101 13">>,
            <<"a=rtpmap:111 opus/48000/2">>,
            <<"a=fmtp:111 useinbandfec=1">>,
            <<"a=rtpmap:101 telephone-event/8000">>,
            <<"a=fmtp:101 0-16">>,
            <<"a=sendrecv">>
        ]
    ]),
    ?assertEqual(Want, chappe_sip_sdp:prefer_wideband(Sdp)).

%% L16 is wideband at 16 kHz or more only; a dynamic type without an
%% a=rtpmap stays with the others.
prefer_wideband_l16_test() ->
    Sdp = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 0 96 97 98 99">>,
            <<"a=rtpmap:96 L16/8000">>,
            <<"a=rtpmap:97 L16/16000">>,
            <<"a=rtpmap:99 L16/48000/2">>
        ]
    ]),
    ?assertEqual(
        [<<"m=audio 4000 RTP/AVP 97 99 0 96 98">>],
        mlines(chappe_sip_sdp:prefer_wideband(Sdp))
    ).

%% Without a wideband codec, or with them first already, the SDP comes
%% back as it is, its line ends too.
prefer_wideband_unchanged_test() ->
    Narrow = media_sdp([
        [
            <<"m=audio 4000 RTP/AVP 0 8 101">>,
            <<"a=rtpmap:101 telephone-event/8000">>
        ]
    ]),
    ?assertEqual(Narrow, chappe_sip_sdp:prefer_wideband(Narrow)),
    First = media_sdp([[<<"m=audio 4000 RTP/AVP 9 0">>]]),
    ?assertEqual(First, chappe_sip_sdp:prefer_wideband(First)),
    Head = <<"v=0\no=- 1 2 IN IP4 192.0.2.1\ns=-\nt=0 0\n">>,
    Lf = <<Head/binary, "m=audio 4000 RTP/AVP 0 9\n">>,
    ?assertEqual(
        <<Head/binary, "m=audio 4000 RTP/AVP 9 0\n">>,
        chappe_sip_sdp:prefer_wideband(Lf)
    ),
    ?assertEqual(<<>>, chappe_sip_sdp:prefer_wideband(<<>>)).

%% Each live RTP audio section is reordered on its own; video, a refused
%% section and a non-RTP one stay as they are.
prefer_wideband_sections_test() ->
    Sdp = media_sdp([
        [<<"m=audio 4000 RTP/AVP 0 9">>],
        [<<"m=video 4002 RTP/AVP 96">>, <<"a=rtpmap:96 VP8/90000">>],
        [<<"m=audio 0 RTP/AVP 0 9">>],
        [<<"m=audio 4004 udptl t38">>],
        [
            <<"m=audio 4006 RTP/SAVP 8 111">>,
            <<"a=rtpmap:111 opus/48000/2">>
        ]
    ]),
    ?assertEqual(
        [
            <<"m=audio 4000 RTP/AVP 9 0">>,
            <<"m=video 4002 RTP/AVP 96">>,
            <<"m=audio 0 RTP/AVP 0 9">>,
            <<"m=audio 4004 udptl t38">>,
            <<"m=audio 4006 RTP/SAVP 111 8">>
        ],
        mlines(chappe_sip_sdp:prefer_wideband(Sdp))
    ).

mlines(Sdp) ->
    {_, Media} = chappe_sip_sdp:sections(Sdp),
    [M || [M | _] <- Media].

%% RFC 3551 6: the static types 10 and 11 are L16 at 44100, stereo and
%% mono: wideband, the same codec as their a=rtpmap, and named as
%% rtpengine names them.
static_l16_test() ->
    Section = [<<"m=audio 4000 RTP/AVP 0 10 11">>],
    ?assertEqual(
        [
            {<<"0">>, {<<"pcmu">>, 8000, 1}},
            {<<"10">>, {<<"l16">>, 44100, 2}},
            {<<"11">>, {<<"l16">>, 44100, 1}}
        ],
        chappe_sip_sdp:formats(Section)
    ),
    Sdp = media_sdp([Section]),
    ?assertEqual(
        [<<"m=audio 4000 RTP/AVP 10 11 0">>],
        mlines(chappe_sip_sdp:prefer_wideband(Sdp))
    ),
    ?assertEqual(
        [<<"PCMU">>, <<"L16/44100/2">>, <<"L16/44100">>],
        chappe_sip_sdp:codecs(Sdp, <<"audio">>)
    ),
    Answer = media_sdp([
        [<<"m=audio 5000 RTP/AVP 97">>, <<"a=rtpmap:97 L16/44100/1">>]
    ]),
    ?assertEqual(
        [<<"m=audio 4000 RTP/AVP 11">>],
        mlines(chappe_sip_sdp:answered(Sdp, Answer))
    ).

%% RFC 6157 4.1: validate c= IP4/IP6 addrtype consistency, recognize .invalid
%% domain names for IPv6 hold/unspecified addresses, and enforce offer/answer
%% IP4/IP6 family matching.
%% req: R6157-01 R6157-02
rfc6157_addrtype_and_invalid_test() ->
    %% Valid IP4 and IP6 c= lines preserve addrtype
    {<<"192.0.2.1">>, [#{addrtype := ip4}]} = chappe_sip_sdp:parse(
        sdp(<<"192.0.2.1">>)
    ),
    {<<"2001:db8::1">>, [#{addrtype := ip6}]} = chappe_sip_sdp:parse(
        sdp(<<"2001:db8::1">>)
    ),
    %% Mismatched c= family (IP4 with IPv6 literal, IP6 with IPv4 literal) ignored
    Bad1 = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
        "c=IN IP4 2001:db8::1\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n"
    >>,
    ?assertMatch({undefined, [_]}, chappe_sip_sdp:parse(Bad1)),
    Bad2 = <<
        "v=0\r\no=- 1 1 IN IP6 ::1\r\ns=-\r\n"
        "c=IN IP6 192.0.2.1\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n"
    >>,
    ?assertMatch({undefined, [_]}, chappe_sip_sdp:parse(Bad2)),
    %% RFC 6157 4.1 item 1: IN IP6 <name>.invalid parses and is_invalid_domain
    Inv6 = <<
        "v=0\r\no=- 1 1 IN IP6 hold.invalid\r\ns=-\r\n"
        "c=IN IP6 hold.invalid\r\nt=0 0\r\nm=audio 4000 RTP/AVP 0\r\n"
    >>,
    {<<"hold.invalid">>, [#{addrtype := ip6}]} = chappe_sip_sdp:parse(Inv6),
    ?assert(chappe_sip_sdp:is_invalid_domain(<<"hold.invalid">>)),
    ?assert(chappe_sip_sdp:is_invalid_domain(<<"a.b.INVALID.">>)),
    ?assertNot(chappe_sip_sdp:is_invalid_domain(<<"example.com">>)),
    ?assertNot(chappe_sip_sdp:is_invalid_domain(<<"notinvalid">>)),
    %% SIPREC SRS stream recognizes IN IP6 hold.invalid as hold
    {Sess, [Sec]} = chappe_sip_sdp:sections(Inv6),
    ?assertMatch(
        {hold, <<"recvonly">>, _, ip6},
        chappe_sip_siprec_srs_stream:offer(Sess, Sec, #{})
    ),
    %% RFC 6157 4.1 item 2: offer/answer family matching
    V4 = sdp(<<"192.0.2.1">>),
    V6 = sdp(<<"2001:db8::1">>),
    ?assert(chappe_sip_sdp:families_match(V4, V4)),
    ?assert(chappe_sip_sdp:families_match(V6, V6)),
    ?assertNot(chappe_sip_sdp:families_match(V6, V4)),
    ?assertNot(chappe_sip_sdp:families_match(V4, V6)),
    %% Refused m-line (port 0) does not trigger a family mismatch
    V4Refused = <<
        "v=0\r\no=- 1 1 IN IP4 192.0.2.1\r\ns=-\r\n"
        "c=IN IP4 192.0.2.1\r\nt=0 0\r\nm=audio 0 RTP/AVP 0\r\n"
    >>,
    ?assert(chappe_sip_sdp:families_match(V6, V4Refused)).

%% RFC 5761 4, RFC 8858: exact parsing of a=rtcp-mux vs a=rtcp-mux-only
%% (never prefix-matching a=rtcp-mux-only as a=rtcp-mux), and PT 64..95
%% conflict predicate.
%% req: R8858-01 R5761-5.1.1-3
rfc8858_parse_rtcp_mux_only_test() ->
    Only = sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=rtcp-mux-only">>]),
    {_, [MOnly]} = chappe_sip_sdp:parse(Only),
    ?assertEqual(false, maps:get(mux, MOnly, false)),
    ?assertEqual(true, maps:get(mux_only, MOnly, false)),
    Both = sdp(
        <<"192.0.2.1">>, <<"RTP/AVP">>, [
            <<"a=rtcp-mux">>, <<"a=rtcp-mux-only">>
        ]
    ),
    {_, [MBoth]} = chappe_sip_sdp:parse(Both),
    ?assertEqual(true, maps:get(mux, MBoth, false)),
    ?assertEqual(true, maps:get(mux_only, MBoth, false)),
    %% Unknown prefix a=rtcp-mux-ext is ignored
    Ext = sdp(<<"192.0.2.1">>, <<"RTP/AVP">>, [<<"a=rtcp-mux-ext">>]),
    {_, [MExt]} = chappe_sip_sdp:parse(Ext),
    ?assertEqual(false, maps:get(mux, MExt, false)),
    ?assertEqual(false, maps:get(mux_only, MExt, false)),
    %% RFC 5761 4: PTs 64..95 conflict with RTCP, 0..63 and 96..127 do not
    ?assertNot(chappe_sip_sdp:rtcp_mux_conflict(63)),
    ?assert(chappe_sip_sdp:rtcp_mux_conflict(64)),
    ?assert(chappe_sip_sdp:rtcp_mux_conflict(72)),
    ?assert(chappe_sip_sdp:rtcp_mux_conflict(95)),
    ?assertNot(chappe_sip_sdp:rtcp_mux_conflict(96)),
    %% SRS stream rejects malformed a=rtcp-mux-only without a=rtcp-mux
    {Sess, [Sec]} = chappe_sip_sdp:sections(Only),
    ?assertMatch(
        {_, _, bad_mux_only, ip4},
        chappe_sip_siprec_srs_stream:offer(Sess, Sec, #{})
    ).
