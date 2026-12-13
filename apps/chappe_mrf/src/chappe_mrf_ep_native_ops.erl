%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Caller-side media operations (play, play_info, record, speak) for
%% native chappe_audio_ep endpoints (chappe_mrf_ep_native).
-module(chappe_mrf_ep_native_ops).

-export([
    play/3,
    play_info/3,
    record/3,
    speak/3,
    deliver_file/3
]).

-define(DEFAULT_PLAY_TIMEOUT, 600000).

%% ---- playback ----

-spec play(pid(), term(), map()) ->
    ok | {ok, {stopped, binary()}} | {error, term()}.
play(_Ep, [], _Opts) ->
    ok;
play(Ep, [H | _] = Files, Opts) when is_binary(H); is_tuple(H) ->
    play_list(Ep, Files, Opts);
play(Ep, File, Opts) ->
    unwrap_play(play_one(Ep, File, Opts)).

-spec play_info(pid(), term(), map()) ->
    {ok, #{ms := non_neg_integer(), response := binary()}} | {error, term()}.
play_info(Ep, File, Opts) ->
    case play_one(Ep, File, Opts) of
        {ok, {stopped, _Key}} ->
            {ok, #{ms => 0, response => <<"FILE PLAYED">>}};
        {ok, Info} ->
            {ok, Info};
        {error, _} = Err ->
            Err
    end.

play_list(_Ep, [], _Opts) ->
    ok;
play_list(Ep, [File | Rest], Opts) ->
    case play_one(Ep, File, Opts) of
        {ok, {stopped, Key}} -> {ok, {stopped, Key}};
        {ok, #{stopped := true}} -> ok;
        {ok, _Info} -> play_list(Ep, Rest, Opts);
        {error, _} = Err -> Err
    end.

play_one(Ep, File, Opts) ->
    case check_play_opts(Opts) of
        ok ->
            case chappe_mrf_ep_native_sdp:normalize_source(File) of
                {ok, Norm, Label} ->
                    run_play(Ep, Norm, Label, Opts);
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

check_play_opts(#{limit_secs := S}) when not is_integer(S); S < 1 ->
    {error, {bad_option, limit_secs}};
check_play_opts(#{timeout := T}) when T =/= infinity, not is_integer(T) ->
    {error, {bad_option, timeout}};
check_play_opts(#{timeout := T}) when is_integer(T), T =< 0 ->
    {error, {bad_option, timeout}};
check_play_opts(_) ->
    ok.

run_play(Ep, Norm, Label, Opts) ->
    Loop = maps:get(loop, Opts, false),
    Terms = to_terms(maps:get(terminators, Opts, undefined)),
    LimitMs = play_limit_ms(Opts),
    with_waiter(Ep, fun(Mon) ->
        StartMs = erlang:monotonic_time(millisecond),
        case
            chappe_mrf_ep_native:media(
                Ep, {start_play, Norm, #{loop => Loop}, Label}
            )
        of
            {ok, Ref} ->
                wait_play(Ep, Mon, Ref, Terms, StartMs, LimitMs);
            {error, _} = Err ->
                Err
        end
    end).

wait_play(Ep, Mon, Ref, Terms, StartMs, LimitMs) ->
    Timeout = remaining_ms(StartMs, LimitMs),
    receive
        {native_ep, Ep, {play_done, Ref, eof}} ->
            Elapsed = erlang:monotonic_time(millisecond) - StartMs,
            {ok, #{ms => Elapsed, response => <<"FILE PLAYED">>}};
        {native_ep, Ep, {play_done, Ref, _Reason}} ->
            stopped_info(StartMs);
        {native_ep, Ep, {dtmf, Digit}} when Terms =/= undefined ->
            on_play_dtmf(Ep, Digit, Terms, fun() ->
                wait_play(Ep, Mon, Ref, Terms, StartMs, LimitMs)
            end);
        {native_ep, Ep, {stopped, current}} ->
            stopped_info(StartMs);
        {native_ep, Ep, {stopped, all}} ->
            {error, flushed};
        {native_ep, Ep, hangup} ->
            {error, hangup};
        {'DOWN', Mon, process, Ep, _} ->
            {error, hangup}
    after Timeout ->
        _ = chappe_mrf_ep_native:media(Ep, stop_playback),
        stopped_info(StartMs)
    end.

stopped_info(StartMs) ->
    Elapsed = erlang:monotonic_time(millisecond) - StartMs,
    {ok, #{ms => Elapsed, response => <<"FILE PLAYED">>, stopped => true}}.

unwrap_play({ok, {stopped, Key}}) -> {ok, {stopped, Key}};
unwrap_play({ok, _Info}) -> ok;
unwrap_play({error, _} = Err) -> Err.

on_play_dtmf(Ep, Digit, Terms, Continue) ->
    case match_term(Digit, Terms) of
        true ->
            _ = chappe_mrf_ep_native:media(Ep, stop_playback),
            {ok, {stopped, Digit}};
        false ->
            Continue()
    end.

play_limit_ms(#{limit_secs := Secs}) ->
    Secs * 1000;
play_limit_ms(#{timeout := infinity}) ->
    ?DEFAULT_PLAY_TIMEOUT;
play_limit_ms(#{timeout := Ms}) ->
    Ms;
play_limit_ms(_) ->
    ?DEFAULT_PLAY_TIMEOUT.

remaining_ms(StartMs, LimitMs) ->
    max(0, LimitMs - (erlang:monotonic_time(millisecond) - StartMs)).

%% ---- recording ----

-spec record(pid(), term(), map()) -> ok | {ok, binary()} | {error, term()}.
record(Ep, Path, Opts) ->
    case maybe_beep(Ep, Opts) of
        ok ->
            do_record(Ep, Path, Opts);
        {error, Why} ->
            {error, {beep, Why}}
    end.

maybe_beep(_Ep, #{beep := false}) ->
    ok;
maybe_beep(Ep, #{beep := true}) ->
    play(Ep, {tone, beep}, #{});
maybe_beep(Ep, #{beep := Source}) ->
    play(Ep, Source, #{});
maybe_beep(_Ep, _) ->
    ok.

do_record(Ep, Path, Opts) ->
    RecOpts = build_rec_opts(Ep, Opts),
    Terms = to_terms(maps:get(terminators, Opts, undefined)),
    Timeout = record_timeout_ms(Opts),
    with_waiter(Ep, fun(Mon) ->
        case chappe_mrf_ep_native:media(Ep, {start_record, RecOpts}) of
            {ok, Ref} ->
                case wait_record(Ep, Mon, Ref, Terms, Timeout) of
                    {ok, Id} -> finish_record(Path, Id, Opts);
                    {error, _} = Err -> Err
                end;
            {error, _} = Err ->
                Err
        end
    end).

wait_record(Ep, Mon, Ref, Terms, Timeout) ->
    receive
        {native_ep, Ep, {record_done, Ref, #{id := Id}}} ->
            {ok, Id};
        {native_ep, Ep, {dtmf, Digit}} when Terms =/= undefined ->
            case match_term(Digit, Terms) of
                true -> stop_and_id(Ep);
                false -> wait_record(Ep, Mon, Ref, Terms, Timeout)
            end;
        {native_ep, Ep, {stopped, current}} ->
            stop_and_id(Ep);
        {native_ep, Ep, {stopped, all}} ->
            _ = chappe_mrf_ep_native:media(Ep, stop_record),
            {error, flushed};
        {native_ep, Ep, hangup} ->
            {error, hangup};
        {'DOWN', Mon, process, Ep, _} ->
            {error, hangup}
    after Timeout ->
        stop_and_id(Ep)
    end.

stop_and_id(Ep) ->
    case chappe_mrf_ep_native:media(Ep, stop_record) of
        {ok, #{id := Id}} -> {ok, Id};
        {error, _} = Err -> Err
    end.

finish_record(Path, Id, Opts) ->
    case
        chappe_mrf_store:wanted(Opts) orelse Path =:= store orelse Path =:= <<>>
    of
        true -> {ok, Id};
        false -> deliver_file(Id, iolist_to_binary(Path), true)
    end.

%% Copy a recording written to chappe_audio_store out to DestPath.
-spec deliver_file(binary() | undefined, binary(), boolean()) ->
    ok | {error, term()}.
deliver_file(undefined, _DestPath, _DeleteAfter) ->
    {error, no_recording};
deliver_file(Id, DestPath, DeleteAfter) ->
    case chappe_audio_store:get(Id) of
        {ok, #{path := SrcPath}} ->
            ok = filelib:ensure_dir(DestPath),
            Res =
                case file:copy(SrcPath, DestPath) of
                    {ok, _} -> ok;
                    {error, _} = Err -> Err
                end,
            _ = DeleteAfter andalso chappe_audio_store:delete(Id),
            Res;
        {ok, _} ->
            {error, no_path};
        {error, _} = Err ->
            Err
    end.

build_rec_opts(Ep, Opts) ->
    Ref = rec_ref(Ep, Opts),
    Ch =
        case maps:get(stereo, Opts, false) of
            true -> stereo;
            false -> mono
        end,
    Base = #{
        call_ref => Ref,
        channels => Ch,
        source => maps:get(source, Opts, native),
        parties => maps:get(parties, Opts, [])
    },
    add_rec_limits(Base, Opts).

add_rec_limits(Base, Opts) ->
    B1 =
        case Opts of
            #{max_ms := Ms} -> Base#{max_ms => Ms};
            #{max_secs := Secs} -> Base#{max_ms => Secs * 1000};
            _ -> Base
        end,
    B2 =
        case Opts of
            #{silence_db := Db} ->
                B1#{
                    silence_db => Db,
                    silence_ms => maps:get(silence_ms, Opts, 2000)
                };
            #{silence_thresh := Thr} when is_number(Thr), Thr > 0 ->
                Db = 20.0 * math:log10(min(1.0, Thr / 32768.0)),
                Hits = maps:get(silence_hits, Opts, 3),
                B1#{
                    silence_db => Db,
                    silence_ms => maps:get(silence_ms, Opts, Hits * 1000)
                };
            _ ->
                B1
        end,
    maps:merge(B2, maps:with([wait_for_speech, initial_silence_ms], Opts)).

rec_ref(_Ep, #{ref := Ref}) when is_binary(Ref) ->
    Ref;
rec_ref(Ep, _Opts) ->
    case chappe_mrf_endpoint:info(Ep) of
        #{call_ref := Ref} when is_binary(Ref) -> Ref;
        #{id := Id} -> Id;
        _ -> chappe_mrf_lib:new_id()
    end.

record_timeout_ms(#{timeout := Ms}) when is_integer(Ms), Ms > 0 ->
    Ms;
record_timeout_ms(_) ->
    ?DEFAULT_PLAY_TIMEOUT.

%% ---- speak (optional TTS callback) ----

-spec speak(pid(), iodata(), map()) ->
    ok | {ok, {stopped, binary()}} | {error, term()}.
speak(Ep, Text, Opts) ->
    case resolve_tts(Ep, Opts) of
        undefined ->
            {error, unsupported};
        Fun when is_function(Fun, 2) ->
            TtsOpts = maps:without(
                [tts, terminators, timeout, limit_secs], Opts
            ),
            case Fun(iolist_to_binary(Text), TtsOpts) of
                {ok, {stream, SrcRate, Producer}} when
                    is_function(Producer, 1)
                ->
                    run_stream_tts(Ep, SrcRate, Producer, Opts);
                {ok, Source} ->
                    play(
                        Ep,
                        Source,
                        maps:with([terminators, timeout, limit_secs], Opts)
                    );
                {error, _} = Err ->
                    Err
            end;
        _ ->
            {error, {bad_option, tts}}
    end.

resolve_tts(_Ep, #{tts := Fun}) ->
    Fun;
resolve_tts(Ep, _) ->
    case chappe_mrf_ep_native:tts_fun(Ep) of
        undefined ->
            case application:get_env(chappe_mrf, tts) of
                {ok, Fun} -> Fun;
                undefined -> undefined
            end;
        Fun ->
            Fun
    end.

run_stream_tts(Ep, SrcRate, Producer, Opts) ->
    Terms = to_terms(maps:get(terminators, Opts, undefined)),
    LimitMs = play_limit_ms(Opts),
    with_waiter(Ep, fun(Mon) ->
        StartMs = erlang:monotonic_time(millisecond),
        case
            chappe_mrf_ep_native:media(
                Ep, {start_stream, #{rate => SrcRate}, <<"tts">>}
            )
        of
            {ok, Ref} ->
                drive_stream_tts(
                    Ep, Mon, Ref, Producer, Terms, StartMs, LimitMs
                );
            {error, _} = Err ->
                Err
        end
    end).

drive_stream_tts(Ep, Mon, Ref, Producer, Terms, StartMs, LimitMs) ->
    Self = self(),
    {ProdPid, ProdMon} = spawn_monitor(fun() ->
        Push = fun(Chunk) ->
            chappe_mrf_ep_native:media(Ep, {push_pcm, Ref, Chunk})
        end,
        Res = Producer(Push),
        _ = chappe_mrf_ep_native:media(Ep, {end_stream, Ref}),
        Self ! {tts_producer_done, Ref, Res}
    end),
    try
        stream_wait(Ep, Mon, ProdMon, Ref, Terms, StartMs, LimitMs)
    after
        exit(ProdPid, kill),
        demonitor(ProdMon, [flush])
    end.

stream_wait(Ep, Mon, ProdMon, Ref, Terms, StartMs, LimitMs) ->
    Timeout = remaining_ms(StartMs, LimitMs),
    receive
        {tts_producer_done, Ref, {error, _} = Err} ->
            _ = chappe_mrf_ep_native:media(Ep, stop_playback),
            Err;
        {tts_producer_done, Ref, _Ok} ->
            unwrap_play(wait_play(Ep, Mon, Ref, Terms, StartMs, LimitMs));
        {'DOWN', ProdMon, process, _, normal} ->
            unwrap_play(wait_play(Ep, Mon, Ref, Terms, StartMs, LimitMs));
        {'DOWN', ProdMon, process, _, Reason} ->
            _ = chappe_mrf_ep_native:media(Ep, stop_playback),
            {error, {tts_failed, Reason}};
        {native_ep, Ep, {play_done, Ref, _Reason}} ->
            ok;
        {native_ep, Ep, {dtmf, Digit}} when Terms =/= undefined ->
            on_play_dtmf(Ep, Digit, Terms, fun() ->
                stream_wait(Ep, Mon, ProdMon, Ref, Terms, StartMs, LimitMs)
            end);
        {native_ep, Ep, {stopped, current}} ->
            ok;
        {native_ep, Ep, {stopped, all}} ->
            {error, flushed};
        {native_ep, Ep, hangup} ->
            {error, hangup};
        {'DOWN', Mon, process, Ep, _} ->
            {error, hangup}
    after Timeout ->
        _ = chappe_mrf_ep_native:media(Ep, stop_playback),
        ok
    end.

%% ---- waiter & DTMF helpers ----

with_waiter(Ep, Fun) ->
    case chappe_mrf_ep_native:media(Ep, {subscribe_waiter, self()}) of
        ok ->
            Mon = monitor(process, Ep),
            try
                Fun(Mon)
            after
                demonitor(Mon, [flush]),
                _ = chappe_mrf_ep_native:media(Ep, {unsubscribe_waiter, self()})
            end;
        {error, _} = Err ->
            Err
    end.

to_terms(undefined) -> undefined;
to_terms(T) when is_binary(T) -> T;
to_terms(T) when is_list(T) -> iolist_to_binary(T);
to_terms(_) -> undefined.

match_term(<<C>>, Terms) ->
    binary:match(Terms, <<C>>) =/= nomatch;
match_term(_, _) ->
    false.
