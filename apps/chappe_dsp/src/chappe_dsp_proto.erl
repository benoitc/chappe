%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Binary framing protocol for chappe_dsp_port and PCM decimation to 8 kHz.
-module(chappe_dsp_proto).

-export([
    encode_init_fax_tone/1,
    encode_init_super_tone/1,
    encode_init_v18/2,
    encode_init_fax/2,
    encode_rx_pcm/1,
    encode_tx_pcm/1,
    encode_v18_put/1,
    encode_t38_rx/2,
    encode_t38_tick/1,
    encode_stop/0,
    decode_event/1,
    to_8k/2
]).

-define(CMD_INIT_FAX_TONE, 1).
-define(CMD_INIT_SUPER_TONE, 2).
-define(CMD_INIT_V18, 3).
-define(CMD_INIT_FAX_AUDIO, 4).
-define(CMD_INIT_FAX_T38, 5).
-define(CMD_RX_PCM, 10).
-define(CMD_TX_PCM, 11).
-define(CMD_V18_PUT, 12).
-define(CMD_T38_RX, 13).
-define(CMD_T38_TICK, 14).
-define(CMD_STOP, 15).

-define(EVT_OK, 100).
-define(EVT_ERR, 101).
-define(EVT_TONE, 102).
-define(EVT_V18_TEXT, 103).
-define(EVT_TX_PCM, 104).
-define(EVT_T38_TX, 105).
-define(EVT_FAX_PHASE_B, 106).
-define(EVT_FAX_PAGE, 107).
-define(EVT_FAX_DONE, 108).

-spec encode_init_fax_tone(atom()) -> {ok, binary()} | {error, term()}.
encode_init_fax_tone(cng) -> {ok, <<?CMD_INIT_FAX_TONE, 1>>};
encode_init_fax_tone(ced) -> {ok, <<?CMD_INIT_FAX_TONE, 2>>};
encode_init_fax_tone(ced_or_preamble) -> {ok, <<?CMD_INIT_FAX_TONE, 3>>};
encode_init_fax_tone(calling) -> {ok, <<?CMD_INIT_FAX_TONE, 4>>};
encode_init_fax_tone(any) -> {ok, <<?CMD_INIT_FAX_TONE, 5>>};
encode_init_fax_tone(_) -> {error, bad_fax_tone}.

-spec encode_init_super_tone([chappe_dsp_tones:tone_spec()]) -> binary().
encode_init_super_tone(Specs) ->
    N = length(Specs),
    Body = iolist_to_binary([encode_tone_spec(S) || S <- Specs]),
    <<?CMD_INIT_SUPER_TONE, N:8, Body/binary>>.

