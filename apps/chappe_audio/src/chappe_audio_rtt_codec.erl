%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Pure-Erlang RFC 4103 Real-Time Text (T.140 over RTP) and RFC 2198
%% redundancy (RED) packetization, UTF-8 pacing, and loss-recovery engine.
%%
%% Supports the European Accessibility Act (EAA), NG112, and France 114 RTT
%% profile: `t140/1000' UTF-8 text blocks with `red/1000' two-generation
%% forward redundancy (`R=2`), 1000 Hz RTP timestamps, RFC 4103 5.2 trailing
%% idle redundancy flushes, and RFC 4103 6.3 `U+FFFD' missing-text markers on
%% unrecoverable loss.
-module(chappe_audio_rtt_codec).

-export([
    bom/0,
    backspace/0,
    newline/0,
    bell/0,
    missing_text/0,
    take_utf8_chars/2,
    strip_bom/1,
    encode_red/4,
    decode_red/1,
    pack_rtp/5,
    unpack_rtp/1,
    seq_diff/2,
    rx_new/1,
    rx_packet/2
]).

-export_type([red_entry/0, rx_state/0, rx_event/0]).

-type red_entry() :: {non_neg_integer(), binary()}.
-type rx_event() :: {text, binary()} | {loss, pos_integer()}.
-type rx_state() :: #{
    t140_pt := 0..127,
    red_pt := 0..127 | undefined,
    raw := boolean(),
    last_seq := 0..65535 | undefined,
    ssrc := non_neg_integer() | undefined
}.

%% RFC 4103 / ITU-T T.140 control codepoints (UTF-8)
-define(BOM, <<16#EF, 16#BB, 16#BF>>).
-define(BS, <<16#08>>).
-define(NEWLINE, <<16#E2, 16#80, 16#A8>>).
-define(BELL, <<16#07>>).
-define(MISSING, <<16#EF, 16#BF, 16#BD>>).
%% RFC 2198 header limits: 14-bit timestamp offset, 10-bit block length
-define(MAX_TS_OFFSET, 16383).
-define(MAX_RED_LEN, 1023).

-spec bom() -> binary().
bom() -> ?BOM.

-spec backspace() -> binary().
backspace() -> ?BS.

-spec newline() -> binary().
newline() -> ?NEWLINE.

-spec bell() -> binary().
bell() -> ?BELL.

-spec missing_text() -> binary().
missing_text() -> ?MISSING.

%% Take at most MaxChars complete UTF-8 codepoints from Bin without ever
%% splitting a multi-byte UTF-8 sequence.
-spec take_utf8_chars(binary(), non_neg_integer()) -> {binary(), binary()}.
take_utf8_chars(Bin, MaxChars) when MaxChars =< 0 ->
    {<<>>, Bin};
take_utf8_chars(Bin, MaxChars) ->
    take_utf8(Bin, MaxChars, 0, Bin).

take_utf8(<<>>, _Left, Bytes, Orig) ->
    split_at(Orig, Bytes);
take_utf8(_Rest, 0, Bytes, Orig) ->
    split_at(Orig, Bytes);
take_utf8(<<_/utf8, Rest/binary>> = Cur, Left, Bytes, Orig) ->
    Step = byte_size(Cur) - byte_size(Rest),
    take_utf8(Rest, Left - 1, Bytes + Step, Orig);
take_utf8(<<_, Rest/binary>>, Left, Bytes, Orig) ->
    %% Fallback for invalid byte so caller always makes progress
    take_utf8(Rest, Left - 1, Bytes + 1, Orig).

split_at(Bin, N) when N >= byte_size(Bin) -> {Bin, <<>>};
split_at(Bin, N) -> split_binary(Bin, N).

%% Remove UTF-8 BOM (U+FEFF) markers used as RFC 4103 keepalives/headers.
-spec strip_bom(binary()) -> binary().
strip_bom(Bin) ->
    binary:replace(Bin, ?BOM, <<>>, [global]).

%% Encode an RFC 2198 RED payload carrying redundant generations (History,
%% oldest first, each `{Ts, Block}') followed by Primary at TsNow.
%% Generations exceeding the 14-bit timestamp offset or 10-bit length limit
%% are omitted per RFC 2198 3.
-spec encode_red(0..127, non_neg_integer(), binary(), [red_entry()]) ->
    binary().
