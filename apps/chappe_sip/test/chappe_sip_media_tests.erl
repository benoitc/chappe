%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% The rtpengine flags for each side of a mixer room
%% (chappe_sip_media:mixer_params/2,3): none at 8 kHz; at 16 kHz the
%% caller's offer goes to the mixer as L16 and telephone-event/16000
%% only, its wideband codecs first, with the bitrate of the Opus
%% rtpengine encodes toward an Opus caller, and the mixer's offer goes
%% to an endpoint as G.722, PCMU, PCMA and telephone-event/8000.
-module(chappe_sip_media_tests).

-include_lib("eunit/include/eunit.hrl").

-define(M, chappe_sip_media).

narrowband_test() ->
    ?assertEqual(#{}, ?M:mixer_params(8000, mixer)),
    ?assertEqual(#{}, ?M:mixer_params(8000, endpoint)),
    ?assertEqual(#{}, ?M:mixer_params(8000, mixer, #{opus_bitrate => 32000})),
    ?assertEqual(#{}, ?M:mixer_params(8000, endpoint, #{opus_bitrate => none})).

%% Opus toward a caller at 48 kbit/s by default
wideband_mixer_test() ->
    ?assertEqual(
        #{
            prefer_wideband => true,
            codec => #{
                mask => [<<"all">>],
                transcode => [<<"L16/16000/1">>, <<"telephone-event/16000">>],
                set => [<<"opus/48000/2/48000">>]
            }
        },
        ?M:mixer_params(16000, mixer)
    ),
    ?assertEqual(
        ?M:mixer_params(16000, mixer), ?M:mixer_params(16000, mixer, #{})
    ).

wideband_mixer_bitrate_test() ->
    #{codec := Codec} = ?M:mixer_params(
        16000, mixer, #{opus_bitrate => 32000}
    ),
    ?assertEqual([<<"opus/48000/2/32000">>], maps:get(set, Codec)).

%% none: rtpengine's own rate, the rest as it is
wideband_mixer_none_test() ->
    P = ?M:mixer_params(16000, mixer, #{opus_bitrate => none}),
    #{codec := Codec} = P,
    ?assertNot(maps:is_key(set, Codec)),
    ?assertEqual(
        #{
            prefer_wideband => true,
            codec => #{
                mask => [<<"all">>],
                transcode => [<<"L16/16000/1">>, <<"telephone-event/16000">>]
            }
        },
        P
    ).

%% the endpoint side has no Opus and takes no bitrate
wideband_endpoint_test() ->
    Want = #{
        codec => #{
            mask => [<<"all">>],
            transcode => [
                <<"G722">>, <<"PCMU">>, <<"PCMA">>, <<"telephone-event/8000">>
            ]
        }
    },
    ?assertEqual(Want, ?M:mixer_params(16000, endpoint)),
    ?assertEqual(
        Want, ?M:mixer_params(16000, endpoint, #{opus_bitrate => 32000})
    ),
    ?assertEqual(
        Want, ?M:mixer_params(16000, endpoint, #{opus_bitrate => none})
    ).

%% Opus's range, 6 to 510 kbit/s (RFC 7587 3.1.1): none or bits per
%% second within it, the ends included
opus_bitrate_ok_test() ->
    [?assert(?M:opus_bitrate_ok(B)) || B <- [none, 6000, 48000, 510000]],
    [
        ?assertNot(?M:opus_bitrate_ok(B))
     || B <- [0, 5999, 510001, 48000.0, <<"48000">>, auto]
    ],
    ?assertError(
        function_clause, ?M:mixer_params(16000, mixer, #{opus_bitrate => 100})
    ).

mixer_params_48k_test() ->
    ?assertEqual(
        #{
            prefer_wideband => true,
            ptime => 10,
            codec => #{
                mask => [<<"all">>],
                transcode => [<<"L16/48000/1">>, <<"telephone-event/48000">>],
                set => [<<"opus/48000/2/48000">>]
            }
        },
        ?M:mixer_params(48000, mixer)
    ),
    ?assertEqual(
        ?M:mixer_params(16000, endpoint),
        ?M:mixer_params(48000, endpoint)
    ).
