%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Unit tests for T.38 SDP helpers (chappe_sip_sdp) and B2BUA T.38 policy /
%% rtpengine flag shaping (chappe_sip_b2b_t38).
-module(chappe_sip_t38_tests).

-include_lib("eunit/include/eunit.hrl").

-define(AUDIO_SDP, <<
    "v=0\r\no=caller 1 1 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
    "t=0 0\r\nm=audio 40000 RTP/AVP 0 8\r\na=rtpmap:0 PCMU/8000\r\n"
    "a=sendrecv\r\n"
>>).

-define(T38_SDP, <<
    "v=0\r\no=caller 1 2 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
    "t=0 0\r\nm=image 49170 udptl t38\r\n"
    "a=T38FaxVersion:0\r\n"
    "a=T38MaxBitRate:14400\r\n"
    "a=T38FaxRateManagement:transferredTCF\r\n"
    "a=T38FaxMaxBuffer:200\r\n"
    "a=T38FaxMaxDatagram:72\r\n"
    "a=T38FaxUdpEC:t38UDPRedundancy\r\n"
    "a=T38FaxFillBitRemoval\r\n"
>>).

-define(T38_UPPER_SDP, <<
    "v=0\r\no=caller 1 2 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
    "t=0 0\r\nm=IMAGE 49170 UDPTL T38\r\n"
>>).

-define(T38_PORT_ZERO_SDP, <<
    "v=0\r\no=callee 1 2 IN IP4 127.0.0.1\r\ns=-\r\nc=IN IP4 127.0.0.1\r\n"
    "t=0 0\r\nm=image 0 udptl t38\r\n"
>>).

sdp_t38_detection_test() ->
    ?assertNot(chappe_sip_sdp:is_t38(<<>>)),
    ?assertNot(chappe_sip_sdp:is_t38(?AUDIO_SDP)),
    ?assert(chappe_sip_sdp:is_t38(?T38_SDP)),
    ?assert(chappe_sip_sdp:is_t38(?T38_UPPER_SDP)),
    ?assertNot(chappe_sip_sdp:is_t38(?T38_PORT_ZERO_SDP)),
    ?assert(chappe_sip_sdp:t38_rejected(?T38_PORT_ZERO_SDP)),
    ?assertNot(chappe_sip_sdp:t38_rejected(?T38_SDP)),
    ?assertNot(chappe_sip_sdp:t38_rejected(?AUDIO_SDP)).

sdp_t38_params_test() ->
    ?assertEqual(undefined, chappe_sip_sdp:t38_params(?AUDIO_SDP)),
    ?assertEqual(undefined, chappe_sip_sdp:t38_params(?T38_PORT_ZERO_SDP)),
    ?assertEqual(
        #{
            version => 0,
            max_bit_rate => 14400,
            rate_management => <<"transferredtcf">>,
            max_buffer => 200,
            max_datagram => 72,
            udp_ec => <<"t38udpredundancy">>,
            fill_bit_removal => true
        },
        chappe_sip_sdp:t38_params(?T38_SDP)
    ).

t38_option_validation_test() ->
    ?assert(chappe_sip_b2b_t38:valid(#{})),
    ?assert(chappe_sip_b2b_t38:valid(#{t38 => passthrough})),
    ?assert(chappe_sip_b2b_t38:valid(#{t38 => reject})),
    ?assert(chappe_sip_b2b_t38:valid(#{t38 => gateway})),
    ?assert(chappe_sip_b2b_t38:valid(#{t38 => force})),
    ?assert(
        chappe_sip_b2b_t38:valid(#{
            t38 => #{
                mode => gateway,
                immediate => true,
                fallback => false,
                flags => [fec, no_ecm, no_v17]
            }
        })
    ),
    ?assertNot(chappe_sip_b2b_t38:valid(#{t38 => invalid})),
    ?assertNot(chappe_sip_b2b_t38:valid(#{t38 => #{mode => bogus}})),
    ?assertNot(chappe_sip_b2b_t38:valid(#{t38 => #{unknown => true}})),
    ?assertNot(chappe_sip_b2b_t38:valid(#{t38 => #{flags => [bogus]}})),
    ?assertNot(chappe_sip_b2b_t38:valid(#{t38 => #{immediate => yes}})).

t38_passthrough_strips_audio_params_test() ->
    M0 = media_state(#{t38 => passthrough}),
    {ok, M1} = chappe_sip_b2b_t38:check_offer(a, ?T38_SDP, M0),
    Base = #{
        ice => remove,
        transport_protocol => <<"RTP/AVP">>,
        rtcp_mux => [demux],
        codec => #{transcode => [<<"PCMU">>]},
        prefer_wideband => true,
        direction => [internal, external]
    },
    ?assertEqual(
        #{ice => remove, direction => [internal, external]},
        chappe_sip_b2b_t38:offer_params(Base, M1)
    ),
    ?assertEqual(
        #{ice => remove, direction => [internal, external]},
        chappe_sip_b2b_t38:answer_params(b, Base, M1)
    ).

t38_gateway_immediate_and_webrtc_auto_decode_test() ->
    M0 = media_state(#{
        t38 => #{mode => gateway, immediate => true, flags => [fec, no_ecm]}
    }),
    {ok, M1} = chappe_sip_b2b_t38:check_offer(a, ?T38_SDP, M0),
    Base = #{
        ice => remove,
        transport_protocol => <<"RTP/AVP">>,
        rtcp_mux => [demux],
        prefer_wideband => true
    },
    OffP = chappe_sip_b2b_t38:offer_params(Base, M1),
    ?assertEqual([decode, fec, no_ecm], maps:get(t38, OffP)),
    ?assertEqual(<<"RTP/AVP">>, maps:get(transport_protocol, OffP)),
    ?assertNot(maps:is_key(prefer_wideband, OffP)),
    AnsP = chappe_sip_b2b_t38:answer_params(b, Base, M1),
    ?assertNot(maps:is_key(transport_protocol, AnsP)),
    ?assertNot(maps:is_key(rtcp_mux, AnsP)),

    %% WebRTC peer automatically triggers decode even with immediate => false
    MW = (media_state(#{t38 => gateway}))#{webrtc => #{a => false, b => true}},
    {ok, MW1} = chappe_sip_b2b_t38:check_offer(a, ?T38_SDP, MW),
    ?assertEqual(
        [decode], maps:get(t38, chappe_sip_b2b_t38:offer_params(Base, MW1))
    ).

t38_keep_proto_preserves_rtp_profile_test() ->
    ?assert(chappe_sip_b2b_t38:keep_proto(?AUDIO_SDP)),
    ?assertNot(chappe_sip_b2b_t38:keep_proto(?T38_SDP)),
    ?assertNot(chappe_sip_b2b_t38:keep_proto(?T38_PORT_ZERO_SDP)),
    ?assertNot(chappe_sip_b2b_t38:keep_proto(<<>>)).

media_state(Opts) ->
    chappe_sip_b2b_media:new(
        #{
            mode => anchor,
            call_id => <<"c-t38">>,
            a_tag => <<"atag">>,
            ref => make_ref()
        },
        Opts
    ).
