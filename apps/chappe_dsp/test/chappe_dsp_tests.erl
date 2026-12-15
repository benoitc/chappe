%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_dsp_tests).

-include_lib("eunit/include/eunit.hrl").

%% ---- chappe_dsp_tones ----

tones_profiles_test() ->
    Profiles = chappe_dsp_tones:profiles(),
    ?assert(lists:member(fr, Profiles)),
    ?assert(lists:member(etsi, Profiles)),
    ?assert(lists:member(uk, Profiles)),
    ?assert(lists:member(us, Profiles)),
    {ok, Fr} = chappe_dsp_tones:resolve(<<"fr">>),
    ?assertEqual(chappe_dsp:tones(fr), Fr),
    {ok, Fr2} = chappe_dsp_tones:resolve("FRANCE"),
    ?assertEqual(Fr, Fr2),
    {ok, Etsi} = chappe_dsp_tones:resolve(<<"default">>),
    ?assertEqual(chappe_dsp:tones(etsi), Etsi),
    {error, {unknown_tone_profile, <<"mars">>}} =
        chappe_dsp_tones:resolve(<<"mars">>).

tones_custom_validation_test() ->
    Custom = [#{name => <<"custom">>, elements => [{440, -1, 200, 400}]}],
    ?assertEqual({ok, Custom}, chappe_dsp_tones:resolve(Custom)),
    ?assertEqual({error, empty_tones}, chappe_dsp_tones:resolve([])),
    ?assertEqual(
        {error, bad_tone_element},
        chappe_dsp_tones:resolve([
            #{name => <<"x">>, elements => [{9999, -1, 100, 200}]}
        ])
    ).

%% ---- chappe_dsp_proto ----

proto_encode_decode_test() ->
    ?assertEqual({ok, <<1, 1>>}, chappe_dsp_proto:encode_init_fax_tone(cng)),
    ?assertEqual({ok, <<1, 5>>}, chappe_dsp_proto:encode_init_fax_tone(any)),
    ?assertEqual(
        {error, bad_fax_tone}, chappe_dsp_proto:encode_init_fax_tone(bogus)
    ),
    ?assertEqual(
        {ok, <<3, 1, 6>>}, chappe_dsp_proto:encode_init_v18(true, v23)
    ),
    ?assertEqual(
        {error, {bad_v18_mode, bogus}},
        chappe_dsp_proto:encode_init_v18(false, bogus)
    ),
    ?assertEqual(ok, chappe_dsp_proto:decode_event(<<100>>)),
    ?assertEqual(
        {error, <<"boom">>}, chappe_dsp_proto:decode_event(<<101, "boom">>)
    ),
    ?assertEqual(
        {tone, <<"busy">>, #{level => -15, delay => 20}},
        chappe_dsp_proto:decode_event(
            <<102, 4, "busy", -15:16/signed, 20:16/signed>>
        )
    ),
    ?assertEqual(
        {v18_text, <<"BONJOUR">>},
        chappe_dsp_proto:decode_event(<<103, "BONJOUR">>)
    ),
    ?assertEqual(
        {t38_tx, 42, 3, <<1, 2, 3>>},
        chappe_dsp_proto:decode_event(<<105, 42:16, 3:8, 1, 2, 3>>)
    ),
    ?assertEqual(
        {fax_done, #{
            status => ok,
            code => 0,
            result => <<"OK">>,
            pages_tx => 1,
            pages_rx => 0,
            bit_rate => 14400,
            ecm => true,
            remote_ident => <<"+33123456789">>
        }},
        chappe_dsp_proto:decode_event(
            <<108, 0:16/signed, 1:16, 0:16, 14400:32, 1:8, 12:8, "+33123456789",
                2:8, "OK">>
        )
    ).

proto_decimation_test() ->
    %% 16 kHz -> 8 kHz averages sample pairs.
    Pcm16 =
        <<100:16/signed-little, 200:16/signed-little, -40:16/signed-little,
            -60:16/signed-little>>,
    ?assertEqual(
        <<150:16/signed-little, -50:16/signed-little>>,
        chappe_dsp_proto:to_8k(16000, Pcm16)
    ),
    %% 48 kHz -> 8 kHz averages groups of 6 samples.
    Pcm48 = <<<<600:16/signed-little>> || _ <- lists:seq(1, 6)>>,
    ?assertEqual(
        <<600:16/signed-little>>, chappe_dsp_proto:to_8k(48000, Pcm48)
    ),
    ?assertEqual(Pcm16, chappe_dsp_proto:to_8k(8000, Pcm16)).

%% ---- chappe_dsp_udptl ----

%% req: DSP-05
udptl_roundtrip_and_redundancy_test() ->
    Wire0 = chappe_dsp_udptl:encode(7, <<16#00, 16#01>>),
    {ok, Pkt0} = chappe_dsp_udptl:decode(Wire0),
    ?assertEqual(
        #{
            seq => 7,
            primary => <<16#00, 16#01>>,
            secondary => [],
            recovery => redundancy
        },
        Pkt0
    ),
    %% Secondary redundancy packets (newest first) and >=128-byte open type.
    BigIfp = binary:copy(<<16#AA>>, 200),
    Wire1 = chappe_dsp_udptl:encode(10, BigIfp, [<<9>>, <<8>>]),
    {ok, Pkt1} = chappe_dsp_udptl:decode(Wire1),
    ?assertEqual(10, maps:get(seq, Pkt1)),
    ?assertEqual(BigIfp, maps:get(primary, Pkt1)),
    ?assertEqual([<<9>>, <<8>>], maps:get(secondary, Pkt1)),
    %% Packet 8 and 9 lost after LastSeq=7: recover restores 8, 9, 10 in order.
    ?assertEqual(
        [{8, <<8>>}, {9, <<9>>}, {10, BigIfp}],
        chappe_dsp_udptl:recover(Pkt1, 7)
    ),
    %% 16-bit sequence wraparound: LastSeq=65534, receive seq=1 with secs 0 and 65535.
    WrapWire = chappe_dsp_udptl:encode(1, <<1>>, [<<0>>, <<255>>]),
    {ok, WrapPkt} = chappe_dsp_udptl:decode(WrapWire),
    ?assertEqual(
        [{65535, <<255>>}, {0, <<0>>}, {1, <<1>>}],
        chappe_dsp_udptl:recover(WrapPkt, 65534)
    ),
    %% Reject truncated input.
    ?assertEqual({error, truncated}, chappe_dsp_udptl:decode(<<0>>)),
    ?assertEqual(
        {error, truncated}, chappe_dsp_udptl:decode(<<0, 1, 50, 1, 2>>)
    ).
