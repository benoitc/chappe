%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc SIP host, IPv4, and IPv6 literal parsing and canonicalization.
%%
%% Implements RFC 5954 Section 4.1 (RFC 3986 Appendix A IPv6address and
%% IPv4address rules alongside RFC 3261 Section 25.1 hostname), RFC 5954
%% Section 4.2 (binary IP equivalence), and RFC 5952 canonical IPv6 text
%% formatting (RFC 5954 Section 5).
-module(chappe_sip_host).

-export([
    parse_hostport/1,
    normalize/1,
    parse_ipv4/1,
    parse_ipv6/1,
    format_ipv6/1,
    is_hostname/1
]).

-type ipv4() :: {0..255, 0..255, 0..255, 0..255}.
-type ipv6_words() :: [0..65535].

-export_type([ipv4/0, ipv6_words/0]).

%% Parse host[:port] using RFC 5954 4.1 (RFC 3986 IPv6address and
%% IPv4address rules, and RFC 3261 25.1 hostname).
-spec parse_hostport(binary()) ->
    {binary(), 1..65535 | undefined} | {error, bad_host | bad_port}.
parse_hostport(<<"[", Rest/binary>>) ->
    case binary:split(Rest, <<"]">>) of
        [V6, <<>>] ->
            case parse_ipv6(V6) of
                {ok, _} -> {<<"[", V6/binary, "]">>, undefined};
                error -> {error, bad_host}
            end;
        [V6, <<":", P/binary>>] ->
            case {parse_ipv6(V6), to_port(P)} of
                {{ok, _}, {ok, Port}} -> {<<"[", V6/binary, "]">>, Port};
                {error, _} -> {error, bad_host};
                {_, error} -> {error, bad_port}
            end;
        _ ->
            {error, bad_host}
    end;
parse_hostport(HostPort) ->
    case binary:split(HostPort, <<":">>) of
        [Host] ->
            case valid_unbracketed(Host) of
                true -> {Host, undefined};
                false -> {error, bad_host}
            end;
        [Host, P] ->
            case {valid_unbracketed(Host), to_port(P)} of
                {true, {ok, Port}} -> {Host, Port};
                {false, _} -> {error, bad_host};
                {_, error} -> {error, bad_port}
            end
    end.

%% Canonical host for URI and Via comparison (RFC 5954 4.2 and 5):
%% bracketed IPv6 literals are normalized to their RFC 5952 canonical text
%% form (so binary-equivalent IPv6 addresses compare equal), IPv4 literals
%% stay dotted-quad, and hostnames are lowercased.
-spec normalize(binary()) -> binary().
normalize(<<"[", Rest/binary>> = Host) ->
    case binary:split(Rest, <<"]">>) of
        [V6, <<>>] ->
            case parse_ipv6(V6) of
                {ok, Words} ->
                    <<"[", (format_ipv6(Words))/binary, "]">>;
                error ->
                    chappe_sip_lib:lower(Host)
            end;
        _ ->
            chappe_sip_lib:lower(Host)
    end;
normalize(Host) ->
    chappe_sip_lib:lower(Host).

%% RFC 3986 Appendix A IPv4address (required by RFC 5954 4.1).
-spec parse_ipv4(binary()) -> {ok, ipv4()} | error.
parse_ipv4(Bin) ->
    case binary:split(Bin, <<".">>, [global]) of
        [A, B, C, D] ->
            case {dec_octet(A), dec_octet(B), dec_octet(C), dec_octet(D)} of
                {{ok, O1}, {ok, O2}, {ok, O3}, {ok, O4}} ->
                    {ok, {O1, O2, O3, O4}};
                _ ->
                    error
            end;
        _ ->
            error
    end.

%% RFC 3986 Appendix A IPv6address (required by RFC 5954 4.1).
%% Returns {ok, [W1..W8]} with 8 16-bit unsigned integers.
-spec parse_ipv6(binary()) -> {ok, ipv6_words()} | error.
parse_ipv6(Bin) ->
    case binary:split(Bin, <<"::">>, [global]) of
        [Single] ->
            case parse_v6_side(Single, true) of
                {ok, Words} when length(Words) =:= 8 -> {ok, Words};
                _ -> error
            end;
        [Left, Right] ->
            case {parse_v6_side(Left, false), parse_v6_side(Right, true)} of
                {{ok, L}, {ok, R}} when length(L) + length(R) =< 7 ->
                    Pad = lists:duplicate(8 - length(L) - length(R), 0),
                    {ok, L ++ Pad ++ R};
                _ ->
                    error
            end;
        _ ->
            error
    end.

