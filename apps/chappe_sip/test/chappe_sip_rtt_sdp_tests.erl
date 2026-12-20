%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Unit tests for RFC 4103 `m=text' SDP parsing and negotiation
%% (chappe_sip_rtt_sdp).
-module(chappe_sip_rtt_sdp_tests).

-include_lib("eunit/include/eunit.hrl").

-define(AUDIO_AND_RTT_SDP, <<
    "v=0\r\n"
    "o=alice 1 1 IN IP4 198.51.100.10\r\n"
    "s=NG112\r\n"
    "c=IN IP4 198.51.100.10\r\n"
    "t=0 0\r\n"
    "m=audio 40000 RTP/AVP 8 0\r\n"
    "a=rtpmap:8 PCMA/8000\r\n"
    "a=rtpmap:0 PCMU/8000\r\n"
    "a=sendrecv\r\n"
    "m=text 40002 RTP/AVP 100 98\r\n"
    "a=rtpmap:98 t140/1000\r\n"
    "a=rtpmap:100 red/1000\r\n"
    "a=fmtp:100 98/98/98\r\n"
    "a=fmtp:98 cps=25\r\n"
    "a=sendrecv\r\n"
>>).

-define(PLAIN_T140_SDP, <<
    "v=0\r\n"
    "o=bob 1 1 IN IP4 198.51.100.20\r\n"
    "s=114\r\n"
    "c=IN IP4 198.51.100.20\r\n"
    "t=0 0\r\n"
    "m=text 42000 RTP/AVP 112\r\n"
    "a=rtpmap:112 t140/1000\r\n"
    "a=sendonly\r\n"
>>).

-define(REJECTED_TEXT_SDP, <<
    "v=0\r\n"
    "o=bob 1 1 IN IP4 198.51.100.20\r\n"
    "s=-\r\n"
    "c=IN IP4 198.51.100.20\r\n"
    "t=0 0\r\n"
    "m=text 0 RTP/AVP 98\r\n"
>>).

parse_combined_audio_and_rtt_offer_test() ->
    ?assert(chappe_sip_rtt_sdp:is_rtt(?AUDIO_AND_RTT_SDP)),
    ?assertEqual(
        {ok, #{
            port => 40002,
            ip => {198, 51, 100, 10},
            proto => <<"RTP/AVP">>,
            t140_pt => 98,
            red_pt => 100,
            redundancy => 2,
            cps => 25,
            dir => sendrecv,
            mux => false,
            mux_only => false
        }},
        chappe_sip_rtt_sdp:parse_offer(?AUDIO_AND_RTT_SDP)
    ).

parse_plain_t140_without_red_test() ->
    ?assert(chappe_sip_rtt_sdp:is_rtt(?PLAIN_T140_SDP)),
    ?assertEqual(
        {ok, #{
            port => 42000,
            ip => {198, 51, 100, 20},
            proto => <<"RTP/AVP">>,
            t140_pt => 112,
            red_pt => undefined,
            redundancy => 0,
            cps => 30,
            dir => sendonly,
            mux => false,
            mux_only => false
        }},
        chappe_sip_rtt_sdp:parse_offer(?PLAIN_T140_SDP)
    ).

rejected_text_stream_is_not_rtt_test() ->
    ?assertNot(chappe_sip_rtt_sdp:is_rtt(?REJECTED_TEXT_SDP)),
    ?assertEqual(
        {error, no_rtt}, chappe_sip_rtt_sdp:parse_offer(?REJECTED_TEXT_SDP)
    ).

build_answer_preserves_offer_pts_and_negotiates_caps_test() ->
    {ok, Offer} = chappe_sip_rtt_sdp:parse_offer(?AUDIO_AND_RTT_SDP),
    AnsLines = chappe_sip_rtt_sdp:build_answer(Offer, #{
        port => 51002, cps => 20, redundancy => 2
    }),
    FullSdp = chappe_sip_sdp:join(
        [
            <<"v=0">>,
            <<"o=- 1 1 IN IP4 127.0.0.1">>,
            <<"s=-">>,
            <<"c=IN IP4 127.0.0.1">>,
            <<"t=0 0">>
        ],
        [AnsLines]
    ),
    ?assertEqual(
        {ok, #{
            port => 51002,
            ip => {127, 0, 0, 1},
            proto => <<"RTP/AVP">>,
            t140_pt => 98,
            red_pt => 100,
            redundancy => 2,
            cps => 20,
            dir => sendrecv,
            mux => false,
            mux_only => false
        }},
        chappe_sip_rtt_sdp:parse_offer(FullSdp)
    ),

    %% Plain t140 offer answered with recvonly (answering sendonly) and no RED
    {ok, PlainOffer} = chappe_sip_rtt_sdp:parse_offer(?PLAIN_T140_SDP),
    PlainAns = chappe_sip_rtt_sdp:build_answer(PlainOffer, #{port => 52000}),
    PlainFull = chappe_sip_sdp:join(
        [
            <<"v=0">>,
            <<"o=- 1 1 IN IP4 127.0.0.1">>,
            <<"s=-">>,
            <<"c=IN IP4 127.0.0.1">>,
            <<"t=0 0">>
        ],
        [PlainAns]
    ),
    {ok, ParsedPlain} = chappe_sip_rtt_sdp:parse_offer(PlainFull),
    ?assertEqual(112, maps:get(t140_pt, ParsedPlain)),
    ?assertEqual(undefined, maps:get(red_pt, ParsedPlain)),
    ?assertEqual(recvonly, maps:get(dir, ParsedPlain)),

    %% Port-0 refused answer section
    ?assertEqual(
        [<<"m=text 0 RTP/AVP 98">>],
        chappe_sip_rtt_sdp:build_section(#{port => 0, t140_pt => 98})
    ).

%% RFC 8035 3.1 & RFC 8858 4.2-4.3: m=text offer with a=rtcp-mux-only is
%% answered with a=rtcp-mux (never a=rtcp-mux-only) when local supports mux,
%% and rejected with port 0 when local does not or when a=rtcp-mux is absent.
%% req: R8035-01 R8858-01 R8858-02
rfc8858_rtt_rtcp_mux_only_test() ->
    MuxOnlySdp = <<
        "v=0\r\no=bob 1 1 IN IP4 198.51.100.20\r\ns=-\r\n"
        "c=IN IP4 198.51.100.20\r\nt=0 0\r\n"
        "m=text 42000 RTP/AVP 98\r\n"
        "a=rtpmap:98 t140/1000\r\n"
        "a=rtcp-mux\r\na=rtcp-mux-only\r\n"
    >>,
    {ok, Offer} = chappe_sip_rtt_sdp:parse_offer(MuxOnlySdp),
    ?assertEqual(true, maps:get(mux, Offer)),
    ?assertEqual(true, maps:get(mux_only, Offer)),
    %% Local does NOT support mux -> rejected with port 0
    ?assertEqual(
        [<<"m=text 0 RTP/AVP 98">>],
        chappe_sip_rtt_sdp:build_answer(Offer, #{port => 52000})
    ),
    %% Local supports mux -> answered with a=rtcp-mux and NO a=rtcp-mux-only
    AnsMux = chappe_sip_rtt_sdp:build_answer(Offer, #{
        port => 52000, mux => true
    }),
    ?assert(lists:member(<<"a=rtcp-mux">>, AnsMux)),
    ?assertNot(lists:member(<<"a=rtcp-mux-only">>, AnsMux)),
    %% Non-mux offer answered with mux => true MUST NOT emit a=rtcp-mux (RFC 8035)
    {ok, PlainOffer} = chappe_sip_rtt_sdp:parse_offer(?PLAIN_T140_SDP),
    AnsPlain = chappe_sip_rtt_sdp:build_answer(PlainOffer, #{
        port => 52000, mux => true
    }),
    ?assertNot(lists:member(<<"a=rtcp-mux">>, AnsPlain)),
    %% Malformed a=rtcp-mux-only without a=rtcp-mux -> rejected with port 0
    BadSdp = binary:replace(MuxOnlySdp, <<"a=rtcp-mux\r\n">>, <<>>),
    {ok, BadOffer} = chappe_sip_rtt_sdp:parse_offer(BadSdp),
    ?assertEqual(
        [<<"m=text 0 RTP/AVP 98">>],
        chappe_sip_rtt_sdp:build_answer(BadOffer, #{port => 52000, mux => true})
    ).
