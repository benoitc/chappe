%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% The bitrate of the Opus rtpengine sends a 16 kHz native room's Opus
%% callers: the room's opus_bitrate, else the chappe_mrf setting of the
%% same name, else 48000, asked in the flags toward the mixer (leg b of a
%% member's call); none leaves rtpengine its own. A bad option or setting
%% is refused as the room starts.
-module(chappe_mrf_conf_native_tests).

-include_lib("eunit/include/eunit.hrl").

-define(N, chappe_mrf_conf_native).

opus_test_() ->
    {foreach, fun() -> ok end,
        fun(_) -> application:unset_env(chappe_mrf, opus_bitrate) end, [
            fun default_bitrate/0,
            fun room_bitrate/0,
            fun setting_bitrate/0,
            fun room_wins/0,
            fun none_bitrate/0,
            fun narrowband_room/0,
            fun app_codec_on_top/0,
            fun app_codec_keeps_the_set/0,
            fun bad_option_refused/0,
            fun bad_setting_refused/0
        ]}.

set_of(Opts) ->
    #{b := #{codec := Codec}} = ?N:anchor_params(Opts#{rate => 16000}),
    maps:get(set, Codec, unset).

default_bitrate() ->
    ?assertEqual([<<"opus/48000/2/48000">>], set_of(#{})).

room_bitrate() ->
    ?assertEqual(
        [<<"opus/48000/2/24000">>], set_of(#{opus_bitrate => 24000})
    ).

setting_bitrate() ->
    ok = application:set_env(chappe_mrf, opus_bitrate, 32000),
    ?assertEqual([<<"opus/48000/2/32000">>], set_of(#{})).

room_wins() ->
    ok = application:set_env(chappe_mrf, opus_bitrate, 32000),
    ?assertEqual(
        [<<"opus/48000/2/24000">>], set_of(#{opus_bitrate => 24000})
    ),
    ?assertEqual(unset, set_of(#{opus_bitrate => none})).

none_bitrate() ->
    ?assertEqual(unset, set_of(#{opus_bitrate => none})),
    ok = application:set_env(chappe_mrf, opus_bitrate, none),
    ?assertEqual(unset, set_of(#{})).

%% an 8 kHz room asks rtpengine nothing: the app's flags as they are
narrowband_room() ->
    ?assertEqual(#{}, ?N:anchor_params(#{opus_bitrate => 24000})),
    AP = #{b => #{ptime => 20}},
    ?assertEqual(AP, ?N:anchor_params(#{anchor_params => AP})).

%% the app's codec keys win, key by key: its own set replaces the room's
%% an app's codec map without a set of its own keeps the room's
app_codec_keeps_the_set() ->
    ?assertEqual(
        [<<"opus/48000/2/48000">>],
        set_of(#{anchor_params => #{b => #{codec => #{mask => [<<"PCMU">>]}}}})
    ).

app_codec_on_top() ->
    Own = [<<"opus/48000/2/64000">>],
    ?assertEqual(
        Own,
        set_of(#{
            opus_bitrate => 24000,
            anchor_params => #{b => #{codec => #{set => Own}}}
        })
    ).

bad_option_refused() ->
    [
        ?assertEqual(
            {error, {bad_option, opus_bitrate}},
            chappe_mrf_conf:start(<<"opus-bad">>, #{
                rate => 16000, opus_bitrate => Bad
            })
        )
     || Bad <- [0, -8000, 5999, 510001, 48000.0, <<"48000">>, auto]
    ],
    %% Opus's range, 6 to 510 kbit/s, ends included
    [
        ?assertEqual(
            ok, chappe_mrf_conf_backend:check_opts(#{opus_bitrate => B})
        )
     || B <- [6000, 510000]
    ].

bad_setting_refused() ->
    ok = application:set_env(chappe_mrf, opus_bitrate, <<"48000">>),
    ?assertEqual(
        {error, {bad_setting, opus_bitrate}},
        chappe_mrf_conf:start(<<"opus-bad">>, #{rate => 16000})
    ),
    %% the room's own option wins over it
    ?assertEqual(
        ok, chappe_mrf_conf_backend:check_opts(#{opus_bitrate => 24000})
    ).
