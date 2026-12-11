%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Pure playback queue, streaming PCM buffer, and store recording state
%% for chappe_audio_ep.
-module(chappe_audio_ep_media).

-export([
    new/1,
    play_start/4,
    stream_start/3,
    stream_push/3,
    stream_end/2,
    play_stop/2,
    play_barge_in/1,
    play_active/1,
    play_next/1,
    rec_start/3,
    rec_tick/3,
    rec_stop/2,
    rec_active/1
]).

-export_type([media/0, source/0, play_opts/0, rec_opts/0]).

-define(TICK_MS, 20).
-define(MAX_STREAM_BYTES, 4194304).

-type source() ::
    binary()
    | {file, file:filename_all()}
    | {wav, binary()}
    | {pcm, pos_integer(), binary()}
    | {tone, chappe_audio_tone:spec()}
    | {silence, non_neg_integer()}
    | [source()].

-type play_opts() :: #{
    barge_in => boolean(),
    loop => boolean()
}.

-type rec_opts() :: #{
    call_ref => binary(),
    channels => mono | stereo,
    max_ms => pos_integer() | infinity,
    silence_db => number() | undefined,
    silence_ms => pos_integer(),
    wait_for_speech => boolean(),
    initial_silence_ms => pos_integer() | infinity,
    source => atom() | binary(),
    parties => [binary() | map()]
}.

-type item() ::
    {pcm, binary()}
    | {tone, chappe_audio_tone:tone()}
    | {stream, pos_integer(), binary(), boolean()}.

-record(play, {
    ref :: reference(),
    barge_in = false :: boolean(),
    loop = false :: boolean(),
    orig_items = [] :: [item()],
    items = [] :: [item()]
}).

-record(rec, {
    ref :: reference(),
    handle :: chappe_audio_store:rec(),
    channels :: mono | stereo,
    elapsed_ms = 0 :: non_neg_integer(),
    max_ms :: pos_integer() | infinity,
    silence_db :: float() | undefined,
    silence_ms :: pos_integer(),
    silent_ms = 0 :: non_neg_integer(),
    wait_for_speech :: boolean(),
    heard_speech = false :: boolean(),
    initial_silence_ms :: pos_integer() | infinity
}).

-record(media, {
    rate :: pos_integer(),
    frame_bytes :: pos_integer(),
    play = undefined :: #play{} | undefined,
    rec = undefined :: #rec{} | undefined
}).

-opaque media() :: #media{}.

-spec new(pos_integer()) -> media().
new(Rate) when is_integer(Rate), Rate > 0 ->
    #media{rate = Rate, frame_bytes = (Rate div 50) * 2}.

%% ---- playback ----

