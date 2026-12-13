%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_mrf_play_collect_tests).

-include_lib("eunit/include/eunit.hrl").

%% ---- play_collect pure FSM ----

validation_test() ->
    ?assertEqual({error, {bad_option, file}}, chappe_mrf_play_collect:new(#{})),
    ?assertEqual(
        {error, {bad_option, min}},
        chappe_mrf_play_collect:new(#{file => {silence, 100}, min => -1})
    ),
    ?assertEqual(
        {error, {bad_option, max}},
        chappe_mrf_play_collect:new(#{
            file => {silence, 100}, min => 4, max => 2
        })
    ),
    ?assertEqual(
        {error, {bad_option, tries}},
        chappe_mrf_play_collect:new(#{file => {silence, 100}, tries => 0})
    ),
    ?assertEqual(
        {error, {bad_option, regexp}},
        chappe_mrf_play_collect:new(#{file => {silence, 100}, regexp => <<"[">>})
    ).

single_digit_after_prompt_test() ->
    {ok, F0, [{play, {tone, beep}}]} =
        chappe_mrf_play_collect:new(#{file => {tone, beep}, timeout => 3000}),
    {continue, F1, [{timer, 3000}]} =
        chappe_mrf_play_collect:event(play_done, F0),
    ?assertEqual(
        {done, {ok, <<"5">>}},
        chappe_mrf_play_collect:event({dtmf, <<"5">>}, F1)
    ).

barge_in_and_interdigit_timeout_test() ->
    {ok, F0, [{play, prompt}]} =
        chappe_mrf_play_collect:new(#{
            file => prompt,
            min => 2,
            max => 4,
            timeout => 5000,
            digit_timeout => 1500
        }),
    {continue, F1, [stop_play, {timer, 1500}]} =
        chappe_mrf_play_collect:event({dtmf, <<"1">>}, F0),
    {continue, F2, [cancel_timer, {timer, 1500}]} =
        chappe_mrf_play_collect:event({dtmf, <<"2">>}, F1),
    ?assertEqual(
        {done, {ok, <<"12">>}},
        chappe_mrf_play_collect:event(timeout, F2)
    ).

terminator_and_full_result_test() ->
    {ok, F0, [{play, prompt}]} =
        chappe_mrf_play_collect:new(#{
            file => prompt,
            min => 1,
            max => 6,
            terminators => <<"#">>,
            result => full
        }),
    {continue, F1, [stop_play, {timer, 5000}]} =
        chappe_mrf_play_collect:event({dtmf, <<"4">>}, F0),
    {continue, F2, [cancel_timer, {timer, 5000}]} =
        chappe_mrf_play_collect:event({dtmf, <<"2">>}, F1),
    ?assertEqual(
        {done,
            {ok, #{digits => <<"42">>, terminator => <<"#">>, invalid => <<>>}}},
        chappe_mrf_play_collect:event({dtmf, <<"#">>}, F2)
    ).

invalid_retry_and_regexp_test() ->
    {ok, F0, [{play, prompt}]} =
        chappe_mrf_play_collect:new(#{
            file => prompt,
            invalid_file => bad_prompt,
            min => 2,
            max => 2,
            tries => 2,
            regexp => <<"^[12]{2}$">>,
            result => full
        }),
    {continue, F1, [stop_play, {timer, 5000}]} =
        chappe_mrf_play_collect:event({dtmf, <<"9">>}, F0),
    {continue, F2, [cancel_timer, {play_invalid, bad_prompt}]} =
        chappe_mrf_play_collect:event({dtmf, <<"9">>}, F1),
    {continue, F3, [{play, prompt}]} =
        chappe_mrf_play_collect:event(invalid_done, F2),
    {continue, F4, [stop_play, {timer, 5000}]} =
        chappe_mrf_play_collect:event({dtmf, <<"1">>}, F3),
    ?assertEqual(
        {done,
            {ok, #{digits => <<"12">>, terminator => <<>>, invalid => <<"99">>}}},
        chappe_mrf_play_collect:event({dtmf, <<"2">>}, F4)
    ).

exhausted_tries_and_interrupts_test() ->
    {ok, F0, _} = chappe_mrf_play_collect:new(#{
        file => prompt, min => 3, max => 3, tries => 1
    }),
    {continue, F1, [{timer, 5000}]} =
        chappe_mrf_play_collect:event(play_done, F0),
    ?assertEqual(
        {done, {ok, <<>>}}, chappe_mrf_play_collect:event(timeout, F1)
    ),
    ?assertEqual(
        {done, {error, hangup}}, chappe_mrf_play_collect:event(hangup, F1)
    ),
    ?assertEqual(
        {done, {error, flushed}}, chappe_mrf_play_collect:event(flushed, F1)
    ),
    ?assertEqual(
        {done, {ok, <<>>}}, chappe_mrf_play_collect:event(stopped, F1)
    ).

%% ---- source URI normalization ----

normalize_source_test() ->
    ?assertEqual(
        {ok, {silence, 250}, <<"silence_stream://250">>},
        chappe_mrf_ep_native_sdp:normalize_source(<<"silence_stream://250">>)
    ),
    ?assertEqual(
        {ok,
            {tone, #{
                freqs => [480, 620], on_ms => 500, off_ms => 500, repeat => 3
            }},
            <<"tone_stream://%(500,500,480,620);loops=3">>},
        chappe_mrf_ep_native_sdp:normalize_source(
            <<"tone_stream://%(500,500,480,620);loops=3">>
        )
    ),
    ?assertEqual(
        {ok,
            {tone, #{
                freqs => [440], on_ms => 400, off_ms => 200, repeat => infinity
            }},
            <<"tone_stream://%(400,200,440);loops=-1">>},
        chappe_mrf_ep_native_sdp:normalize_source(
            <<"tone_stream://%(400,200,440);loops=-1">>
        )
    ),
    ?assertEqual(
        {ok, {tone, fr_busy}, <<"tone">>},
        chappe_mrf_ep_native_sdp:normalize_source({tone, fr_busy})
    ),
    ?assertMatch(
        {error, {bad_source, _}},
        chappe_mrf_ep_native_sdp:normalize_source(<<"tone_stream://bogus">>)
    ).