%% RFC 5952 canonical IPv6 textual representation (referenced by RFC 5954 5).
-spec format_ipv6(ipv6_words()) -> binary().
format_ipv6([0, 0, 0, 0, 0, 16#ffff, W7, W8]) ->
    iolist_to_binary([
        <<"::ffff:">>,
        integer_to_binary(W7 bsr 8),
        $.,
        integer_to_binary(W7 band 255),
        $.,
        integer_to_binary(W8 bsr 8),
        $.,
        integer_to_binary(W8 band 255)
    ]);
format_ipv6(Words) ->
    case longest_zero_run(Words, 0, 0, 0, 0, 0) of
        {Start, Len} when Len >= 2 ->
            Before = format_v6_words(lists:sublist(Words, Start)),
            After = format_v6_words(lists:nthtail(Start + Len, Words)),
            iolist_to_binary([Before, <<"::">>, After]);
        _ ->
            iolist_to_binary(format_v6_words(Words))
    end.

%% RFC 3261 25.1 hostname grammar (also used for SDP c= domain names).
-spec is_hostname(binary()) -> boolean().
is_hostname(<<>>) -> false;
is_hostname(Host) when is_binary(Host) -> valid_hostname(Host).

%% ---- internals ----

to_port(P) ->
    try
        N = binary_to_integer(P),
        true = N >= 1 andalso N =< 65535,
        {ok, N}
    catch
        _:_ -> error
    end.

valid_unbracketed(<<>>) ->
    false;
valid_unbracketed(Host) ->
    case parse_ipv4(Host) of
        {ok, _} -> true;
        error -> valid_hostname(Host)
    end.

%% RFC 3261 25.1:
%%   hostname    = *( domainlabel "." ) toplabel [ "." ]
%%   domainlabel = alphanum / alphanum *( alphanum / "-" ) alphanum
%%   toplabel    = ALPHA / ALPHA *( alphanum / "-" ) alphanum
valid_hostname(<<".">>) ->
    false;
valid_hostname(Host0) ->
    Host =
        case binary:last(Host0) of
            $. -> binary:part(Host0, 0, byte_size(Host0) - 1);
            _ -> Host0
        end,
    valid_labels(binary:split(Host, <<".">>, [global])).

valid_labels([Top]) ->
    valid_toplabel(Top);
valid_labels([Label | Rest]) ->
    valid_domainlabel(Label) andalso valid_labels(Rest).

valid_toplabel(<<C, _/binary>> = Label) when
    (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z)
->
    valid_domainlabel(Label);
valid_toplabel(_) ->
    false.

valid_domainlabel(<<>>) ->
    false;
valid_domainlabel(<<C>>) ->
    is_alphanum(C);
valid_domainlabel(<<First, Rest/binary>>) ->
    is_alphanum(First) andalso
        is_alphanum(binary:last(Rest)) andalso
        label_body(Rest).

label_body(<<>>) ->
    true;
label_body(<<C, Rest/binary>>) ->
    (is_alphanum(C) orelse C =:= $-) andalso label_body(Rest).

is_alphanum(C) ->
    (C >= $a andalso C =< $z) orelse
        (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9).

dec_octet(<<C>>) when C >= $0, C =< $9 ->
    {ok, C - $0};
dec_octet(<<A, B>>) when A >= $1, A =< $9, B >= $0, B =< $9 ->
    {ok, (A - $0) * 10 + (B - $0)};
dec_octet(<<$1, A, B>>) when A >= $0, A =< $9, B >= $0, B =< $9 ->
    {ok, 100 + (A - $0) * 10 + (B - $0)};
dec_octet(<<$2, A, B>>) when A >= $0, A =< $4, B >= $0, B =< $9 ->
    {ok, 200 + (A - $0) * 10 + (B - $0)};
dec_octet(<<$2, $5, A>>) when A >= $0, A =< $5 ->
    {ok, 250 + (A - $0)};
dec_octet(_) ->
    error.

parse_v6_side(<<>>, _AllowV4) ->
    {ok, []};
parse_v6_side(Bin, AllowV4) ->
    parse_v6_parts(binary:split(Bin, <<":">>, [global]), AllowV4, []).

parse_v6_parts([Last], true, Acc) ->
    case binary:match(Last, <<".">>) of
        nomatch ->
            case parse_h16(Last) of
                {ok, W} -> {ok, lists:reverse([W | Acc])};
                error -> error
            end;
        _ ->
            case parse_ipv4(Last) of
                {ok, {O1, O2, O3, O4}} ->
                    W1 = (O1 bsl 8) bor O2,
                    W2 = (O3 bsl 8) bor O4,
                    {ok, lists:reverse([W2, W1 | Acc])};
                error ->
                    error
            end
    end;
parse_v6_parts([Part | Rest], AllowV4, Acc) ->
    case parse_h16(Part) of
        {ok, W} -> parse_v6_parts(Rest, AllowV4, [W | Acc]);
        error -> error
    end;
parse_v6_parts([], _AllowV4, Acc) ->
    {ok, lists:reverse(Acc)}.

parse_h16(Bin) when byte_size(Bin) >= 1, byte_size(Bin) =< 4 ->
    parse_h16_acc(Bin, 0);
parse_h16(_) ->
    error.

parse_h16_acc(<<>>, Acc) ->
    {ok, Acc};
parse_h16_acc(<<C, Rest/binary>>, Acc) ->
    case chappe_sip_lib:unhex(C) of
        N when is_integer(N) -> parse_h16_acc(Rest, (Acc bsl 4) bor N);
        error -> error
    end.

longest_zero_run([], _Idx, CurStart, CurLen, BestStart, BestLen) ->
    best_run(CurStart, CurLen, BestStart, BestLen);
longest_zero_run([0 | Rest], Idx, _CurStart, 0, BestStart, BestLen) ->
    longest_zero_run(Rest, Idx + 1, Idx, 1, BestStart, BestLen);
longest_zero_run([0 | Rest], Idx, CurStart, CurLen, BestStart, BestLen) ->
    longest_zero_run(Rest, Idx + 1, CurStart, CurLen + 1, BestStart, BestLen);
longest_zero_run([_ | Rest], Idx, CurStart, CurLen, BestStart, BestLen) ->
    {BS, BL} = best_run(CurStart, CurLen, BestStart, BestLen),
    longest_zero_run(Rest, Idx + 1, 0, 0, BS, BL).

best_run(CurStart, CurLen, _BestStart, BestLen) when CurLen > BestLen ->
    {CurStart, CurLen};
best_run(_CurStart, _CurLen, BestStart, BestLen) ->
    {BestStart, BestLen}.

format_v6_words(Words) ->
    lists:join(
        <<":">>,
        [chappe_sip_lib:lower(integer_to_binary(W, 16)) || W <- Words]
    ).