encode_red(T140Pt, TsNow, Primary, History) ->
    Usable = [
        {ts_diff(TsNow, Ts), Data}
     || {Ts, Data} <- History,
        ts_diff(TsNow, Ts) =< ?MAX_TS_OFFSET,
        byte_size(Data) =< ?MAX_RED_LEN
    ],
    Hdrs = [
        <<1:1, T140Pt:7, Off:14, (byte_size(D)):10>>
     || {Off, D} <- Usable
    ],
    Bodies = [D || {_Off, D} <- Usable],
    iolist_to_binary([Hdrs, <<0:1, T140Pt:7>>, Bodies, Primary]).

%% Decode an RFC 2198 RED payload into `[{Pt, TsOffset, Data}]' ordered oldest
%% first with the primary block last (`TsOffset = 0').
-spec decode_red(binary()) ->
    {ok, [{0..127, non_neg_integer(), binary()}]} | {error, bad_red}.
decode_red(Bin) ->
    parse_red_headers(Bin, []).

parse_red_headers(<<1:1, Pt:7, Off:14, Len:10, Rest/binary>>, Acc) ->
    parse_red_headers(Rest, [{Pt, Off, Len} | Acc]);
parse_red_headers(<<0:1, Pt:7, Bodies/binary>>, Acc) ->
    extract_red_bodies(lists:reverse(Acc), Pt, Bodies, []);
parse_red_headers(_, _Acc) ->
    {error, bad_red}.

extract_red_bodies([], PrimaryPt, Primary, Acc) ->
    {ok, lists:reverse([{PrimaryPt, 0, Primary} | Acc])};
extract_red_bodies([{Pt, Off, Len} | Rest], PrimaryPt, Bodies, Acc) ->
    case Bodies of
        <<Data:Len/binary, Tail/binary>> ->
            extract_red_bodies(Rest, PrimaryPt, Tail, [{Pt, Off, Data} | Acc]);
        _ ->
            {error, bad_red}
    end.

%% Pack an RFC 3550 RTP packet (version 2, no CSRC/extension/padding).
-spec pack_rtp(
    boolean(),
    0..127,
    0..65535,
    non_neg_integer(),
    {non_neg_integer(), binary()}
) -> binary().
pack_rtp(Marker, Pt, Seq, Ts, {Ssrc, Payload}) ->
    M =
        case Marker of
            true -> 1;
            false -> 0
        end,
    <<2:2, 0:1, 0:1, 0:4, M:1, Pt:7, (Seq band 16#FFFF):16,
        (Ts band 16#FFFFFFFF):32, (Ssrc band 16#FFFFFFFF):32, Payload/binary>>.

%% Unpack an RFC 3550 RTP packet, stripping CSRC, header extension, and
%% padding if present.
-spec unpack_rtp(binary()) ->
    {ok, #{
        marker := boolean(),
        pt := 0..127,
        seq := 0..65535,
        ts := non_neg_integer(),
        ssrc := non_neg_integer(),
        payload := binary()
    }}
    | {error, bad_rtp}.
unpack_rtp(
    <<2:2, Pad:1, Ext:1, Cc:4, M:1, Pt:7, Seq:16, Ts:32, Ssrc:32, Rest/binary>>
) ->
    CsrcBytes = Cc * 4,
    case Rest of
        <<_:CsrcBytes/binary, AfterCsrc/binary>> ->
            case strip_ext(Ext, AfterCsrc) of
                {ok, AfterExt} ->
                    case strip_pad(Pad, AfterExt) of
                        {ok, Payload} ->
                            {ok, #{
                                marker => M =:= 1,
                                pt => Pt,
                                seq => Seq,
                                ts => Ts,
                                ssrc => Ssrc,
                                payload => Payload
                            }};
                        error ->
                            {error, bad_rtp}
                    end;
                error ->
                    {error, bad_rtp}
            end;
        _ ->
            {error, bad_rtp}
    end;
unpack_rtp(_) ->
    {error, bad_rtp}.

strip_ext(0, Bin) ->
    {ok, Bin};
strip_ext(1, <<_:16, Words:16, Rest/binary>>) ->
    ExtBytes = Words * 4,
    case Rest of
        <<_:ExtBytes/binary, Payload/binary>> -> {ok, Payload};
        _ -> error
    end;
strip_ext(_, _) ->
    error.

strip_pad(0, Bin) ->
    {ok, Bin};
strip_pad(1, Bin) when byte_size(Bin) > 0 ->
    PadLen = binary:last(Bin),
    case PadLen > 0 andalso PadLen =< byte_size(Bin) of
        true -> {ok, binary:part(Bin, 0, byte_size(Bin) - PadLen)};
        false -> error
    end;
