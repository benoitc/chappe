%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Pure-Erlang tone and cadence synthesizer for chappe_audio_ep.
%%
%% Generates 16-bit signed little-endian mono PCM frames at any sample rate
%% with continuous phase across 20 ms ticks. Built-in profiles cover common
%% European/French (ETSI ES 201 970 / ITU-T E.180), UK, and US tones, plus
%% custom single- or multi-frequency cadences and silence.
-module(chappe_audio_tone).

-export([profile/1, new/2, next/2]).
-export_type([spec/0, profile_name/0, tone_map/0, tone/0]).

-type profile_name() ::
    beep
    | fr_dial
    | fr_ringback
    | fr_busy
    | us_dial
    | us_ringback
    | us_busy
    | uk_busy.

-type tone_map() :: #{
    freqs := [number()],
    on_ms := non_neg_integer(),
    off_ms => non_neg_integer(),
    repeat => pos_integer() | infinity,
    level_db => number()
}.

-type spec() :: profile_name() | tone_map() | {silence, non_neg_integer()}.

-record(tone, {
    rate :: pos_integer(),
    freqs :: [float()],
    phases :: [float()],
    amp :: float(),
    on_samples :: non_neg_integer(),
    off_samples :: non_neg_integer(),
    phase :: on | off,
    rem_samples :: non_neg_integer(),
    repeats_left :: non_neg_integer() | infinity
}).

-opaque tone() :: #tone{}.

-define(TWO_PI, 6.283185307179586).

%% Built-in named tone profiles (ETSI/French, US, UK, beep).
-spec profile(profile_name()) -> {ok, tone_map()} | error.
profile(beep) -> {ok, mk_tone([1000], 250, 0, 1, -12.0)};
profile(fr_dial) -> {ok, mk_tone([440], 1000, 0, infinity, -13.0)};
profile(fr_ringback) -> {ok, mk_tone([440], 1500, 3500, infinity, -13.0)};
profile(fr_busy) -> {ok, mk_tone([440], 500, 500, infinity, -13.0)};
profile(us_dial) -> {ok, mk_tone([350, 440], 1000, 0, infinity, -13.0)};
profile(us_ringback) -> {ok, mk_tone([440, 480], 2000, 4000, infinity, -13.0)};
profile(us_busy) -> {ok, mk_tone([480, 620], 500, 500, infinity, -13.0)};
profile(uk_busy) -> {ok, mk_tone([400], 375, 375, infinity, -13.0)};
profile(_) -> error.

mk_tone(Freqs, OnMs, OffMs, Repeat, Db) ->
    #{
        freqs => Freqs,
        on_ms => OnMs,
        off_ms => OffMs,
        repeat => Repeat,
        level_db => Db
    }.

%% Create a stateful tone generator for Rate Hz.
-spec new(spec(), pos_integer()) -> {ok, tone()} | {error, bad_tone}.
new({silence, Ms}, Rate) when
    is_integer(Ms), Ms >= 0, is_integer(Rate), Rate > 0
->
    Samples = (Rate * Ms) div 1000,
    {ok, #tone{
        rate = Rate,
        freqs = [],
        phases = [],
        amp = 0.0,
        on_samples = 0,
        off_samples = Samples,
        phase = off,
        rem_samples = Samples,
        repeats_left = 1
    }};
new(Name, Rate) when is_atom(Name), is_integer(Rate), Rate > 0 ->
    case profile(Name) of
        {ok, Map} -> new(Map, Rate);
        error -> {error, bad_tone}
    end;
new(#{freqs := Freqs, on_ms := OnMs} = Spec, Rate) when
    is_list(Freqs), is_integer(OnMs), OnMs >= 0, is_integer(Rate), Rate > 0
->
    OffMs = maps:get(off_ms, Spec, 0),
    Repeat = maps:get(repeat, Spec, 1),
    LevelDb = maps:get(level_db, Spec, -13.0),
    case valid_spec(Freqs, OffMs, Repeat, LevelDb) of
        true ->
            OnS = (Rate * OnMs) div 1000,
            OffS = (Rate * OffMs) div 1000,
            Amp = amplitude(Freqs, LevelDb),
            {StartPhase, StartRem} =
                case OnS > 0 of
                    true -> {on, OnS};
                    false -> {off, OffS}
                end,
            {ok, #tone{
                rate = Rate,
                freqs = [float(F) || F <- Freqs],
                phases = [0.0 || _ <- Freqs],
                amp = Amp,
                on_samples = OnS,
                off_samples = OffS,
                phase = StartPhase,
                rem_samples = StartRem,
                repeats_left = Repeat
            }};
        false ->
            {error, bad_tone}
    end;
