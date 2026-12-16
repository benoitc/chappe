%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc RFC 4733 telephone-event (DTMF) codec, RX deduplicator, and TX
%% packetizer for chappe_audio_ep.
-module(chappe_audio_dtmf).

-export([
    digit_to_event/1,
    event_to_digit/1,
    rx_new/0,
    rx_packet/3,
    tx_new/1,
    tx_new/2,
    tx_enqueue/3,
    tx_step/2,
    tx_active/1,
    tx_queue_len/1
]).

-export_type([rx/0, tx/0, tx_opts/0]).

-define(END_REPEATS, 3).
-define(DEFAULT_TONE_MS, 160).
-define(DEFAULT_GAP_MS, 80).
-define(DEFAULT_VOLUME, 10).
-define(TICK_MS, 20).
-define(RECENT_LIMIT, 8).
-define(DEFAULT_MAX_QUEUE, 64).
-define(MAX_TONE_MS, 5000).
-define(MAX_GAP_MS, 5000).

-record(rx, {
    %% Recent {Ts, Event} pairs already delivered, preventing duplicate
    %% delivery on continuations, 3x end-bit retransmits, or late out-of-order
    %% packets from a preceding digit.
    seen = [] :: [{non_neg_integer(), 0..15}]
}).

-record(tx_cur, {
    event :: 0..15,
    start_ts :: non_neg_integer(),
    first :: boolean(),
    ticks_left :: non_neg_integer(),
    end_left :: non_neg_integer(),
    gap_left :: non_neg_integer(),
    dur_units :: non_neg_integer(),
    step_units :: pos_integer(),
    volume :: 0..63
}).

-record(tx, {
    rate :: pos_integer(),
    cur = undefined :: #tx_cur{} | undefined,
    queue = queue:new() :: queue:queue({
        0..15, pos_integer(), non_neg_integer(), 0..63
    }),
    queue_len = 0 :: non_neg_integer(),
    max_queue = ?DEFAULT_MAX_QUEUE :: pos_integer()
}).

-opaque rx() :: #rx{}.
-opaque tx() :: #tx{}.

-type tx_opts() :: #{
    duration_ms => pos_integer(),
    gap_ms => non_neg_integer(),
    volume => 0..63
}.

