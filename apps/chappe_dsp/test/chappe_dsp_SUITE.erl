%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_dsp_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    fax_cng_and_ced_detection/1,
    french_and_etsi_super_tone_detection/1,
    v18_european_and_us_textphones/1,
    audio_softfax_loopback/1,
    t38_softfax_loopback_over_udptl/1,
    owner_exit_cleans_up_port/1,
    worker_bounds_and_overload/1,
    worker_port_exit_reclaims_pending/1
]).

all() ->
    [
        fax_cng_and_ced_detection,
        french_and_etsi_super_tone_detection,
        v18_european_and_us_textphones,
        audio_softfax_loopback,
        t38_softfax_loopback_over_udptl,
        owner_exit_cleans_up_port,
        worker_bounds_and_overload,
        worker_port_exit_reclaims_pending
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(chappe_dsp),
    case chappe_dsp:available() of
        true -> Config;
        false -> {skip, "chappe_dsp_port not built (SKIP_DSP_BUILD)"}
    end.

end_per_suite(_Config) ->
    _ = application:stop(chappe_dsp),
    ok.

%% req: DSP-01
fax_cng_and_ced_detection(_Config) ->
    %% 1. Detect 1100 Hz CNG on 8 kHz PCM.
    {ok, W1} = chappe_dsp:start_fax_detector(#{tone => cng}),
    CngOn = sine_pcm(1100, 8000, 500, 12000),
    CngOff = silence_pcm(8000, 3000),
    feed_chunks(W1, <<CngOn/binary, CngOff/binary, CngOn/binary>>, 320),
    receive
        {chappe_dsp, W1, {fax_tone, cng, _}} -> ok
    after 3000 ->
        ct:fail(no_cng_detected)
    end,
    ok = chappe_dsp:stop(W1),

    %% 2. Detect 2100 Hz CED on 16 kHz wideband PCM (decimated to 8 kHz) via `any`.
    {ok, W2} = chappe_dsp:start_fax_detector(#{tone => any, rate => 16000}),
    Ced16 = sine_pcm(2100, 16000, 1200, 12000),
    feed_chunks(W2, Ced16, 640),
    receive
        {chappe_dsp, W2, {fax_tone, ced, _}} -> ok
    after 3000 ->
        ct:fail(no_ced_detected_wideband)
    end,
    ok = chappe_dsp:stop(W2).

%% req: DSP-02
french_and_etsi_super_tone_detection(_Config) ->
    %% French 440 Hz busy: 500 ms on / 500 ms off.
    {ok, Fr} = chappe_dsp:start_tone_detector(fr),
    On440 = sine_pcm(440, 8000, 500, 12000),
    Off500 = silence_pcm(8000, 500),
    BusyFr = iolist_to_binary([On440, Off500, On440, Off500, On440, Off500]),
    feed_chunks(Fr, BusyFr, 320),
    receive
        {chappe_dsp, Fr, {tone, <<"busy">>, _}} -> ok
    after 3000 ->
        ct:fail(no_french_busy_detected)
    end,
    ok = chappe_dsp:stop(Fr),

    %% ETSI 425 Hz busy: 500 ms on / 500 ms off.
    {ok, Etsi} = chappe_dsp:start_tone_detector(<<"etsi">>),
    On425 = sine_pcm(425, 8000, 500, 12000),
    BusyEtsi = iolist_to_binary([On425, Off500, On425, Off500, On425, Off500]),
    feed_chunks(Etsi, BusyEtsi, 320),
    receive
        {chappe_dsp, Etsi, {tone, <<"busy">>, _}} -> ok
    after 3000 ->
        ct:fail(no_etsi_busy_detected)
    end,
    ok = chappe_dsp:stop(Etsi).

%% req: DSP-03
v18_european_and_us_textphones(_Config) ->
    %% Exercise European (FR V.23/Minitel, EDT, V.21, DTMF, 50-baud Baudot)
    %% and North American (45.45-baud Baudot) textphone modes end to end.
    Modes = [
        {v23, <<"BONJOUR 114">>, <<"BONJOUR 114">>},
        {edt, <<"HALLO EU">>, <<"HALLO EU">>},
        {v21, <<"HEJ 112">>, <<"HEJ 112">>},
        {bell103, <<"BELL 103">>, <<"BELL 103">>},
        {dtmf, <<"HELP">>, <<"HELP">>},
        {baudot50, <<"UK 50 BAUD">>, <<"UK 50 BAUD">>},
        {baudot45, <<"US 911 GA">>, <<"US 911 GA">>}
    ],
    lists:foreach(
        fun({Mode, Msg, Expected}) ->
            run_v18_loop(Mode, Msg, Expected)
        end,
        Modes
    ),
    %% Also verify answerer `auto' detects a French V.23 caller automatically.
    {ok, AutoTx} = chappe_dsp:start_v18(#{calling => true, mode => v23}),
    {ok, AutoRx} = chappe_dsp:start_v18(#{calling => false, mode => auto}),
    ok = chappe_dsp:v18_send(AutoTx, <<"AUTO 114">>),
    AutoGot = pump_v18(AutoTx, AutoRx, 300, <<>>),
    ok = chappe_dsp:stop(AutoTx),
    ok = chappe_dsp:stop(AutoRx),
    ?assertNotEqual(nomatch, binary:match(AutoGot, <<"AUTO 114">>)).

run_v18_loop(Mode, Msg, Expected) ->
    {ok, Tx} = chappe_dsp:start_v18(#{calling => true, mode => Mode}),
    {ok, Rx} = chappe_dsp:start_v18(#{calling => false, mode => Mode}),
    ok = chappe_dsp:v18_send(Tx, Msg),
    Got = pump_v18(Tx, Rx, 250, <<>>),
    ok = chappe_dsp:stop(Tx),
    ok = chappe_dsp:stop(Rx),
    case binary:match(Got, Expected) of
        nomatch ->
            ct:fail({v18_mismatch, Mode, Expected, Got});
        _ ->
            ok
    end.

pump_v18(_Tx, _Rx, 0, Acc) ->
    Acc;
pump_v18(Tx, Rx, N, Acc) ->
    {ok, PcmA} = chappe_dsp:tx_pcm(Tx, 160),
    ok = chappe_dsp:rx_pcm(Rx, PcmA),
    {ok, PcmB} = chappe_dsp:tx_pcm(Rx, 160),
    ok = chappe_dsp:rx_pcm(Tx, PcmB),
    Acc1 = drain_v18_text(Rx, Acc),
    pump_v18(Tx, Rx, N - 1, Acc1).

drain_v18_text(Rx, Acc) ->
    receive
        {chappe_dsp, Rx, {v18_text, Chunk}} ->
            drain_v18_text(Rx, <<Acc/binary, Chunk/binary>>)
    after 0 ->
        Acc
    end.

%% req: DSP-04
audio_softfax_loopback(Config) ->
    Priv = ?config(priv_dir, Config),
    TxPath = filename:join(Priv, "tx_audio.tif"),
    RxPath = filename:join(Priv, "rx_audio.tif"),
    ok = chappe_dsp_test_tiff:write_page(TxPath),
    {ok, Tx} = chappe_dsp:start_txfax(TxPath, #{
        transport => audio,
        ident => <<"+33100000001">>,
        ecm => true
    }),
    {ok, Rx} = chappe_dsp:start_rxfax(RxPath, #{
        transport => audio,
        ident => <<"+33100000002">>,
        ecm => true
    }),
    {TxDone, RxDone} = pump_audio_fax(Tx, Rx, 3000, undefined, undefined),
    ok = chappe_dsp:stop(Tx),
    ok = chappe_dsp:stop(Rx),
    ?assertMatch(#{status := ok, pages_tx := 1}, TxDone),
    ?assertMatch(#{status := ok, pages_rx := 1}, RxDone),
    {ok, RxBytes} = file:read_file(RxPath),
    ?assert(byte_size(RxBytes) > 100),
    ?assertMatch(<<"II", 42:16/little, _/binary>>, RxBytes).

pump_audio_fax(_Tx, _Rx, 0, TxDone, RxDone) ->
    {TxDone, RxDone};
pump_audio_fax(_Tx, _Rx, _N, TxDone, RxDone) when
    TxDone =/= undefined, RxDone =/= undefined
->
    {TxDone, RxDone};
pump_audio_fax(Tx, Rx, N, TxDone, RxDone) ->
    {ok, PcmTx} = chappe_dsp:tx_pcm(Tx, 160),
    {ok, PcmRx} = chappe_dsp:tx_pcm(Rx, 160),
    ok = chappe_dsp:rx_pcm(Rx, PcmTx),
    ok = chappe_dsp:rx_pcm(Tx, PcmRx),
    {TxDone1, RxDone1} = drain_fax_done(Tx, Rx, TxDone, RxDone),
    pump_audio_fax(Tx, Rx, N - 1, TxDone1, RxDone1).

%% req: DSP-06
t38_softfax_loopback_over_udptl(Config) ->
    Priv = ?config(priv_dir, Config),
    TxPath = filename:join(Priv, "tx_t38.tif"),
    RxPath = filename:join(Priv, "rx_t38.tif"),
    ok = chappe_dsp_test_tiff:write_page(TxPath),
    {ok, Tx} = chappe_dsp:start_txfax(TxPath, #{
        transport => t38,
        ident => <<"+33100000010">>,
        ecm => true
    }),
    {ok, Rx} = chappe_dsp:start_rxfax(RxPath, #{
        transport => t38,
        ident => <<"+33100000020">>,
        ecm => true
    }),
    Init = #{
        tx_hist => [],
        rx_hist => [],
        tx_last => undefined,
        rx_last => undefined,
        dropped => false,
        tx_done => undefined,
        rx_done => undefined
    },
    Final = pump_t38_fax(Tx, Rx, 3000, Init),
    ok = chappe_dsp:stop(Tx),
    ok = chappe_dsp:stop(Rx),
    ?assertMatch(#{status := ok, pages_tx := 1}, maps:get(tx_done, Final)),
    ?assertMatch(#{status := ok, pages_rx := 1}, maps:get(rx_done, Final)),
    {ok, RxBytes} = file:read_file(RxPath),
    ?assert(byte_size(RxBytes) > 100),
    ?assertMatch(<<"II", 42:16/little, _/binary>>, RxBytes).

pump_t38_fax(_Tx, _Rx, 0, St) ->
    St;
pump_t38_fax(_Tx, _Rx, _N, #{tx_done := A, rx_done := B} = St) when
    A =/= undefined, B =/= undefined
->
    St;
pump_t38_fax(Tx, Rx, N, St) ->
    ok = chappe_dsp:t38_tick(Tx, 160),
    ok = chappe_dsp:t38_tick(Rx, 160),
    St1 = drain_t38_events(Tx, Rx, St),
    pump_t38_fax(Tx, Rx, N - 1, St1).

drain_t38_events(Tx, Rx, St) ->
    receive
        {chappe_dsp, Tx, {t38_tx, Seq, _Cnt, Ifp}} ->
            Hist = maps:get(tx_hist, St),
            Wire = chappe_dsp_udptl:encode(Seq, Ifp, lists:sublist(Hist, 2)),
            St1 = St#{tx_hist => lists:sublist([Ifp | Hist], 3)},
            %% Drop one packet (seq 3) and prove UDPTL redundancy recovers it.
            case Seq =:= 3 andalso not maps:get(dropped, St1) of
                true ->
                    drain_t38_events(Tx, Rx, St1#{dropped => true});
                false ->
                    {ok, Dec} = chappe_dsp_udptl:decode(Wire),
                    Pairs = chappe_dsp_udptl:recover(
                        Dec, maps:get(rx_last, St1)
                    ),
                    lists:foreach(
                        fun({S, P}) -> chappe_dsp:t38_rx(Rx, S, P) end, Pairs
                    ),
                    Last =
                        case Pairs of
                            [] -> maps:get(rx_last, St1);
                            _ -> element(1, lists:last(Pairs))
                        end,
                    drain_t38_events(Tx, Rx, St1#{rx_last => Last})
            end;
        {chappe_dsp, Rx, {t38_tx, Seq, _Cnt, Ifp}} ->
            Hist = maps:get(rx_hist, St),
            Wire = chappe_dsp_udptl:encode(Seq, Ifp, lists:sublist(Hist, 2)),
            {ok, Dec} = chappe_dsp_udptl:decode(Wire),
            Pairs = chappe_dsp_udptl:recover(Dec, maps:get(tx_last, St)),
            lists:foreach(
                fun({S, P}) -> chappe_dsp:t38_rx(Tx, S, P) end, Pairs
            ),
            Last =
                case Pairs of
                    [] -> maps:get(tx_last, St);
                    _ -> element(1, lists:last(Pairs))
                end,
            St1 = St#{
                rx_hist => lists:sublist([Ifp | Hist], 3),
                tx_last => Last
            },
            drain_t38_events(Tx, Rx, St1);
        {chappe_dsp, Tx, {fax_done, Res}} ->
            drain_t38_events(Tx, Rx, St#{tx_done => Res});
        {chappe_dsp, Rx, {fax_done, Res}} ->
            drain_t38_events(Tx, Rx, St#{rx_done => Res});
        {chappe_dsp, _, {fax_phase_b, _}} ->
            drain_t38_events(Tx, Rx, St);
        {chappe_dsp, _, {fax_page, _}} ->
            drain_t38_events(Tx, Rx, St)
    after 1 ->
        St
    end.

%% req: DSP-07
owner_exit_cleans_up_port(_Config) ->
    Self = self(),
    Owner = spawn(fun() ->
        {ok, W} = chappe_dsp:start_fax_detector(#{tone => cng}),
        Self ! {worker, W},
        receive
            die -> ok
        end
    end),
    W =
        receive
            {worker, Pid} -> Pid
        after 3000 -> ct:fail(no_worker)
        end,
    Mon = monitor(process, W),
    Owner ! die,
    receive
        {'DOWN', Mon, process, W, _} -> ok
    after 3000 ->
        ct:fail(worker_did_not_stop_on_owner_exit)
    end.

%% req: DSP-08
worker_bounds_and_overload(_Config) ->
    %% 1. Invalid limits and oversize payloads rejected at the edge.
    ?assertEqual(
        {error, {bad_option, max_pending}},
        chappe_dsp:start_v18(#{max_pending => 0})
    ),
    ?assertEqual(
        {error, {bad_option, max_mailbox}},
        chappe_dsp:start_v18(#{max_mailbox => 0})
    ),
    {ok, W} = chappe_dsp:start_v18(#{
        mode => v23, max_pending => 2, max_mailbox => 6
    }),
    ?assertEqual(
        {error, too_large}, chappe_dsp:v18_send(W, binary:copy(<<"A">>, 5000))
    ),
    ?assertEqual(
        {error, too_large}, chappe_dsp:rx_pcm(W, binary:copy(<<0>>, 70000))
    ),

    %% 2. Flood rx_pcm while worker is suspended: admission caps mailbox.
    Frame = silence_pcm(8000, 20),
    true = erlang:suspend_process(W),
    Results = [chappe_dsp:rx_pcm(W, Frame) || _ <- lists:seq(1, 50)],
    {message_queue_len, QLen} = process_info(W, message_queue_len),
    true = erlang:resume_process(W),
    ?assert(QLen =< 6),
    ?assert(lists:member({error, overloaded}, Results)),
    ?assert(lists:member(ok, Results)),

    %% 3. Flood concurrent tx_pcm calls past max_pending => 2: reject excess
    %% while keeping pending count bounded and reclaiming on reply.
    Self = self(),
    true = erlang:suspend_process(W),
    Pids = [
        spawn_link(fun() ->
            Self ! {tx_res, self(), chappe_dsp:tx_pcm(W, 160)}
        end)
     || _ <- lists:seq(1, 8)
    ],
    timer:sleep(30),
    true = erlang:resume_process(W),
    TxRes = [
        receive
            {tx_res, P, R} -> R
        after 5000 -> ct:fail(missing_tx_res)
        end
     || P <- Pids
    ],
    ?assert(lists:member({error, overloaded}, TxRes)),
    ?assert(
        lists:any(
            fun
                ({ok, _}) -> true;
                (_) -> false
            end,
            TxRes
        )
    ),
    #{pending := 0} = chappe_dsp:info(W),
    ok = chappe_dsp:stop(W),
    ?assertEqual({error, gone}, chappe_dsp:rx_pcm(W, Frame)).

%% req: DSP-08
worker_port_exit_reclaims_pending(_Config) ->
    {ok, W} = chappe_dsp:start_v18(#{mode => v23, max_pending => 4}),
    Self = self(),
    %% Suspend the worker, queue a synchronous call, then kill the underlying
    %% OS port so pending callers are reclaimed with an error.
    {links, Links} = process_info(W, links),
    [Port] = [P || P <- Links, is_port(P)],
    {os_pid, OsPid} = erlang:port_info(Port, os_pid),
    true = erlang:suspend_process(W),
    Caller = spawn_link(fun() ->
        Self ! {pending_res, chappe_dsp:tx_pcm(W, 160)}
    end),
    timer:sleep(30),
    _ = os:cmd("kill -9 " ++ integer_to_list(OsPid)),
    true = erlang:resume_process(W),
    Res =
        receive
            {pending_res, R} -> R
        after 5000 -> ct:fail(pending_caller_hung)
        end,
    ?assertMatch({error, _}, Res),
    _ = Caller,
    ok.

%% ---- helpers ----

drain_fax_done(Tx, Rx, TxDone, RxDone) ->
    receive
        {chappe_dsp, Tx, {fax_done, Res}} ->
            drain_fax_done(Tx, Rx, Res, RxDone);
        {chappe_dsp, Rx, {fax_done, Res}} ->
            drain_fax_done(Tx, Rx, TxDone, Res);
        {chappe_dsp, _, {fax_phase_b, _}} ->
            drain_fax_done(Tx, Rx, TxDone, RxDone);
        {chappe_dsp, _, {fax_page, _}} ->
            drain_fax_done(Tx, Rx, TxDone, RxDone)
    after 0 ->
        {TxDone, RxDone}
    end.

feed_chunks(_W, <<>>, _ChunkSize) ->
    ok;
feed_chunks(W, Bin, ChunkSize) when byte_size(Bin) >= ChunkSize ->
    <<Chunk:ChunkSize/binary, Rest/binary>> = Bin,
    ok = chappe_dsp:rx_pcm(W, Chunk),
    feed_chunks(W, Rest, ChunkSize);
feed_chunks(W, Bin, _ChunkSize) ->
    ok = chappe_dsp:rx_pcm(W, Bin).

sine_pcm(Freq, Rate, Ms, Amp) ->
    Count = (Rate * Ms) div 1000,
    Step = 2.0 * math:pi() * Freq / Rate,
    <<
        <<(round(Amp * math:sin(I * Step))):16/signed-little>>
     || I <- lists:seq(0, Count - 1)
    >>.

silence_pcm(Rate, Ms) ->
    Count = (Rate * Ms) div 1000,
    binary:copy(<<0, 0>>, Count).