new(_, _) ->
    {error, bad_tone}.

valid_spec(Freqs, OffMs, Repeat, LevelDb) ->
    lists:all(fun(F) -> is_number(F) andalso F > 0 end, Freqs) andalso
        is_integer(OffMs) andalso OffMs >= 0 andalso
        (Repeat =:= infinity orelse (is_integer(Repeat) andalso Repeat > 0)) andalso
        is_number(LevelDb) andalso LevelDb =< 0.

amplitude([], _LevelDb) ->
    0.0;
amplitude(Freqs, LevelDb) ->
    32767.0 * math:pow(10.0, LevelDb / 20.0) / length(Freqs).

%% Produce the next Samples mono 16-bit LE samples, or done when finished.
%% If a finite tone ends mid-frame, the remainder of the frame is padded with
%% silence and the returned state reports done on the next call.
-spec next(pos_integer(), tone()) -> {ok, binary(), tone()} | done.
next(_Samples, #tone{repeats_left = 0}) ->
    done;
next(_Samples, #tone{on_samples = 0, off_samples = 0}) ->
    done;
next(Samples, #tone{rem_samples = 0} = Tone) ->
    next(Samples, advance_phase(Tone));
next(Samples, Tone) ->
    gen(Samples, Tone, <<>>).

gen(0, Tone, Acc) ->
    {ok, Acc, Tone};
gen(Need, #tone{repeats_left = 0} = Tone, Acc) ->
    Pad = chappe_audio_pcm:silence(Need),
    {ok, <<Acc/binary, Pad/binary>>, Tone};
gen(Need, #tone{rem_samples = 0} = Tone, Acc) ->
    gen(Need, advance_phase(Tone), Acc);
gen(Need, #tone{phase = off, rem_samples = Rem} = Tone, Acc) ->
    Take = min(Need, Rem),
    Pad = chappe_audio_pcm:silence(Take),
    Tone1 = Tone#tone{rem_samples = Rem - Take},
    gen(Need - Take, Tone1, <<Acc/binary, Pad/binary>>);
gen(Need, #tone{phase = on, rem_samples = Rem} = Tone, Acc) ->
    Take = min(Need, Rem),
    {Pcm, Phases1} = synth_samples(
        Take,
        Tone#tone.rate,
        Tone#tone.freqs,
        Tone#tone.phases,
        Tone#tone.amp,
        <<>>
    ),
    Tone1 = Tone#tone{phases = Phases1, rem_samples = Rem - Take},
    gen(Need - Take, Tone1, <<Acc/binary, Pcm/binary>>).

advance_phase(#tone{phase = on, off_samples = OffS} = T) when OffS > 0 ->
    T#tone{phase = off, rem_samples = OffS};
advance_phase(
    #tone{repeats_left = infinity, on_samples = OnS, off_samples = OffS} = T
) ->
    case OnS > 0 of
        true -> T#tone{phase = on, rem_samples = OnS};
        false -> T#tone{phase = off, rem_samples = OffS}
    end;
advance_phase(#tone{repeats_left = 1} = T) ->
    T#tone{repeats_left = 0};
advance_phase(
    #tone{repeats_left = R, on_samples = OnS, off_samples = OffS} = T
) ->
    case OnS > 0 of
        true -> T#tone{phase = on, rem_samples = OnS, repeats_left = R - 1};
        false -> T#tone{phase = off, rem_samples = OffS, repeats_left = R - 1}
    end.

synth_samples(0, _Rate, _Freqs, Phases, _Amp, Acc) ->
    {Acc, Phases};
synth_samples(N, Rate, Freqs, Phases, Amp, Acc) ->
    {Sum, Phases1} = step_sines(Freqs, Phases, Rate, 0.0, []),
    Sample = clamp16(round(Sum * Amp)),
    synth_samples(
        N - 1,
        Rate,
        Freqs,
        Phases1,
        Amp,
        <<Acc/binary, Sample:16/little-signed>>
    ).

step_sines([], [], _Rate, Sum, Acc) ->
    {Sum, lists:reverse(Acc)};
step_sines([F | Fs], [P | Ps], Rate, Sum, Acc) ->
    P1 = wrap_phase(P + ?TWO_PI * F / Rate),
    step_sines(Fs, Ps, Rate, Sum + math:sin(P), [P1 | Acc]).

wrap_phase(P) when P >= ?TWO_PI -> P - ?TWO_PI;
wrap_phase(P) -> P.

clamp16(V) when V > 32767 -> 32767;
clamp16(V) when V < -32768 -> -32768;
clamp16(V) -> V.
