%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Pure-Erlang ITU-T T.38 Annex A UDPTL (Basic Aligned PER) packet codec.
%%
%% Encodes and decodes UDPTLPacket frames carrying a 16-bit sequence number,
%% a primary IFP payload, and secondary redundancy IFP packets (or FEC skip).
-module(chappe_dsp_udptl).

-export([encode/2, encode/3, decode/1, recover/2]).

-export_type([packet/0]).

-type packet() :: #{
    seq := 0..65535,
    primary := binary(),
    secondary := [binary()],
    recovery := redundancy | fec
}.

%% Encode a UDPTL packet with zero secondary redundancy packets.
-spec encode(0..65535, binary()) -> binary().
encode(Seq, Primary) ->
    encode(Seq, Primary, []).

%% Encode a UDPTL packet with newest-first secondary redundancy IFP packets.
-spec encode(0..65535, binary(), [binary()]) -> binary().
encode(Seq, Primary, Secondary) when
    is_integer(Seq),
    Seq >= 0,
    Seq =< 65535,
    is_binary(Primary),
    is_list(Secondary)
->
    PrimBin = encode_open_type(Primary),
    Count = length(Secondary),
    SecLen = encode_length(Count),
    SecBins = iolist_to_binary([encode_open_type(S) || S <- Secondary]),
    <<Seq:16/big, PrimBin/binary, 0:8, SecLen/binary, SecBins/binary>>.

%% Decode a wire UDPTL datagram.
-spec decode(binary()) -> {ok, packet()} | {error, term()}.
decode(<<Seq:16/big, Rest0/binary>>) ->
    case decode_open_type(Rest0) of
        {ok, Primary, <<Choice:1, _:7, Rest1/binary>>} ->
            decode_recovery(Choice, Seq, Primary, Rest1);
        {ok, Primary, <<>>} ->
            {ok, #{
                seq => Seq,
                primary => Primary,
                secondary => [],
                recovery => redundancy
            }};
        {error, _} = Err ->
            Err
    end;
decode(_) ->
    {error, truncated}.

%% Expand a decoded UDPTL packet into chronological `{Seq, Ifp}' pairs for any
%% packets with sequence numbers strictly after `LastSeq' (modulo 65536).
-spec recover(packet(), integer() | undefined) -> [{0..65535, binary()}].
recover(#{seq := Seq, primary := Prim, secondary := Secs}, LastSeq) ->
    Indexed = indexed_secondaries(Seq, Secs, 1, []),
    All = Indexed ++ [{Seq, Prim}],
    case LastSeq of
        undefined ->
            All;
        _ ->
            [{S, P} || {S, P} <- All, seq_newer(S, LastSeq)]
    end.

decode_recovery(0, Seq, Primary, Rest) ->
    case decode_length(Rest) of
        {ok, Count, Rest1} when Count =< 16 ->
            case decode_open_types(Count, Rest1, []) of
                {ok, Secs} ->
                    {ok, #{
                        seq => Seq,
                        primary => Primary,
                        secondary => Secs,
                        recovery => redundancy
                    }};
                {error, _} = Err ->
                    Err
            end;
        {ok, _, _} ->
            {error, too_many_secondaries};
        {error, _} = Err ->
            Err
    end;
decode_recovery(1, Seq, Primary, _Rest) ->
    {ok, #{
        seq => Seq,
        primary => Primary,
        secondary => [],
        recovery => fec
    }}.

encode_open_type(Bin) ->
    Len = encode_length(byte_size(Bin)),
    <<Len/binary, Bin/binary>>.

encode_length(N) when N < 128 ->
    <<0:1, N:7>>;
encode_length(N) when N < 16384 ->
    <<1:1, 0:1, N:14>>.

decode_length(<<0:1, N:7, Rest/binary>>) ->
    {ok, N, Rest};
decode_length(<<1:1, 0:1, N:14, Rest/binary>>) ->
    {ok, N, Rest};
decode_length(_) ->
    {error, bad_length}.

decode_open_type(Bin) ->
    case decode_length(Bin) of
        {ok, Len, Rest} when byte_size(Rest) >= Len ->
            <<Val:Len/binary, Tail/binary>> = Rest,
            {ok, Val, Tail};
        {ok, _, _} ->
            {error, truncated};
        {error, _} = Err ->
            Err
    end.

decode_open_types(0, _Bin, Acc) ->
    {ok, lists:reverse(Acc)};
decode_open_types(N, Bin, Acc) ->
    case decode_open_type(Bin) of
        {ok, Item, Rest} -> decode_open_types(N - 1, Rest, [Item | Acc]);
        {error, _} = Err -> Err
    end.

indexed_secondaries(_Seq, [], _Offset, Acc) ->
    Acc;
indexed_secondaries(Seq, [Ifp | Rest], Offset, Acc) ->
    S = (Seq - Offset) band 16#FFFF,
    indexed_secondaries(Seq, Rest, Offset + 1, [{S, Ifp} | Acc]).

seq_newer(S, Last) ->
    Diff = (S - Last) band 16#FFFF,
    Diff > 0 andalso Diff < 32768.