strip_pad(_, _) ->
    error.

%% Signed 16-bit RTP sequence difference (New - Old) in [-32768, 32767].
-spec seq_diff(0..65535, 0..65535) -> -32768..32767.
seq_diff(New, Old) ->
    D = (New - Old) band 16#FFFF,
    case D >= 16#8000 of
        true -> D - 16#10000;
        false -> D
    end.

%% ---- Stateful RX loss-recovery engine ----

-spec rx_new(map()) -> rx_state().
rx_new(Opts) ->
    #{
        t140_pt => maps:get(t140_pt, Opts, 98),
        red_pt => maps:get(red_pt, Opts, 100),
        raw => maps:get(raw, Opts, false),
        last_seq => undefined,
        ssrc => undefined
    }.

%% Process an incoming raw RTP datagram; returns `{Events, RxState1}'.
-spec rx_packet(binary(), rx_state()) -> {[rx_event()], rx_state()}.
rx_packet(Packet, Rx) ->
    case unpack_rtp(Packet) of
        {ok, Rtp} -> rx_rtp(Rtp, Rx);
        {error, bad_rtp} -> {[], Rx}
    end.

rx_rtp(
    #{pt := Pt, seq := Seq, ssrc := Ssrc, payload := Payload},
    #{t140_pt := T140Pt, red_pt := RedPt} = Rx
) when Pt =:= RedPt, RedPt =/= undefined ->
    case decode_red(Payload) of
        {ok, Blocks} ->
            T140Blocks = [Data || {BPt, _Off, Data} <- Blocks, BPt =:= T140Pt],
            deliver_blocks(Seq, Ssrc, T140Blocks, Rx);
        {error, bad_red} ->
            {[], Rx}
    end;
rx_rtp(
    #{pt := Pt, seq := Seq, ssrc := Ssrc, payload := Payload},
    #{t140_pt := T140Pt} = Rx
) when Pt =:= T140Pt ->
    deliver_blocks(Seq, Ssrc, [Payload], Rx);
rx_rtp(_Rtp, Rx) ->
    {[], Rx}.

deliver_blocks(_Seq, _Ssrc, [], Rx) ->
    {[], Rx};
deliver_blocks(Seq, Ssrc, Blocks, #{last_seq := undefined} = Rx) ->
    Primary = lists:last(Blocks),
    {emit_text(Primary, Rx), Rx#{last_seq := Seq, ssrc := Ssrc}};
deliver_blocks(Seq, Ssrc, Blocks, #{ssrc := PrevSsrc} = Rx) when
    PrevSsrc =/= undefined, Ssrc =/= PrevSsrc
->
    %% SSRC change resets sequence tracking (RFC 4103 6.3)
    Primary = lists:last(Blocks),
    {emit_text(Primary, Rx), Rx#{last_seq := Seq, ssrc := Ssrc}};
deliver_blocks(Seq, Ssrc, Blocks, #{last_seq := Last} = Rx) ->
    Diff = seq_diff(Seq, Last),
    case Diff of
        D when D =< 0 ->
            %% Duplicate or stale out-of-order packet
            {[], Rx};
        1 ->
            Primary = lists:last(Blocks),
            {emit_text(Primary, Rx), Rx#{last_seq := Seq, ssrc := Ssrc}};
        Gap ->
            %% Gap - 1 missing packets before Seq; recover from trailing
            %% redundant generations in Blocks (oldest first, primary last).
            NBlocks = length(Blocks),
            Want = min(Gap, NBlocks),
            Recovered = lists:nthtail(NBlocks - Want, Blocks),
            Unrecoverable = max(0, Gap - NBlocks),
            Events = build_recovery_events(Unrecoverable, Recovered, Rx),
            {Events, Rx#{last_seq := Seq, ssrc := Ssrc}}
    end.

build_recovery_events(0, Recovered, Rx) ->
    Joined = iolist_to_binary(Recovered),
    emit_text(Joined, Rx);
build_recovery_events(Lost, Recovered, Rx) ->
    Joined = iolist_to_binary([?MISSING | Recovered]),
    [{loss, Lost} | emit_text(Joined, Rx)].

emit_text(Bin, #{raw := true}) ->
    case Bin of
        <<>> -> [];
        _ -> [{text, Bin}]
    end;
emit_text(Bin, #{raw := false}) ->
    case strip_bom(Bin) of
        <<>> -> [];
        Clean -> [{text, Clean}]
    end.

ts_diff(Now, Old) ->
    (Now - Old) band 16#FFFFFFFF.
