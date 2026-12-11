%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc 16-bit signed little-endian PCM helpers: RMS levels, ITU-T G.711
%% decode/encode, L16 network byte-order conversion, mono/stereo framing,
%% and linear resampling.
-module(chappe_audio_pcm).

-export([
    levels/2,
    decode/2,
    encode/2,
    l16_from_net/1,
    l16_to_net/1,
    to_mono/2,
    stereo_interleave/2,
    resample/3,
    silence/1
]).

%% The RMS level of each channel over the frame, in dBFS (0 is a full
%% scale square wave); '-inf' for digital silence or an empty frame.
-spec levels(binary(), 1 | 2) -> [float() | '-inf'].
levels(Pcm, 1) ->
    [db(sum_sq(Pcm, 0, 0))];
levels(Pcm, 2) ->
    {L, R} = sum_sq2(Pcm, {0, 0}, 0),
    [db(L), db(R)].

sum_sq(<<S:16/little-signed, Rest/binary>>, Acc, N) ->
    sum_sq(Rest, Acc + S * S, N + 1);
sum_sq(_, Acc, N) ->
    {Acc, N}.

sum_sq2(<<L:16/little-signed, R:16/little-signed, Rest/binary>>, {A, B}, N) ->
    sum_sq2(Rest, {A + L * L, B + R * R}, N + 1);
sum_sq2(_, {A, B}, N) ->
    {{A, N}, {B, N}}.

db({0, _}) -> '-inf';
db({_, 0}) -> '-inf';
db({Sq, N}) -> 20 * math:log10(math:sqrt(Sq / N) / 32768).

%% G.711 (ITU-T G.711, the reference arithmetic) to 16-bit little-endian
%% linear PCM.
-spec decode(ulaw | alaw, binary()) -> binary().
decode(Law, Bin) ->
    <<<<(sample(Law, B)):16/little-signed>> || <<B>> <= Bin>>.

%% 16-bit little-endian linear PCM to G.711 (ITU-T G.711).
-spec encode(ulaw | alaw, binary()) -> binary().
encode(Law, Pcm) ->
    <<<<(encode_sample(Law, S)):8>> || <<S:16/little-signed>> <= Pcm>>.

%% RTP L16 (big-endian signed 16-bit) to/from host little-endian PCM.
-spec l16_from_net(binary()) -> binary().
l16_from_net(Bin) ->
    <<<<V:16/little-signed>> || <<V:16/big-signed>> <= Bin>>.

-spec l16_to_net(binary()) -> binary().
l16_to_net(Bin) ->
    <<<<V:16/big-signed>> || <<V:16/little-signed>> <= Bin>>.

%% Downmix interleaved 16-bit little-endian PCM to mono.
-spec to_mono(pos_integer(), binary()) -> binary().
to_mono(1, Pcm) ->
    Pcm;
to_mono(2, Pcm) ->
    <<
        <<((L + R) div 2):16/little-signed>>
     || <<L:16/little-signed, R:16/little-signed>> <= Pcm
    >>;
to_mono(Ch, Pcm) when Ch > 2 ->
    Stride = Ch * 2,
    downmix_n(Pcm, Ch, Stride, <<>>).

downmix_n(Bin, Ch, Stride, Acc) when byte_size(Bin) >= Stride ->
    <<Frame:Stride/binary, Rest/binary>> = Bin,
    Sum = sum_channels(Frame, 0),
    Avg = Sum div Ch,
    downmix_n(Rest, Ch, Stride, <<Acc/binary, Avg:16/little-signed>>);
downmix_n(_, _, _, Acc) ->
    Acc.

sum_channels(<<S:16/little-signed, Rest/binary>>, Acc) ->
    sum_channels(Rest, Acc + S);
sum_channels(_, Acc) ->
    Acc.

%% Interleave two mono 16-bit little-endian frames into stereo (L, R).
%% Shorter input is zero-padded to the longer one's sample count.
-spec stereo_interleave(binary(), binary()) -> binary().
stereo_interleave(Left, Right) ->
    N = max(byte_size(Left) div 2, byte_size(Right) div 2),
    L1 = pad_samples(Left, N),
    R1 = pad_samples(Right, N),
    interleave(L1, R1, <<>>).

pad_samples(Bin, N) ->
    Have = byte_size(Bin) div 2,
    case N - Have of
        0 -> binary:part(Bin, 0, N * 2);
        Missing -> <<(binary:part(Bin, 0, Have * 2))/binary, 0:(Missing * 16)>>
    end.

interleave(
    <<L:16/little-signed, LRest/binary>>,
    <<R:16/little-signed, RRest/binary>>,
    Acc
) ->
    interleave(
        LRest, RRest, <<Acc/binary, L:16/little-signed, R:16/little-signed>>
    );