-spec play_active(media()) -> boolean().
play_active(#media{play = undefined}) -> false;
play_active(#media{}) -> true.

%% Start playing a source (file, wav binary, pcm, tone, silence, or playlist).
%% Returns {ok, Ref, ReplacedEvent | none, Media1} or {error, Reason}.
-spec play_start(reference(), source(), play_opts(), media()) ->
    {ok, {play_done, reference(), replaced} | none, media()} | {error, term()}.
play_start(Ref, Source, Opts, #media{rate = Rate} = M) when is_map(Opts) ->
    BargeIn = maps:get(barge_in, Opts, false),
    Loop = maps:get(loop, Opts, false),
    case prepare_items(Source, Rate) of
        {ok, Items} ->
            Replaced = replaced_event(M#media.play),
            Play = #play{
                ref = Ref,
                barge_in = BargeIn,
                loop = Loop,
                orig_items = Items,
                items = Items
            },
            {ok, Replaced, M#media{play = Play}};
        {error, _} = Err ->
            Err
    end;
play_start(_, _, _, _) ->
    {error, badarg}.

%% Start a streaming PCM playback queue (for incremental TTS audio).
-spec stream_start(reference(), map(), media()) ->
    {ok, {play_done, reference(), replaced} | none, media()} | {error, term()}.
stream_start(Ref, Opts, #media{rate = EpRate} = M) when is_map(Opts) ->
    SrcRate = maps:get(rate, Opts, EpRate),
    BargeIn = maps:get(barge_in, Opts, false),
    case is_integer(SrcRate) andalso SrcRate > 0 andalso is_boolean(BargeIn) of
        true ->
            Replaced = replaced_event(M#media.play),
            Play = #play{
                ref = Ref,
                barge_in = BargeIn,
                items = [{stream, SrcRate, <<>>, false}]
            },
            {ok, Replaced, M#media{play = Play}};
        false ->
            {error, badarg}
    end;
stream_start(_, _, _) ->
    {error, badarg}.

%% Push a chunk of 16-bit LE mono PCM onto an active stream playback.
-spec stream_push(reference(), binary(), media()) ->
    {ok, media()} | {error, not_playing | wrong_ref | buffer_full | badarg}.
stream_push(
    Ref,
    Chunk,
    #media{
        rate = EpRate,
        play = #play{ref = Ref, items = [{stream, SrcRate, Buf, false}]} = P
    } = M
) when is_binary(Chunk), byte_size(Chunk) rem 2 =:= 0 ->
    Resampled = chappe_audio_pcm:resample(SrcRate, EpRate, Chunk),
    case byte_size(Buf) + byte_size(Resampled) > ?MAX_STREAM_BYTES of
        true ->
            {error, buffer_full};
        false ->
            Item1 = {stream, SrcRate, <<Buf/binary, Resampled/binary>>, false},
            {ok, M#media{play = P#play{items = [Item1]}}}
    end;
stream_push(_Ref, Chunk, _M) when
    not is_binary(Chunk); byte_size(Chunk) rem 2 =/= 0
->
    {error, badarg};
stream_push(_Ref, _Chunk, #media{play = undefined}) ->
    {error, not_playing};
stream_push(_Ref, _Chunk, _M) ->
    {error, wrong_ref}.

%% Mark an active stream playback as ended so it completes once drained.
-spec stream_end(reference(), media()) ->
    {ok, media()} | {error, not_playing | wrong_ref}.
stream_end(
    Ref,
    #media{play = #play{ref = Ref, items = [{stream, SrcRate, Buf, _}]} = P} = M
) ->
    {ok, M#media{play = P#play{items = [{stream, SrcRate, Buf, true}]}}};
stream_end(_Ref, #media{play = undefined}) ->
    {error, not_playing};
stream_end(_Ref, _M) ->
    {error, wrong_ref}.

%% Stop any active playback with Reason.
-spec play_stop(atom(), media()) ->
    {{play_done, reference(), atom()} | none, media()}.
play_stop(_Reason, #media{play = undefined} = M) ->
    {none, M};
play_stop(Reason, #media{play = #play{ref = Ref}} = M) ->
    {{play_done, Ref, Reason}, M#media{play = undefined}}.

%% Cancel playback if barge_in is enabled on the current item.
-spec play_barge_in(media()) ->
    {{play_done, reference(), barge_in} | none, media()}.
play_barge_in(#media{play = #play{barge_in = true}} = M) ->
    play_stop(barge_in, M);
play_barge_in(M) ->
    {none, M}.

%% Pull the next 20 ms mono L16 LE frame from active playback.
-spec play_next(media()) ->
    idle
    | {frame, binary(), media()}
    | {frame_done, binary(), {play_done, reference(), eof}, media()}
    | {done, {play_done, reference(), eof}, media()}.
play_next(#media{play = undefined}) ->
    idle;
play_next(#media{frame_bytes = FB, play = P} = M) ->
    step_play(FB, P, M).

step_play(_FB, #play{items = [], loop = true, orig_items = Orig} = P, M) when
    Orig =/= []
->
    step_play(M#media.frame_bytes, P#play{items = Orig}, M);
step_play(_FB, #play{ref = Ref, items = []}, M) ->
    {done, {play_done, Ref, eof}, M#media{play = undefined}};
step_play(FB, #play{items = [{pcm, <<>>} | Rest]} = P, M) ->
    step_play(FB, P#play{items = Rest}, M);
step_play(FB, #play{items = [{pcm, Bin} | Rest]} = P, M) when
    byte_size(Bin) >= FB
->
    <<Frame:FB/binary, Tail/binary>> = Bin,
    Items1 =
        case Tail of
            <<>> -> Rest;
            _ -> [{pcm, Tail} | Rest]
        end,
    finish_or_continue(Frame, P#play{items = Items1}, M);
step_play(FB, #play{items = [{pcm, Bin} | Rest]} = P, M) ->
    Pad = chappe_audio_pcm:silence((FB - byte_size(Bin)) div 2),
    Frame = <<Bin/binary, Pad/binary>>,
    finish_or_continue(Frame, P#play{items = Rest}, M);
step_play(FB, #play{items = [{tone, Tone} | Rest]} = P, M) ->
    case chappe_audio_tone:next(FB div 2, Tone) of
        done ->
            step_play(FB, P#play{items = Rest}, M);
        {ok, Frame, Tone1} ->
            {frame, Frame, M#media{
                play = P#play{items = [{tone, Tone1} | Rest]}
            }}
    end;
step_play(FB, #play{items = [{stream, _SrcRate, <<>>, true} | Rest]} = P, M) ->
    step_play(FB, P#play{items = Rest}, M);
step_play(FB, #play{items = [{stream, SrcRate, Buf, Eof}]} = P, M) when
    byte_size(Buf) >= FB
->
    <<Frame:FB/binary, Tail/binary>> = Buf,
    case {Tail, Eof} of
        {<<>>, true} ->
            stream_done(Frame, P, M);
        _ ->
            {frame, Frame, M#media{
                play = P#play{items = [{stream, SrcRate, Tail, Eof}]}
            }}
    end;
step_play(FB, #play{items = [{stream, _SrcRate, Buf, true}]} = P, M) ->
    Pad = chappe_audio_pcm:silence((FB - byte_size(Buf)) div 2),
    stream_done(<<Buf/binary, Pad/binary>>, P, M);
step_play(FB, #play{items = [{stream, _SrcRate, _Buf, false}]}, M) ->
    %% Underrun while TTS is still streaming: send silence, stay active.
    {frame, chappe_audio_pcm:silence(FB div 2), M}.

stream_done(Frame, #play{ref = Ref}, M) ->
    {frame_done, Frame, {play_done, Ref, eof}, M#media{play = undefined}}.

finish_or_continue(Frame, #play{items = [], loop = false, ref = Ref}, M) ->
    {frame_done, Frame, {play_done, Ref, eof}, M#media{play = undefined}};
finish_or_continue(Frame, P, M) ->
    {frame, Frame, M#media{play = P}}.

replaced_event(undefined) -> none;
replaced_event(#play{ref = OldRef}) -> {play_done, OldRef, replaced}.

prepare_items(List, Rate) when is_list(List) ->
    prepare_list(List, Rate, []);
prepare_items(One, Rate) ->
    case prepare_one(One, Rate) of
        {ok, Item} -> {ok, [Item]};
        {error, _} = Err -> Err
    end.

prepare_list([], _Rate, Acc) ->
    {ok, lists:reverse(Acc)};
prepare_list([H | T], Rate, Acc) ->
    case prepare_one(H, Rate) of
        {ok, Item} -> prepare_list(T, Rate, [Item | Acc]);
        {error, _} = Err -> Err
    end.

prepare_one(Path, Rate) when is_binary(Path) ->
    prepare_one({file, Path}, Rate);
prepare_one({file, Path}, Rate) ->
    case file:read_file(Path) of
        {ok, Bin} -> prepare_one({wav, Bin}, Rate);
        {error, Reason} -> {error, {file, Reason}}
    end;
prepare_one({wav, Bin}, Rate) when is_binary(Bin) ->
    case chappe_audio_wav:info(Bin) of
        {ok, #{
            encoding := pcm,
            bits := 16,
            channels := Ch,
            rate := SrcRate,
            data_bytes := DataBytes,
            data_offset := Offset
        }} when Offset =< byte_size(Bin) ->
            Avail = min(DataBytes, byte_size(Bin) - Offset),
            Even = Avail - (Avail rem (Ch * 2)),
            Raw = binary:part(Bin, Offset, Even),
            Mono = chappe_audio_pcm:to_mono(Ch, Raw),
            {ok, {pcm, chappe_audio_pcm:resample(SrcRate, Rate, Mono)}};
        {ok, _} ->
            {error, unsupported_wav};
        error ->
            {error, bad_wav}
    end;
prepare_one({pcm, SrcRate, Bin}, Rate) when
    is_integer(SrcRate), SrcRate > 0, is_binary(Bin), byte_size(Bin) rem 2 =:= 0
->
    {ok, {pcm, chappe_audio_pcm:resample(SrcRate, Rate, Bin)}};
prepare_one({tone, Spec}, Rate) ->
    case chappe_audio_tone:new(Spec, Rate) of
        {ok, Tone} -> {ok, {tone, Tone}};
        {error, _} = Err -> Err
    end;
prepare_one({silence, Ms}, Rate) ->
    case chappe_audio_tone:new({silence, Ms}, Rate) of
        {ok, Tone} -> {ok, {tone, Tone}};
        {error, _} = Err -> Err
    end;
prepare_one(_, _) ->
    {error, bad_source}.

%% ---- recording ----

-spec rec_active(media()) -> boolean().
rec_active(#media{rec = undefined}) -> false;
rec_active(#media{}) -> true.

-spec rec_start(reference(), rec_opts(), media()) ->
    {ok, media()} | {error, term()}.
rec_start(_Ref, _Opts, #media{rec = #rec{}}) ->
    {error, already_recording};
rec_start(Ref, Opts, #media{rate = Rate} = M) when is_map(Opts) ->
    Channels = maps:get(channels, Opts, mono),
    MaxMs = maps:get(max_ms, Opts, infinity),
    SilDb = maps:get(silence_db, Opts, undefined),
    SilMs = maps:get(silence_ms, Opts, 2000),
    WaitSpeech = maps:get(wait_for_speech, Opts, true),
    InitSilMs = maps:get(initial_silence_ms, Opts, infinity),
    case valid_rec_opts(Channels, MaxMs, SilDb, SilMs, WaitSpeech, InitSilMs) of
        true ->
            ChCount = channel_count(Channels),
            CallRef = maps:get(call_ref, Opts, random_ref()),
            Meta = #{
                call_ref => CallRef,
                source => maps:get(source, Opts, endpoint),
                parties => maps:get(parties, Opts, []),
                format => #{rate => Rate, channels => ChCount}
            },
            case chappe_audio_store:open(Meta, #{owner => self()}) of
                {ok, Handle} ->
                    Rec = #rec{
                        ref = Ref,
                        handle = Handle,
                        channels = Channels,
                        max_ms = MaxMs,
                        silence_db = maybe_float(SilDb),
                        silence_ms = SilMs,
                        wait_for_speech = WaitSpeech,
                        initial_silence_ms = InitSilMs
                    },
                    {ok, M#media{rec = Rec}};
                {error, _} = Err ->
                    Err
            end;
        false ->
            {error, badarg}
    end;
rec_start(_, _, _) ->
    {error, badarg}.

valid_rec_opts(Ch, MaxMs, SilDb, SilMs, WaitSpeech, InitSilMs) ->
    (Ch =:= mono orelse Ch =:= stereo) andalso
        pos_or_inf(MaxMs) andalso
        (SilDb =:= undefined orelse is_number(SilDb)) andalso
        is_integer(SilMs) andalso SilMs > 0 andalso
        is_boolean(WaitSpeech) andalso
        pos_or_inf(InitSilMs).

pos_or_inf(infinity) -> true;
pos_or_inf(N) -> is_integer(N) andalso N > 0.

channel_count(mono) -> 1;
channel_count(stereo) -> 2.

maybe_float(undefined) -> undefined;
maybe_float(N) -> float(N).

random_ref() ->
    binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).

%% Feed one 20 ms tick of caller RX PCM and endpoint TX PCM to the active
%% recording. Returns {ok, Media1} or {done, Event, Media1}.
-spec rec_tick(binary(), binary(), media()) ->
    {ok, media()} | {done, {record_done, reference(), map()}, media()}.
rec_tick(_RxPcm, _TxPcm, #media{rec = undefined} = M) ->
    {ok, M};
rec_tick(RxPcm, TxPcm, #media{rec = R} = M) ->
    Pcm =
        case R#rec.channels of
            mono -> RxPcm;
            stereo -> chappe_audio_pcm:stereo_interleave(RxPcm, TxPcm)
        end,
    _ = chappe_audio_store:write(R#rec.handle, Pcm),
    Elapsed = R#rec.elapsed_ms + ?TICK_MS,
    R1 = update_silence(RxPcm, R#rec{elapsed_ms = Elapsed}),
    case stop_reason(R1) of
        none ->
            {ok, M#media{rec = R1}};
        Reason ->
            {Res, M1} = close_rec(Reason, M#media{rec = R1}),
            {done, {record_done, R1#rec.ref, Res}, M1}
    end.

update_silence(_RxPcm, #rec{silence_db = undefined} = R) ->
    R;
update_silence(RxPcm, #rec{silence_db = Thr} = R) ->
    [Lvl] = chappe_audio_pcm:levels(RxPcm, 1),
    case Lvl =:= '-inf' orelse Lvl < Thr of
        true ->
            R#rec{silent_ms = R#rec.silent_ms + ?TICK_MS};
        false ->
            R#rec{heard_speech = true, silent_ms = 0}
    end.

stop_reason(#rec{elapsed_ms = E, max_ms = Max}) when
    Max =/= infinity, E >= Max
->
    max_ms;
stop_reason(#rec{
    silence_db = Thr,
    heard_speech = true,
    silent_ms = Sil,
    silence_ms = Lim
}) when Thr =/= undefined, Sil >= Lim ->
    silence;
stop_reason(#rec{
    silence_db = Thr,
    wait_for_speech = false,
    silent_ms = Sil,
    silence_ms = Lim
}) when Thr =/= undefined, Sil >= Lim ->
    silence;
stop_reason(#rec{
    silence_db = Thr,
    heard_speech = false,
    elapsed_ms = E,
    initial_silence_ms = InitLim
}) when Thr =/= undefined, InitLim =/= infinity, E >= InitLim ->
    silence;
stop_reason(_) ->
    none.

%% Stop an active recording and close its chappe_audio_store writer.
-spec rec_stop(atom(), media()) ->
    {{ok, map()} | {error, not_recording}, media()}.
rec_stop(_Reason, #media{rec = undefined} = M) ->
    {{error, not_recording}, M};
rec_stop(Reason, M) ->
    {Res, M1} = close_rec(Reason, M),
    {{ok, Res}, M1}.

close_rec(Reason, #media{rec = #rec{handle = H, elapsed_ms = Elapsed}} = M) ->
    Id =
        case chappe_audio_store:close(H, #{duration_ms => Elapsed}) of
            {ok, RecId} -> RecId;
            {error, _} -> undefined
        end,
    Res = #{id => Id, reason => Reason, duration_ms => Elapsed},
    {Res, M#media{rec = undefined}}.
