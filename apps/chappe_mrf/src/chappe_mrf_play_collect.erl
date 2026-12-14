%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Pure DTMF play-and-collect state machine and native endpoint runner.
%%
%% Implements chappe_mrf:play_collect/2 on native chappe_audio_ep endpoints
%% with barge-in, min/max digit lengths, terminators, first-digit and
%% inter-digit timeouts, regex validation, invalid-prompt retries, and
%% result => full reporting.
-module(chappe_mrf_play_collect).

-export([new/1, event/2, run/2]).
-export_type([fsm/0, action/0, input/0, step/0]).

-record(fsm, {
    file :: term(),
    invalid_file :: term(),
    min :: non_neg_integer(),
    max :: pos_integer(),
    tries_left :: pos_integer(),
    timeout :: pos_integer(),
    digit_timeout :: pos_integer(),
    terminators :: binary(),
    regexp :: re:mp(),
    result_mode :: digits | full,
    phase :: playing | collecting | playing_invalid | finishing_invalid,
    buf = <<>> :: binary(),
    last_invalid = <<>> :: binary()
}).
-opaque fsm() :: #fsm{}.

-type action() ::
    stop_play
    | {play, term()}
    | {play_invalid, term()}
    | {timer, pos_integer()}
    | cancel_timer.

-type input() ::
    {dtmf, binary()}
    | play_done
    | invalid_done
    | timeout
    | stopped
    | flushed
    | hangup.

-type step() ::
    {continue, fsm(), [action()]}
    | {done, {ok, binary() | map()} | {error, term()}}.

%% Validate play_collect/2 options and return the initial FSM + actions.
-spec new(map()) -> {ok, fsm(), [action()]} | {error, {bad_option, atom()}}.
new(#{file := File} = Opts) ->
    Min = maps:get(min, Opts, 1),
    Max = maps:get(max, Opts, 1),
    Tries = maps:get(tries, Opts, 1),
    Timeout = maps:get(timeout, Opts, 5000),
    DigitTimeout = maps:get(digit_timeout, Opts, Timeout),
    Terms = to_term_bin(maps:get(terminators, Opts, <<"#">>)),
    InvalidFile = maps:get(invalid_file, Opts, undefined),
    Regexp = maps:get(regexp, Opts, <<"[0-9*#]+">>),
    Mode =
        case maps:get(result, Opts, digits) of
            full -> full;
            _ -> digits
        end,
    validate_and_init(
        File,
        InvalidFile,
        Min,
        Max,
        Tries,
        Timeout,
        DigitTimeout,
        Terms,
        Regexp,
        Mode
    );
new(_) ->
    {error, {bad_option, file}}.

validate_and_init(
    File,
    InvalidFile,
    Min,
    Max,
    Tries,
    Timeout,
    DigitTimeout,
    Terms,
    Regexp,
    Mode
) ->
    Checks = [
        {min, is_integer(Min) andalso Min >= 0},
        {max, is_integer(Max) andalso Max >= 1 andalso Max >= Min},
        {tries, is_integer(Tries) andalso Tries >= 1},
        {timeout, is_integer(Timeout) andalso Timeout > 0},
        {digit_timeout, is_integer(DigitTimeout) andalso DigitTimeout > 0},
        {terminators, is_binary(Terms)}
    ],
    case [K || {K, false} <- Checks] of
        [Bad | _] ->
            {error, {bad_option, Bad}};
        [] ->
            compile_re(
                File,
                InvalidFile,
                Min,
                Max,
                Tries,
                Timeout,
                DigitTimeout,
                Terms,
                Regexp,
                Mode
            )
    end.

compile_re(
    File,
    InvalidFile,
    Min,
    Max,
    Tries,
    Timeout,
    DigitTimeout,
    Terms,
    Regexp,
    Mode
) ->
    try re:compile(iolist_to_binary(Regexp)) of
        {ok, Mp} ->
            Fsm = #fsm{
                file = File,
                invalid_file = InvalidFile,
                min = Min,
                max = Max,
                tries_left = Tries,
                timeout = Timeout,
                digit_timeout = DigitTimeout,
                terminators = Terms,
                regexp = Mp,
                result_mode = Mode,
                phase = playing
            },
            {ok, Fsm, [{play, File}]};
        {error, _} ->
            {error, {bad_option, regexp}}
    catch
        error:badarg ->
            {error, {bad_option, regexp}}
    end.