interleave(_, _, Acc) ->
    Acc.

%% Linearly resample mono 16-bit little-endian PCM from FromRate to ToRate.
-spec resample(pos_integer(), pos_integer(), binary()) -> binary().
resample(Rate, Rate, Pcm) ->
    Pcm;
resample(_FromRate, _ToRate, Pcm) when byte_size(Pcm) < 2 ->
    <<>>;
resample(FromRate, ToRate, Pcm) when FromRate > 0, ToRate > 0 ->
    InCount = byte_size(Pcm) div 2,
    OutCount = (InCount * ToRate + FromRate div 2) div FromRate,
    Step = FromRate / ToRate,
    resample_loop(0, OutCount, Step, InCount, Pcm, <<>>).

resample_loop(I, OutCount, _Step, _InCount, _Pcm, Acc) when I >= OutCount ->
    Acc;
resample_loop(I, OutCount, Step, InCount, Pcm, Acc) ->
    Pos = I * Step,
    Idx = trunc(Pos),
    Frac = Pos - Idx,
    S0 = sample_at(Pcm, min(Idx, InCount - 1)),
    S1 = sample_at(Pcm, min(Idx + 1, InCount - 1)),
    V = clamp16(round(S0 + (S1 - S0) * Frac)),
    resample_loop(
        I + 1, OutCount, Step, InCount, Pcm, <<Acc/binary, V:16/little-signed>>
    ).

sample_at(Pcm, Idx) ->
    Off = Idx * 2,
    <<_:Off/binary, S:16/little-signed, _/binary>> = Pcm,
    S.

clamp16(V) when V > 32767 -> 32767;
clamp16(V) when V < -32768 -> -32768;
clamp16(V) -> V.

%% N mono samples of digital silence (16-bit little-endian PCM).
-spec silence(non_neg_integer()) -> binary().
silence(Samples) ->
    <<0:(Samples * 16)>>.

%% ---- ITU-T G.711 decode ----

sample(ulaw, U0) ->
    U = bnot U0 band 16#FF,
    Exp = (U bsr 4) band 7,
    T = ((((U band 16#0F) bsl 3) + 16#84) bsl Exp) - 16#84,
    case U band 16#80 of
        0 -> T;
        _ -> -T
    end;
sample(alaw, A0) ->
    A = A0 bxor 16#55,
    T0 = (A band 16#0F) bsl 4,
    T =
        case (A band 16#70) bsr 4 of
            0 -> T0 + 8;
            1 -> T0 + 16#108;
            Seg -> (T0 + 16#108) bsl (Seg - 1)
        end,
    case A band 16#80 of
        0 -> -T;
        _ -> T
    end.

%% ---- ITU-T G.711 encode ----

encode_sample(ulaw, S) ->
    {Sign, Mag0} =
        case S < 0 of
            true -> {16#80, -S};
            false -> {0, S}
        end,
    Mag = min(Mag0, 32635) + 16#84,
    Exp = ulaw_exp(Mag),
    Mant = (Mag bsr (Exp + 3)) band 16#0F,
    (bnot (Sign bor (Exp bsl 4) bor Mant)) band 16#FF;
encode_sample(alaw, S) ->
    {Sign, Mag0} =
        case S < 0 of
            true -> {0, min(-S, 32767)};
            false -> {16#80, S}
        end,
    Val =
        case Mag0 >= 256 of
            true ->
                Exp = alaw_exp(Mag0),
                Mant = (Mag0 bsr (Exp + 3)) band 16#0F,
                Sign bor (Exp bsl 4) bor Mant;
            false ->
                Sign bor (Mag0 bsr 4)
        end,
    Val bxor 16#55.

ulaw_exp(M) when M >= 16#4000 -> 7;
ulaw_exp(M) when M >= 16#2000 -> 6;
ulaw_exp(M) when M >= 16#1000 -> 5;
ulaw_exp(M) when M >= 16#0800 -> 4;
ulaw_exp(M) when M >= 16#0400 -> 3;
ulaw_exp(M) when M >= 16#0200 -> 2;
ulaw_exp(M) when M >= 16#0100 -> 1;
ulaw_exp(_) -> 0.

alaw_exp(M) when M >= 16#4000 -> 7;
alaw_exp(M) when M >= 16#2000 -> 6;
alaw_exp(M) when M >= 16#1000 -> 5;
alaw_exp(M) when M >= 16#0800 -> 4;
alaw_exp(M) when M >= 16#0400 -> 3;
alaw_exp(M) when M >= 16#0200 -> 2;
alaw_exp(_) -> 1.