encode_tone_spec(#{name := Name, elements := Elems}) ->
    NLen = byte_size(Name),
    EN = length(Elems),
    EBin = iolist_to_binary([
        <<F1:16/signed-big, F2:16/signed-big, Min:16/big, Max:16/big>>
     || {F1, F2, Min, Max} <- Elems
    ]),
    <<NLen:8, Name/binary, EN:8, EBin/binary>>.

-spec encode_init_v18(boolean(), atom()) -> {ok, binary()} | {error, term()}.
encode_init_v18(Calling, Mode) when is_boolean(Calling) ->
    C = bool_byte(Calling),
    case v18_mode_code(Mode) of
        {ok, Code} -> {ok, <<?CMD_INIT_V18, C:8, Code:8>>};
        error -> {error, {bad_v18_mode, Mode}}
    end;
encode_init_v18(_, _) ->
    {error, badarg}.

v18_mode_code(auto) -> {ok, 0};
v18_mode_code(baudot45) -> {ok, 1};
v18_mode_code(baudot50) -> {ok, 2};
v18_mode_code(dtmf) -> {ok, 3};
v18_mode_code(edt) -> {ok, 4};
v18_mode_code(bell103) -> {ok, 5};
v18_mode_code(v23) -> {ok, 6};
v18_mode_code(v21) -> {ok, 7};
v18_mode_code(v18) -> {ok, 8};
v18_mode_code(_) -> error.

-spec encode_init_fax(audio | t38, map()) -> {ok, binary()} | {error, term()}.
encode_init_fax(Transport, Opts) ->
    Cmd =
        case Transport of
            audio -> ?CMD_INIT_FAX_AUDIO;
            t38 -> ?CMD_INIT_FAX_T38
        end,
    Calling = bool_byte(maps:get(calling, Opts, false)),
    Ecm = bool_byte(maps:get(ecm, Opts, true)),
    MaxRate = maps:get(max_rate, Opts, 14400),
    Ident = trunc_bin(maps:get(ident, Opts, <<>>), 20),
    Header = trunc_bin(maps:get(header, Opts, <<>>), 50),
    Path = iolist_to_binary(maps:get(path, Opts, <<>>)),
    case byte_size(Path) of
        0 ->
            {error, empty_path};
        PLen when PLen >= 1024 ->
            {error, path_too_long};
        PLen ->
            ILen = byte_size(Ident),
            HLen = byte_size(Header),
            Bin =
                <<Cmd:8, Calling:8, Ecm:8, MaxRate:16/big, ILen:8, Ident/binary,
                    HLen:8, Header/binary, PLen:16/big, Path/binary>>,
            {ok, Bin}
    end.

-spec encode_rx_pcm(binary()) -> binary().
encode_rx_pcm(Pcm) ->
    <<?CMD_RX_PCM, Pcm/binary>>.

-spec encode_tx_pcm(pos_integer()) -> binary().
encode_tx_pcm(Samples) ->
    <<?CMD_TX_PCM, Samples:16/big>>.

-spec encode_v18_put(binary()) -> binary().
encode_v18_put(Text) ->
    <<?CMD_V18_PUT, Text/binary>>.

-spec encode_t38_rx(0..65535, binary()) -> binary().
encode_t38_rx(Seq, Ifp) ->
    <<?CMD_T38_RX, Seq:16/big, Ifp/binary>>.

-spec encode_t38_tick(pos_integer()) -> binary().
encode_t38_tick(Samples) ->
    <<?CMD_T38_TICK, Samples:16/big>>.

-spec encode_stop() -> binary().
encode_stop() ->
    <<?CMD_STOP>>.

-spec decode_event(binary()) -> term().
decode_event(<<?EVT_OK>>) ->
    ok;
decode_event(<<?EVT_ERR, Msg/binary>>) ->
    {error, Msg};
decode_event(
    <<?EVT_TONE, NLen:8, Name:NLen/binary, Level:16/signed-big,
        Delay:16/signed-big>>
) ->
    {tone, Name, #{level => Level, delay => Delay}};
decode_event(<<?EVT_V18_TEXT, Text/binary>>) ->
    {v18_text, Text};
decode_event(<<?EVT_TX_PCM, Pcm/binary>>) ->
    {tx_pcm, Pcm};
decode_event(<<?EVT_T38_TX, Seq:16/big, Count:8, Ifp/binary>>) ->
    {t38_tx, Seq, Count, Ifp};
decode_event(<<?EVT_FAX_PHASE_B, ILen:8, Ident:ILen/binary>>) ->
    {fax_phase_b, #{remote_ident => Ident}};
decode_event(
    <<?EVT_FAX_PAGE, PTx:16/big, PRx:16/big, Rate:32/big, Ecm:8,
        BadRows:32/big>>
) ->
    {fax_page, #{
        pages_tx => PTx,
        pages_rx => PRx,
        bit_rate => Rate,
        ecm => Ecm =/= 0,
        bad_rows => BadRows
    }};
decode_event(
    <<?EVT_FAX_DONE, Code:16/signed-big, PTx:16/big, PRx:16/big, Rate:32/big,
        Ecm:8, ILen:8, Ident:ILen/binary, MLen:8, Msg:MLen/binary>>
) ->
    {fax_done, #{
        status =>
            case Code of
                0 -> ok;
                _ -> error
            end,
        code => Code,
        result => Msg,
        pages_tx => PTx,
        pages_rx => PRx,
        bit_rate => Rate,
        ecm => Ecm =/= 0,
        remote_ident => Ident
    }};
decode_event(Other) ->
    {unknown, Other}.

%% Downsample 16 kHz or 48 kHz signed 16-bit LE PCM to 8 kHz for SpanDSP.
-spec to_8k(8000 | 16000 | 48000, binary()) -> binary().
to_8k(8000, Pcm) ->
    Pcm;
to_8k(16000, Pcm) ->
    <<
        <<((S1 + S2) div 2):16/signed-little>>
     || <<S1:16/signed-little, S2:16/signed-little>> <= Pcm
    >>;
to_8k(48000, Pcm) ->
    <<
        <<((S1 + S2 + S3 + S4 + S5 + S6) div 6):16/signed-little>>
     || <<S1:16/signed-little, S2:16/signed-little, S3:16/signed-little,
            S4:16/signed-little, S5:16/signed-little,
            S6:16/signed-little>> <=
            Pcm
    >>.

bool_byte(true) -> 1;
bool_byte(false) -> 0.

trunc_bin(Data, Max) ->
    Bin = iolist_to_binary(Data),
    case byte_size(Bin) > Max of
        true -> binary:part(Bin, 0, Max);
        false -> Bin
    end.
