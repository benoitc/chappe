%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Public API facade for chappe_dsp.
%%
%% Wraps libspandsp and libtiff in an isolated per-session C port process
%% (`priv/bin/chappe_dsp_port') so untrusted PSTN audio, modem, fax, and TIFF
%% handling stays outside the BEAM address space.
%%
%% Events are delivered to the owning process as `{Tag, WorkerPid, Event}'
%% where `Tag' defaults to `chappe_dsp':
%% `{fax_tone, cng | ced | preamble | calling, Meta}',
%% `{tone, ToneNameBin, Meta}', `{v18_text, Bin}',
%% `{t38_tx, Seq, Count, Ifp}', `{fax_phase_b, Info}',
%% `{fax_page, Stats}', `{fax_done, Result}'.
-module(chappe_dsp).

-export([
    available/0,
    port_path/0,
    tones/1,
    start_fax_detector/0,
    start_fax_detector/1,
    start_tone_detector/1,
    start_tone_detector/2,
    start_v18/0,
    start_v18/1,
    start_rxfax/2,
    start_txfax/2,
    rx_pcm/2,
    rx_pcm/3,
    tx_pcm/2,
    v18_send/2,
    t38_rx/3,
    t38_tick/2,
    info/1,
    stop/1
]).

-export_type([worker/0, rate/0, fax_tone/0, v18_mode/0]).

-define(DEFAULT_MAX_PENDING, 64).
-define(DEFAULT_MAX_MAILBOX, 512).
-define(DEFAULT_MAX_OWNER_QUEUE, 512).
-define(MAX_V18_TEXT_BYTES, 4096).
-define(MAX_PCM_BYTES, 65536).
-define(MAX_IFP_BYTES, 16384).

-type worker() :: pid().
-type rate() :: 8000 | 16000 | 48000.
-type fax_tone() :: cng | ced | ced_or_preamble | calling | any.
-type v18_mode() ::
    auto | baudot45 | baudot50 | dtmf | edt | bell103 | v23 | v21 | v18.

%% Whether the compiled `chappe_dsp_port' executable is available on disk.
-spec available() -> boolean().
available() ->
    case port_path() of
        {ok, _} -> true;
        {error, _} -> false
    end.

%% Absolute path to `priv/bin/chappe_dsp_port'.
-spec port_path() -> {ok, file:filename()} | {error, port_not_built}.
port_path() ->
    case code:priv_dir(chappe_dsp) of
        {error, _} ->
            {error, port_not_built};
        Priv ->
            Path = filename:join([Priv, "bin", "chappe_dsp_port"]),
            case filelib:is_regular(Path) of
                true -> {ok, Path};
                false -> {error, port_not_built}
            end
    end.

%% Built-in regional supervisory tone descriptor list (`fr | etsi | uk | us').
-spec tones(chappe_dsp_tones:profile_name()) -> [chappe_dsp_tones:tone_spec()].
tones(Profile) ->
    chappe_dsp_tones:profile(Profile).

%% Start a fax connect tone detector (default `tone => cng', `rate => 8000').
-spec start_fax_detector() -> {ok, worker()} | {error, term()}.
start_fax_detector() ->
    start_fax_detector(#{}).

-spec start_fax_detector(map()) -> {ok, worker()} | {error, term()}.
start_fax_detector(Opts) when is_map(Opts) ->
    Tone = maps:get(tone, Opts, cng),
    case {check_rate(Opts), chappe_dsp_proto:encode_init_fax_tone(Tone)} of
        {ok, {ok, Cmd}} ->
            start_worker(fax_tone, Cmd, Opts);
        {{error, _} = Err, _} ->
            Err;
        {_, {error, _} = Err} ->
            Err
    end;
start_fax_detector(_) ->
    {error, badarg}.

%% Start a supervisory call-progress tone detector from a profile name or list
%% of custom tone descriptors.
-spec start_tone_detector(
    chappe_dsp_tones:profile_name() | iodata() | [chappe_dsp_tones:tone_spec()]
) -> {ok, worker()} | {error, term()}.
start_tone_detector(ProfileOrSpecs) ->
    start_tone_detector(ProfileOrSpecs, #{}).

-spec start_tone_detector(
    chappe_dsp_tones:profile_name() | iodata() | [chappe_dsp_tones:tone_spec()],
    map()
) -> {ok, worker()} | {error, term()}.
start_tone_detector(ProfileOrSpecs, Opts) when is_map(Opts) ->
    case {check_rate(Opts), chappe_dsp_tones:resolve(ProfileOrSpecs)} of
        {ok, {ok, Specs}} ->
            Cmd = chappe_dsp_proto:encode_init_super_tone(Specs),
            start_worker(super_tone, Cmd, Opts);
        {{error, _} = Err, _} ->
            Err;
        {_, {error, _} = Err} ->
            Err
    end;
start_tone_detector(_, _) ->
    {error, badarg}.

%% Start an ITU-T V.18 textphone worker (`mode => auto | v23 | edt | v21 |
%% dtmf | baudot50 | baudot45 | bell103 | v18', `calling => boolean()').
-spec start_v18() -> {ok, worker()} | {error, term()}.
start_v18() ->
    start_v18(#{}).

-spec start_v18(map()) -> {ok, worker()} | {error, term()}.
start_v18(Opts) when is_map(Opts) ->
    Calling = maps:get(calling, Opts, false),
    Mode = maps:get(mode, Opts, auto),
    case {check_rate(Opts), chappe_dsp_proto:encode_init_v18(Calling, Mode)} of
        {ok, {ok, Cmd}} ->
            start_worker(v18, Cmd, Opts);
        {{error, _} = Err, _} ->
            Err;
        {_, {error, _} = Err} ->
            Err
    end;
start_v18(_) ->
    {error, badarg}.

%% Start a softfax receiver writing a TIFF file to `Path' (`transport => audio
%% | t38', default `audio').
-spec start_rxfax(iodata(), map()) -> {ok, worker()} | {error, term()}.
start_rxfax(Path, Opts) when is_map(Opts) ->
    start_fax(false, Path, Opts);
start_rxfax(_, _) ->
    {error, badarg}.

%% Start a softfax transmitter reading a TIFF file from `Path' (`transport =>
%% audio | t38', default `audio').
-spec start_txfax(iodata(), map()) -> {ok, worker()} | {error, term()}.
start_txfax(Path, Opts) when is_map(Opts) ->
    start_fax(true, Path, Opts);
start_txfax(_, _) ->
    {error, badarg}.

%% Feed signed 16-bit LE PCM samples at the worker's configured sample rate.
%% Real-time PCM frames are admission-checked against the worker's mailbox
%% bound and dropped with `{error, overloaded}' when saturated.
-spec rx_pcm(worker(), binary()) -> ok | {error, overloaded | gone | too_large}.
rx_pcm(Worker, Pcm) when
    is_pid(Worker), is_binary(Pcm), byte_size(Pcm) =< ?MAX_PCM_BYTES
->
    admit_cast(Worker, {rx_pcm, Pcm});
rx_pcm(Worker, Pcm) when is_pid(Worker), is_binary(Pcm) ->
    {error, too_large}.

%% Feed signed 16-bit LE PCM samples at an explicit sample rate (8/16/48 kHz).
-spec rx_pcm(worker(), binary(), rate()) ->
    ok | {error, overloaded | gone | too_large}.
rx_pcm(Worker, Pcm, Rate) when
    is_pid(Worker),
    is_binary(Pcm),
    byte_size(Pcm) =< ?MAX_PCM_BYTES,
    Rate =:= 8000;
    is_pid(Worker),
    is_binary(Pcm),
    byte_size(Pcm) =< ?MAX_PCM_BYTES,
    Rate =:= 16000;
    is_pid(Worker),
    is_binary(Pcm),
    byte_size(Pcm) =< ?MAX_PCM_BYTES,
    Rate =:= 48000
->
    admit_cast(Worker, {rx_pcm, Pcm, Rate});
rx_pcm(Worker, Pcm, Rate) when
    is_pid(Worker), is_binary(Pcm), Rate =:= 8000;
    is_pid(Worker), is_binary(Pcm), Rate =:= 16000;
    is_pid(Worker), is_binary(Pcm), Rate =:= 48000
->
    {error, too_large}.

%% Generate `Samples' of 8 kHz signed 16-bit LE PCM from V.18 or audio fax.
-spec tx_pcm(worker(), pos_integer()) -> {ok, binary()} | {error, term()}.
tx_pcm(Worker, Samples) when
    is_pid(Worker), is_integer(Samples), Samples > 0, Samples =< 4096
->
    call(Worker, {tx_pcm, Samples});
tx_pcm(_, _) ->
    {error, badarg}.

%% Queue UTF-8/ASCII text for transmission on a V.18 worker.
-spec v18_send(worker(), iodata()) -> ok | {error, term()}.
v18_send(Worker, Text) when is_pid(Worker) ->
    try iolist_size(Text) of
        N when N =< ?MAX_V18_TEXT_BYTES ->
            call(Worker, {v18_send, iolist_to_binary(Text)});
        _ ->
            {error, too_large}
    catch
        error:badarg -> {error, badarg}
    end;
v18_send(_, _) ->
    {error, badarg}.

%% Feed a received T.38 IFP packet with its 16-bit UDPTL sequence number.
-spec t38_rx(worker(), 0..65535, binary()) ->
    ok | {error, overloaded | gone | too_large}.
t38_rx(Worker, Seq, Ifp) when
    is_pid(Worker),
    is_integer(Seq),
    Seq >= 0,
    Seq =< 65535,
    is_binary(Ifp),
    byte_size(Ifp) =< ?MAX_IFP_BYTES
->
    admit_cast(Worker, {t38_rx, Seq, Ifp});
t38_rx(Worker, Seq, Ifp) when
    is_pid(Worker), is_integer(Seq), Seq >= 0, Seq =< 65535, is_binary(Ifp)
->
    {error, too_large}.

%% Advance a T.38 terminal timer by `Samples' (at 8 kHz, e.g. 160 = 20 ms).
-spec t38_tick(worker(), pos_integer()) -> ok | {error, overloaded | gone}.
t38_tick(Worker, Samples) when
    is_pid(Worker), is_integer(Samples), Samples > 0, Samples =< 4096
->
    admit_cast(Worker, {t38_tick, Samples}).

-spec info(worker()) -> map() | {error, term()}.
info(Worker) when is_pid(Worker) ->
    call(Worker, info).

-spec stop(worker()) -> ok.
stop(Worker) when is_pid(Worker) ->
    _ = call(Worker, stop),
    ok.

%% ---- helpers ----

start_fax(Calling, Path, Opts) ->
    Transport = maps:get(transport, Opts, audio),
    case {check_rate(Opts), valid_transport(Transport)} of
        {ok, ok} ->
            FaxOpts = Opts#{calling => Calling, path => Path},
            case chappe_dsp_proto:encode_init_fax(Transport, FaxOpts) of
                {ok, Cmd} ->
                    Kind =
                        case Transport of
                            audio -> fax_audio;
                            t38 -> fax_t38
                        end,
                    start_worker(Kind, Cmd, Opts);
                {error, _} = Err ->
                    Err
            end;
        {{error, _} = Err, _} ->
            Err;
        {_, {error, _} = Err} ->
            Err
    end.

start_worker(Kind, InitCmd, Opts) ->
    case check_limits(Opts) of
        {ok, MaxPending, MaxMailbox, MaxOwnerQ} ->
            Owner = maps:get(owner, Opts, self()),
            Args = #{
                owner => Owner,
                kind => Kind,
                init_cmd => InitCmd,
                rate => maps:get(rate, Opts, 8000),
                tag => maps:get(tag, Opts, chappe_dsp),
                max_pending => MaxPending,
                max_mailbox => MaxMailbox,
                max_owner_queue => MaxOwnerQ
            },
            chappe_dsp_worker_sup:start_worker(Args);
        {error, _} = Err ->
            Err
    end.

check_limits(Opts) ->
    DefPending = application:get_env(
        chappe_dsp, max_pending, ?DEFAULT_MAX_PENDING
    ),
    DefMailbox = application:get_env(
        chappe_dsp, max_mailbox, ?DEFAULT_MAX_MAILBOX
    ),
    DefOwnerQ = application:get_env(
        chappe_dsp, max_owner_queue, ?DEFAULT_MAX_OWNER_QUEUE
    ),
    MaxPending = maps:get(max_pending, Opts, DefPending),
    MaxMailbox = maps:get(max_mailbox, Opts, DefMailbox),
    MaxOwnerQ = maps:get(max_owner_queue, Opts, DefOwnerQ),
    case
        {
            valid_pos(MaxPending),
            valid_pos(MaxMailbox),
            valid_pos(MaxOwnerQ)
        }
    of
        {true, true, true} -> {ok, MaxPending, MaxMailbox, MaxOwnerQ};
        {false, _, _} -> {error, {bad_option, max_pending}};
        {_, false, _} -> {error, {bad_option, max_mailbox}};
        {_, _, false} -> {error, {bad_option, max_owner_queue}}
    end.

valid_pos(N) -> is_integer(N) andalso N > 0.

admit_cast(Worker, Msg) when node(Worker) =:= node() ->
    Max = worker_max_mailbox(Worker),
    case erlang:process_info(Worker, message_queue_len) of
        {message_queue_len, QLen} when QLen < Max ->
            gen_server:cast(Worker, Msg);
        {message_queue_len, _} ->
            {error, overloaded};
        undefined ->
            {error, gone}
    end;
admit_cast(Worker, Msg) ->
    gen_server:cast(Worker, Msg).

worker_max_mailbox(Worker) ->
    try ets:lookup_element(chappe_dsp_limits, Worker, 2) of
        Max -> Max
    catch
        error:badarg ->
            application:get_env(chappe_dsp, max_mailbox, ?DEFAULT_MAX_MAILBOX)
    end.

check_rate(#{rate := R}) when R =:= 8000; R =:= 16000; R =:= 48000 ->
    ok;
check_rate(#{rate := _}) ->
    {error, {bad_option, rate}};
check_rate(_) ->
    ok.

valid_transport(audio) -> ok;
valid_transport(t38) -> ok;
valid_transport(_) -> {error, {bad_option, transport}}.

call(Worker, Req) ->
    try
        gen_server:call(Worker, Req, 10000)
    catch
        exit:_ -> {error, gone}
    end.
