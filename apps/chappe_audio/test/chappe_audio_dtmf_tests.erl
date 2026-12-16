%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_audio_dtmf: RFC 4733 event mapping, RX deduplication, TX packetizing.
-module(chappe_audio_dtmf_tests).

-include_lib("eunit/include/eunit.hrl").

digit_mapping_test() ->
    Pairs = [
        {$0, 0, <<"0">>},
        {$9, 9, <<"9">>},
        {$*, 10, <<"*">>},
        {$#, 11, <<"#">>},
        {$A, 12, <<"A">>},
        {$d, 15, <<"D">>}
    ],
    lists:foreach(
        fun({Char, Ev, Bin}) ->
            ?assertEqual({ok, Ev}, chappe_audio_dtmf:digit_to_event(Char)),
            ?assertEqual(Bin, chappe_audio_dtmf:event_to_digit(Ev))
        end,
        Pairs
    ),
    ?assertEqual(error, chappe_audio_dtmf:digit_to_event($X)).

rx_dedup_and_loss_test() ->
    Rx0 = chappe_audio_dtmf:rx_new(),
    %% Normal digit '5' with continuations + 3x E=1 end packets at Ts=1000
    {{digit, <<"5">>}, Rx1} = chappe_audio_dtmf:rx_packet(
        1000, <<5, 10, 160:16>>, Rx0
    ),
    {none, Rx2} = chappe_audio_dtmf:rx_packet(1000, <<5, 10, 320:16>>, Rx1),
    {none, Rx3} = chappe_audio_dtmf:rx_packet(
        1000, <<5, 1:1, 0:1, 10:6, 480:16>>, Rx2
    ),
    {none, Rx4} = chappe_audio_dtmf:rx_packet(
        1000, <<5, 1:1, 0:1, 10:6, 480:16>>, Rx3
    ),
    %% Lost start packet: only E=1 arrives for consecutive '5' at new Ts=3000
    {{digit, <<"5">>}, Rx5} = chappe_audio_dtmf:rx_packet(
        3000, <<5, 1:1, 0:1, 10:6, 480:16>>, Rx4
    ),
    {none, Rx6} = chappe_audio_dtmf:rx_packet(
        3000, <<5, 1:1, 0:1, 10:6, 480:16>>, Rx5
    ),
    %% Late out-of-order retransmit of Ts=1000 is still deduplicated
    {none, Rx7} = chappe_audio_dtmf:rx_packet(
        1000, <<5, 1:1, 0:1, 10:6, 480:16>>, Rx6
    ),
    %% Unknown event (>15) and short payloads ignored
    {none, Rx8} = chappe_audio_dtmf:rx_packet(5000, <<16, 10, 160:16>>, Rx7),
    {none, _} = chappe_audio_dtmf:rx_packet(5000, <<5, 10>>, Rx8).

tx_rfc4733_packets_test() ->
    Tx0 = chappe_audio_dtmf:tx_new(16000),
    ?assertEqual(false, chappe_audio_dtmf:tx_active(Tx0)),
    ?assertEqual(
        {error, bad_digits},
        chappe_audio_dtmf:tx_enqueue(<<"1Z">>, #{}, Tx0)
    ),
    {ok, Tx1} = chappe_audio_dtmf:tx_enqueue(
        <<"1#">>, #{duration_ms => 60, gap_ms => 40}, Tx0
    ),
    ?assertEqual(true, chappe_audio_dtmf:tx_active(Tx1)),
    Pkts = step_all(10000, 320, Tx1, []),
    %% Digit '1': 3 active ticks (dur 320,640,960) + 3 end packets (E=1, dur 960)
    %% Then 2 gap ticks (none), then '#' (3 active + 3 end) + 2 gap ticks
    ?assertEqual(12, length(Pkts)),
    [{10000, 1, <<1, 0:1, 0:1, 10:6, 320:16>>} | _] = Pkts,
    EndOnes = [P || {10000, 0, <<1, 1:1, 0:1, 10:6, 960:16>>} = P <- Pkts],
    ?assertEqual(3, length(EndOnes)),
    %% Verify feeding all TX packets into RX recovers <<"1">> and <<"#">> once each
    {Digits, _} = lists:foldl(
        fun({Ts, _M, Payload}, {Acc, Rx}) ->
            case chappe_audio_dtmf:rx_packet(Ts, Payload, Rx) of
                {none, Rx1} -> {Acc, Rx1};
                {{digit, D}, Rx1} -> {[D | Acc], Rx1}
            end
        end,
        {[], chappe_audio_dtmf:rx_new()},
        Pkts
    ),
    ?assertEqual([<<"1">>, <<"#">>], lists:reverse(Digits)).

%% req: R4733-TX-1
tx_queue_bound_and_reclaim_test() ->
    Tx0 = chappe_audio_dtmf:tx_new(8000, 4),
    ?assertEqual(0, chappe_audio_dtmf:tx_queue_len(Tx0)),
    %% Oversized input rejected before enqueue without mutating state.
    ?assertEqual(
        {error, buffer_full},
        chappe_audio_dtmf:tx_enqueue(<<"12345">>, #{}, Tx0)
    ),
    ?assertEqual(0, chappe_audio_dtmf:tx_queue_len(Tx0)),
    %% Excessive duration/gap rejected.
    ?assertEqual(
        {error, bad_digits},
        chappe_audio_dtmf:tx_enqueue(<<"1">>, #{duration_ms => 10000}, Tx0)
    ),
    ?assertEqual(
        {error, bad_digits},
        chappe_audio_dtmf:tx_enqueue(<<"1">>, #{gap_ms => 10000}, Tx0)
    ),
    %% Fill to exact cap, then reject excess.
    {ok, Tx1} = chappe_audio_dtmf:tx_enqueue(
        <<"12">>, #{duration_ms => 20, gap_ms => 0}, Tx0
    ),
    {ok, Tx2} = chappe_audio_dtmf:tx_enqueue(
        <<"34">>, #{duration_ms => 20, gap_ms => 0}, Tx1
    ),
    ?assertEqual(4, chappe_audio_dtmf:tx_queue_len(Tx2)),
    ?assertEqual(
        {error, buffer_full},
        chappe_audio_dtmf:tx_enqueue(<<"5">>, #{}, Tx2)
    ),
    %% Advancing one digit frees a slot so a new digit fits again.
    {_, Tx3} = chappe_audio_dtmf:tx_step(0, Tx2),
    ?assertEqual(3, chappe_audio_dtmf:tx_queue_len(Tx3)),
    {ok, Tx4} = chappe_audio_dtmf:tx_enqueue(<<"5">>, #{}, Tx3),
    ?assertEqual(4, chappe_audio_dtmf:tx_queue_len(Tx4)).

step_all(_Ts, _Step, Tx, Acc) ->
    case chappe_audio_dtmf:tx_active(Tx) of
        false ->
            lists:reverse(Acc);
        true ->
            case chappe_audio_dtmf:tx_step(_Ts, Tx) of
                {none, Tx1} ->
                    step_all(_Ts + _Step, _Step, Tx1, Acc);
                {{packet, StartTs, M, Payload}, Tx1} ->
                    step_all(_Ts + _Step, _Step, Tx1, [
                        {StartTs, M, Payload} | Acc
                    ])
            end
    end.