%% Map an ASCII DTMF character to its RFC 4733 event code (0..15).
-spec digit_to_event(byte()) -> {ok, 0..15} | error.
digit_to_event(C) when C >= $0, C =< $9 -> {ok, C - $0};
digit_to_event($*) -> {ok, 10};
digit_to_event($#) -> {ok, 11};
digit_to_event(C) when C >= $A, C =< $D -> {ok, 12 + (C - $A)};
digit_to_event(C) when C >= $a, C =< $d -> {ok, 12 + (C - $a)};
digit_to_event(_) -> error.

%% Map an RFC 4733 DTMF event code (0..15) to its 1-byte ASCII binary.
-spec event_to_digit(0..15) -> binary().
event_to_digit(E) when E >= 0, E =< 9 -> <<($0 + E)>>;
event_to_digit(10) -> <<"*">>;
event_to_digit(11) -> <<"#">>;
event_to_digit(E) when E >= 12, E =< 15 -> <<($A + (E - 12))>>.

%% ---- RX ----

-spec rx_new() -> rx().
rx_new() ->
    #rx{}.

%% Decode one RFC 4733 payload with its RTP timestamp. Emits each DTMF digit
%% once (even if the initial packet was lost and only E=1 packets arrive, or
%% if continuations and end-bit retransmits repeat the same {Ts, Event}).
-spec rx_packet(non_neg_integer(), binary(), rx()) ->
    {none | {digit, binary()}, rx()}.
rx_packet(
    Ts, <<Event:8, _E:1, _R:1, _Vol:6, _Dur:16>>, #rx{seen = Seen} = Rx
) when
    Event =< 15
->
    Key = {Ts, Event},
    case lists:member(Key, Seen) of
        true ->
            {none, Rx};
        false ->
            Seen1 = lists:sublist([Key | Seen], ?RECENT_LIMIT),
            {{digit, event_to_digit(Event)}, Rx#rx{seen = Seen1}}
    end;
rx_packet(_Ts, _Other, Rx) ->
    {none, Rx}.

%% ---- TX ----

-spec tx_new(pos_integer()) -> tx().
tx_new(Rate) when is_integer(Rate), Rate > 0 ->
    MaxQ = application:get_env(
        chappe_audio, dtmf_max_queue, ?DEFAULT_MAX_QUEUE
    ),
    tx_new(Rate, MaxQ).

-spec tx_new(pos_integer(), pos_integer()) -> tx().
tx_new(Rate, MaxQueue) when
    is_integer(Rate), Rate > 0, is_integer(MaxQueue), MaxQueue > 0
->
    #tx{rate = Rate, max_queue = MaxQueue}.

-spec tx_active(tx()) -> boolean().
tx_active(#tx{cur = undefined, queue_len = 0}) ->
    false;
tx_active(_) ->
    true.

-spec tx_queue_len(tx()) -> non_neg_integer().
tx_queue_len(#tx{queue_len = Len}) ->
    Len.

%% Enqueue DTMF digits for RFC 4733 transmission.
%% Checks capacity before allocating or parsing payload data and rejects
%% overflow with `{error, buffer_full}'.
-spec tx_enqueue(iodata(), tx_opts(), tx()) ->
    {ok, tx()} | {error, bad_digits | buffer_full}.
tx_enqueue(
    Digits0, Opts, #tx{queue = Q0, queue_len = Len, max_queue = Max} = Tx
) when
    is_map(Opts)
->
    case safe_iodata_size(Digits0) of
        error ->
            {error, bad_digits};
        N when Len + N > Max ->
            {error, buffer_full};
        N ->
            enqueue_validated(Digits0, N, Opts, Q0, Len, Tx)
    end;
tx_enqueue(_, _, _) ->
    {error, bad_digits}.

safe_iodata_size(Data) ->
    try
        iolist_size(Data)
    catch
        error:badarg -> error
    end.

enqueue_validated(Digits0, N, Opts, Q0, Len, Tx) ->
    DurMs = maps:get(duration_ms, Opts, ?DEFAULT_TONE_MS),
    GapMs = maps:get(gap_ms, Opts, ?DEFAULT_GAP_MS),
    Vol = maps:get(volume, Opts, ?DEFAULT_VOLUME),
    case
        is_integer(DurMs) andalso DurMs >= ?TICK_MS andalso
            DurMs =< ?MAX_TONE_MS andalso
            is_integer(GapMs) andalso GapMs >= 0 andalso
            GapMs =< ?MAX_GAP_MS andalso
            is_integer(Vol) andalso Vol >= 0 andalso Vol =< 63
    of
        true ->
            case parse_digits(iolist_to_binary(Digits0), []) of
                {ok, Events} ->
                    Q1 = lists:foldl(
                        fun(Ev, Q) -> queue:in({Ev, DurMs, GapMs, Vol}, Q) end,
                        Q0,
                        Events
                    ),
                    {ok, Tx#tx{queue = Q1, queue_len = Len + N}};
                error ->
                    {error, bad_digits}
            end;
        false ->
            {error, bad_digits}
    end.

parse_digits(<<>>, Acc) ->
    {ok, lists:reverse(Acc)};
parse_digits(<<C, Rest/binary>>, Acc) ->
    case digit_to_event(C) of
        {ok, Ev} -> parse_digits(Rest, [Ev | Acc]);
        error -> error
    end.

%% Advance TX by one 20 ms tick at RTP timestamp NowTs.
%% Returns none (idle or in inter-digit gap) or {packet, StartTs, M, Payload}.
-spec tx_step(non_neg_integer(), tx()) ->
    {none | {packet, non_neg_integer(), 0 | 1, binary()}, tx()}.
tx_step(
    NowTs, #tx{cur = undefined, queue = Q, queue_len = Len, rate = Rate} = Tx
) ->
    case queue:out(Q) of
        {empty, _} ->
            {none, Tx};
        {{value, {Ev, DurMs, GapMs, Vol}}, Q1} ->
            Ticks = max(1, (DurMs + ?TICK_MS - 1) div ?TICK_MS),
            GapTicks = (GapMs + ?TICK_MS - 1) div ?TICK_MS,
            Cur = #tx_cur{
                event = Ev,
                start_ts = NowTs,
                first = true,
                ticks_left = Ticks,
                end_left = ?END_REPEATS,
                gap_left = GapTicks,
                dur_units = 0,
                step_units = Rate div 50,
                volume = Vol
            },
            tx_step(NowTs, Tx#tx{
                cur = Cur, queue = Q1, queue_len = max(0, Len - 1)
            })
    end;
tx_step(_NowTs, #tx{cur = #tx_cur{ticks_left = T} = C} = Tx) when T > 0 ->
    Dur1 = min(16#FFFF, C#tx_cur.dur_units + C#tx_cur.step_units),
    M =
        case C#tx_cur.first of
            true -> 1;
            false -> 0
        end,
    Payload = <<(C#tx_cur.event):8, 0:1, 0:1, (C#tx_cur.volume):6, Dur1:16>>,
    C1 = C#tx_cur{first = false, ticks_left = T - 1, dur_units = Dur1},
    {{packet, C#tx_cur.start_ts, M, Payload}, Tx#tx{cur = C1}};
tx_step(_NowTs, #tx{cur = #tx_cur{end_left = E} = C} = Tx) when E > 0 ->
    Payload =
        <<
            (C#tx_cur.event):8,
            1:1,
            0:1,
            (C#tx_cur.volume):6,
            (C#tx_cur.dur_units):16
        >>,
    C1 =
        case {E - 1, C#tx_cur.gap_left} of
            {0, 0} -> undefined;
            {E1, _} -> C#tx_cur{end_left = E1}
        end,
    {{packet, C#tx_cur.start_ts, 0, Payload}, Tx#tx{cur = C1}};
tx_step(_NowTs, #tx{cur = #tx_cur{gap_left = G} = C} = Tx) when G > 0 ->
    C1 =
        case G - 1 of
            0 -> undefined;
            G1 -> C#tx_cur{gap_left = G1}
        end,
    {none, Tx#tx{cur = C1}}.