%% Advance the pure FSM on one input event.
-spec event(input(), fsm()) -> step().
event(hangup, _Fsm) ->
    {done, {error, hangup}};
event(flushed, _Fsm) ->
    {done, {error, flushed}};
event(stopped, Fsm) ->
    {done, {ok, format_result(Fsm, <<>>, <<>>)}};
event(play_done, #fsm{phase = playing, timeout = T} = Fsm) ->
    {continue, Fsm#fsm{phase = collecting}, [{timer, T}]};
event({dtmf, Digit}, #fsm{phase = playing} = Fsm) ->
    on_digit(Digit, Fsm#fsm{phase = collecting}, [stop_play]);
event({dtmf, Digit}, #fsm{phase = collecting} = Fsm) ->
    on_digit(Digit, Fsm, [cancel_timer]);
event(timeout, #fsm{phase = collecting} = Fsm) ->
    check_complete(Fsm, <<>>, []);
event(invalid_done, #fsm{phase = playing_invalid, file = File} = Fsm) ->
    {continue, Fsm#fsm{phase = playing}, [{play, File}]};
event(invalid_done, #fsm{phase = finishing_invalid} = Fsm) ->
    {done, {ok, format_result(Fsm, <<>>, <<>>)}};
event(_Ignored, Fsm) ->
    {continue, Fsm, []}.

on_digit(Digit, #fsm{terminators = Terms, max = Max, buf = Buf} = Fsm, Pre) ->
    case is_terminator(Digit, Terms) of
        true ->
            check_complete(Fsm, Digit, Pre);
        false ->
            Buf1 = <<Buf/binary, Digit/binary>>,
            Fsm1 = Fsm#fsm{buf = Buf1},
            case byte_size(Buf1) >= Max of
                true ->
                    check_complete(Fsm1, <<>>, Pre);
                false ->
                    {continue, Fsm1, Pre ++ [{timer, Fsm1#fsm.digit_timeout}]}
            end
    end.

check_complete(#fsm{buf = Buf, min = Min, regexp = Mp} = Fsm, Term, Pre) ->
    case entry_valid(Buf, Min, Mp) of
        true ->
            {done, {ok, format_result(Fsm, Buf, Term)}};
        false ->
            retry_or_fail(Fsm, Pre)
    end.

retry_or_fail(
    #fsm{
        buf = Buf,
        tries_left = Left,
        invalid_file = Inv,
        file = File,
        last_invalid = Prev
    } = Fsm,
    Pre
) ->
    LastInv =
        case Buf of
            <<>> -> Prev;
            _ -> Buf
        end,
    Fsm1 = Fsm#fsm{buf = <<>>, last_invalid = LastInv},
    case Left > 1 of
        true ->
            Fsm2 = Fsm1#fsm{tries_left = Left - 1},
            case Inv of
                undefined ->
                    {continue, Fsm2#fsm{phase = playing},
                        Pre ++ [{play, File}]};
                _ ->
                    {continue, Fsm2#fsm{phase = playing_invalid},
                        Pre ++ [{play_invalid, Inv}]}
            end;
        false ->
            case Inv =/= undefined andalso Buf =/= <<>> of
                true ->
                    {continue, Fsm1#fsm{phase = finishing_invalid},
                        Pre ++ [{play_invalid, Inv}]};
                false ->
                    {done, {ok, format_result(Fsm1, <<>>, <<>>)}}
            end
    end.

entry_valid(<<>>, 0, _Mp) ->
    true;
entry_valid(Buf, Min, Mp) when byte_size(Buf) >= Min ->
    re:run(Buf, Mp) =/= nomatch;
entry_valid(_Buf, _Min, _Mp) ->
    false.

format_result(#fsm{result_mode = digits}, Digits, _Term) ->
    Digits;
format_result(#fsm{result_mode = full, last_invalid = Inv}, Digits, Term) ->
    #{digits => Digits, terminator => Term, invalid => Inv}.

is_terminator(<<C>>, Terms) ->
    binary:match(Terms, <<C>>) =/= nomatch;
is_terminator(_, _) ->
    false.

to_term_bin(T) when is_binary(T) -> T;
to_term_bin(T) when is_list(T) -> iolist_to_binary(T);
to_term_bin(_) -> undefined.

%% ---- native endpoint runner ----

-record(run, {
    ep :: pid(),
    ep_mon :: reference(),
    fsm :: fsm(),
    play_ref = undefined :: reference() | undefined,
    play_kind = undefined :: prompt | invalid | undefined,
    timer_ref = undefined :: reference() | undefined
}).

%% Run play_collect/2 in the caller's process against native endpoint Ep.
-spec run(pid(), map()) -> {ok, binary() | map()} | {error, term()}.
run(Ep, Opts) ->
    case new(Opts) of
        {ok, Fsm, Actions} ->
            case chappe_mrf_ep_native:media(Ep, {subscribe_waiter, self()}) of
                ok ->
                    Mon = monitor(process, Ep),
                    Run0 = #run{ep = Ep, ep_mon = Mon, fsm = Fsm},
                    try
                        exec_actions(Actions, Run0)
                    after
                        demonitor(Mon, [flush]),
                        _ = chappe_mrf_ep_native:media(
                            Ep, {unsubscribe_waiter, self()}
                        )
                    end;
                {error, _} = Err ->
                    Err
            end;
        {error, _} = Err ->
            Err
    end.

exec_actions([], Run) ->
    wait_loop(Run);
exec_actions([stop_play | Rest], #run{ep = Ep} = Run) ->
    _ = chappe_mrf_ep_native:media(Ep, stop_playback),
    exec_actions(Rest, Run#run{play_ref = undefined, play_kind = undefined});
exec_actions([{play, Source} | Rest], Run) ->
    start_prompt(prompt, Source, Rest, Run);
exec_actions([{play_invalid, Source} | Rest], Run) ->
    start_prompt(invalid, Source, Rest, Run);
exec_actions([{timer, Ms} | Rest], Run) ->
    Run1 = cancel_timer(Run),
    TRef = erlang:send_after(Ms, self(), {play_collect_timeout, self()}),
    exec_actions(Rest, Run1#run{timer_ref = TRef});
exec_actions([cancel_timer | Rest], Run) ->
    exec_actions(Rest, cancel_timer(Run)).

start_prompt(Kind, Source, Rest, #run{ep = Ep} = Run) ->
    case chappe_mrf_ep_native_sdp:normalize_source(Source) of
        {ok, Norm, Label} ->
            case
                chappe_mrf_ep_native:media(Ep, {start_play, Norm, #{}, Label})
            of
                {ok, Ref} ->
                    exec_actions(Rest, Run#run{
                        play_ref = Ref, play_kind = Kind
                    });
                {error, _} = Err ->
                    cleanup_timer(Run),
                    Err
            end;
        {error, _} = Err ->
            cleanup_timer(Run),
            Err
    end.

wait_loop(#run{ep = Ep, ep_mon = Mon, play_ref = PRef, play_kind = Kind} = Run) ->
    receive
        {native_ep, Ep, {dtmf, Digit}} ->
            step_fsm({dtmf, Digit}, Run);
        {native_ep, Ep, {play_done, PRef, eof}} when PRef =/= undefined ->
            Ev =
                case Kind of
                    invalid -> invalid_done;
                    prompt -> play_done
                end,
            step_fsm(Ev, Run#run{play_ref = undefined, play_kind = undefined});
        {native_ep, Ep, {play_done, _Other, _Reason}} ->
            wait_loop(Run);
        {native_ep, Ep, {stopped, current}} ->
            step_fsm(stopped, Run);
        {native_ep, Ep, {stopped, all}} ->
            step_fsm(flushed, Run);
        {native_ep, Ep, hangup} ->
            step_fsm(hangup, Run);
        {play_collect_timeout, Self} when Self =:= self() ->
            step_fsm(timeout, Run#run{timer_ref = undefined});
        {'DOWN', Mon, process, Ep, _} ->
            step_fsm(hangup, Run)
    after 600000 ->
        step_fsm(timeout, Run)
    end.

step_fsm(Ev, #run{fsm = Fsm} = Run) ->
    case event(Ev, Fsm) of
        {continue, Fsm1, Actions} ->
            exec_actions(Actions, Run#run{fsm = Fsm1});
        {done, Result} ->
            cleanup_timer(Run),
            Result
    end.

cancel_timer(#run{timer_ref = undefined} = Run) ->
    Run;
cancel_timer(#run{timer_ref = TRef} = Run) ->
    _ = erlang:cancel_timer(TRef),
    flush_timeout(),
    Run#run{timer_ref = undefined}.

cleanup_timer(Run) ->
    _ = cancel_timer(Run),
    ok.

flush_timeout() ->
    receive
        {play_collect_timeout, Self} when Self =:= self() -> flush_timeout()
    after 0 -> ok
    end.
