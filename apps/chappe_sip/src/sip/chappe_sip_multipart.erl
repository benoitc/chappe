%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc SIP MIME message body handling (RFC 2046 5.1, RFC 5621).
%%
%% Builds and parses multipart bodies (multipart/mixed, multipart/alternative,
%% unknown multipart/* subtypes treated as multipart/mixed, and nested
%% multiparts), enforces bounded recursion (?MAX_DEPTH, ?MAX_PARTS total),
%% extracts SDP honoring multipart/alternative preference order (last
%% understood part), and validates session request bodies (Content-Encoding,
%% Content-Disposition handling=required/optional, and by-reference).
-module(chappe_sip_multipart).

-export([
    build/1,
    parse/2,
    parse_tree/2,
    find/2,
    content_type/1,
    extract_sdp/1,
    extract_sdp/2,
    check_session_body/1,
    check_session_body/2
]).

-export_type([part/0, node_tree/0]).

-type part() :: #{
    content_type := binary(),
    body := binary(),
    disposition => binary(),
    encoding => binary(),
    content_id => binary()
}.

-type node_tree() ::
    {leaf, part()}
    | {multipart, binary(), map(), [node_tree()]}.

%% Resource bounds across the entire MIME tree (not per level).
-define(MAX_PARTS, 16).
-define(MAX_DEPTH, 4).

%% The body of Parts and the Content-Type it goes with.
-spec build([part()]) -> {binary(), binary()}.
build(Parts) ->
    B = boundary_token(),
    Body = iolist_to_binary(
        [
            [
                <<"--">>,
                B,
                <<"\r\n">>,
                <<"Content-Type: ">>,
                CT,
                <<"\r\n">>,
                opt_hdr(disposition, <<"Content-Disposition: ">>, P),
                opt_hdr(encoding, <<"Content-Encoding: ">>, P),
                opt_hdr(content_id, <<"Content-ID: ">>, P),
                <<"\r\n">>,
                Bin,
                <<"\r\n">>
            ]
         || #{content_type := CT, body := Bin0} = P <- Parts,
            Bin <- [iolist_to_binary(Bin0)]
        ] ++ [<<"--">>, B, <<"--\r\n">>]
    ),
    {<<"multipart/mixed;boundary=", B/binary>>, Body}.

opt_hdr(Key, Label, Map) ->
    case maps:find(Key, Map) of
        {ok, V} -> [Label, V, <<"\r\n">>];
        error -> []
    end.

%% 96 random bits, hex: never in an SDP or an XML document by chance
boundary_token() ->
    <<"chappe-",
        (binary:encode_hex(crypto:strong_rand_bytes(12), lowercase))/binary>>.

%% The Content-Type of a body we built: a multipart's, read from its
%% first delimiter line, else application/sdp (what a dialog that keeps
%% only its last body sends again in a session refresh).
-spec content_type(binary()) -> binary().
content_type(<<"--", Rest/binary>>) ->
    case binary:split(Rest, <<"\r\n">>) of
        [B, _] when byte_size(B) > 0, byte_size(B) =< 70 ->
            <<"multipart/mixed;boundary=", B/binary>>;
        _ ->
            <<"application/sdp">>
    end;
content_type(_) ->
    <<"application/sdp">>.

%% The flattened leaf parts of Body, given its Content-Type (recursively
%% parsing nested multiparts up to ?MAX_DEPTH and ?MAX_PARTS total). A
%% non-multipart body comes back as one part.
-spec parse(binary() | undefined, binary()) ->
    {ok, [part()]} | {error, term()}.
parse(CT, Body) ->
    case parse_tree(CT, Body) of
        {ok, Tree} -> {ok, flatten(Tree)};
        {error, _} = E -> E
    end.

%% Parse Body into a bounded recursive MIME tree (RFC 5621 4.2).
-spec parse_tree(binary() | undefined, binary()) ->
    {ok, node_tree()} | {error, term()}.
parse_tree(undefined, _Body) ->
    {error, no_content_type};
parse_tree(CT, Body) ->
    case parse_node(#{content_type => CT, body => Body}, 0, ?MAX_PARTS) of
        {ok, Tree, _Rem} -> {ok, Tree};
        {error, _} = E -> E
    end.

%% The first part of type Type (lowercase, no parameters).
-spec find(binary(), [part()]) -> {ok, part()} | error.
find(Type, Parts) ->
    case [P || #{content_type := CT} = P <- Parts, media_type(CT) =:= Type] of
        [P | _] -> {ok, P};
        [] -> error
    end.

%% Extract an SDP body from a SIP message (plain application/sdp or
%% multipart/mixed, multipart/alternative, unknown multipart/*, nested).
%% For multipart/alternative, picks the last understood SDP part (RFC 5621 6.1).
-spec extract_sdp(chappe_sip_msg:msg()) -> {ok, binary()} | error.
extract_sdp(Msg) ->
    Body = chappe_sip_msg:body(Msg),
    CT = chappe_sip_msg:get(<<"content-type">>, Msg),
    case {CT, Body} of
        {_, <<>>} ->
            error;
        {undefined, _} ->
            {ok, Body};
        {_, _} ->
            extract_sdp(CT, Body, header_cid_refs(Msg))
    end.

-spec extract_sdp(binary() | undefined, binary()) -> {ok, binary()} | error.
extract_sdp(CT, Body) ->
    extract_sdp(CT, Body, []).

extract_sdp(_CT, <<>>, _CidRefs) ->
    error;
extract_sdp(CT, Body, CidRefs) ->
    case parse_tree(CT, Body) of
        {ok, Tree} -> pick_sdp(Tree, CidRefs);
        {error, _} -> error
    end.

%% Validate a session-bearing UAS request body (INVITE / UPDATE) per RFC 3261
%% 8.2.3, 20.11 and RFC 5621 Sections 4.2, 8.2-8.4, 9.4.
-spec check_session_body(chappe_sip_msg:msg()) ->
    ok | {error, bad_body | unsupported}.
check_session_body(Msg) ->
    check_session_body(Msg, #{}).

-spec check_session_body(chappe_sip_msg:msg(), map()) ->
    ok | {error, bad_body | unsupported}.
check_session_body(Msg, Opts) ->
    case chappe_sip_msg:body(Msg) of
        <<>> ->
            ok;
        Body ->
            CT = chappe_sip_msg:get(<<"content-type">>, Msg),
            Disp = chappe_sip_msg:get(<<"content-disposition">>, Msg),
            Enc = chappe_sip_msg:get(<<"content-encoding">>, Msg),
            Cid = chappe_sip_msg:get(<<"content-id">>, Msg),
            check_top_body(Msg, Body, {CT, Disp, Enc, Cid}, Opts)
    end.

check_top_body(Msg, Body, {CT, Disp, Enc, Cid}, Opts) ->
    {DispType, Handling} = parse_disposition(Disp),
    case identity_encoding(Enc) of
        false when Handling =:= optional ->
            ok;
        false ->
            {error, unsupported};
        true ->
            check_top_type(Msg, Body, {CT, DispType, Handling, Cid}, Opts)
    end.

check_top_type(_Msg, _Body, {undefined, _Disp, optional, _Cid}, _Opts) ->
    ok;
check_top_type(_Msg, _Body, {undefined, _Disp, required, _Cid}, _Opts) ->
    {error, unsupported};
check_top_type(Msg, Body, {CT, DispType, Handling, Cid}, Opts) ->
    CidRefs = header_cid_refs(Msg),
    case media_type(CT) of
        <<"multipart/", _/binary>> ->
            check_multipart_top(CT, Body, Handling, CidRefs, Opts);
        Type ->
            Part0 = #{content_type => Type, body => Body},
            Part = maybe_put(content_id, Cid, Part0),
            check_leaf(Type, DispType, Handling, Part, CidRefs)
    end.

check_multipart_top(CT, Body, Handling, CidRefs, Opts) ->
    case parse_tree(CT, Body) of
        {ok, Tree} ->
            validate_tree(Tree, Handling, CidRefs);
        {error, _} ->
            %% SIPREC SRS routes validate and answer 488 on malformed bodies
            %% inside chappe_sip_siprec_srs:serve/3.
            case lists:member(<<"siprec">>, maps:get(option_tags, Opts, [])) of
                true -> ok;
                false -> {error, bad_body}
            end
    end.

%% RFC 5621 8.3: multipart/alternative uses the outer handling parameter and
%% ignores the inner parts' handling parameters; at least one alternative
%% must be understood.
validate_tree(
    {multipart, <<"alternative">>, _Meta, Children}, Handling, CidRefs
) ->
    case lists:any(fun(C) -> alt_understood(C, CidRefs) end, Children) of
        true -> ok;
        false when Handling =:= optional -> ok;
        false -> {error, unsupported}
    end;
%% RFC 5621 4.2, 8.2, 10: multipart/mixed and unknown multipart/* subtypes
%% are processed as multipart/mixed.
validate_tree({multipart, _Subtype, _Meta, Children}, optional, _CidRefs) ->
    _ = Children,
    ok;
validate_tree({multipart, _Subtype, _Meta, Children}, required, CidRefs) ->
    check_mixed_children(Children, CidRefs);
validate_tree({leaf, Part}, Handling, CidRefs) ->
    {DispType, _} = parse_disposition(maps:get(disposition, Part, undefined)),
    check_leaf(
        media_type(maps:get(content_type, Part)),
        DispType,
        Handling,
        Part,
        CidRefs
    ).

check_mixed_children([], _CidRefs) ->
    ok;
check_mixed_children([Child | Rest], CidRefs) ->
    case check_mixed_child(Child, CidRefs) of
        ok -> check_mixed_children(Rest, CidRefs);
        {error, _} = E -> E
    end.

check_mixed_child({multipart, _Sub, Meta, _} = Tree, CidRefs) ->
    {_DispType, Handling} = parse_disposition(
        maps:get(disposition, Meta, undefined)
    ),
    case identity_encoding(maps:get(encoding, Meta, undefined)) of
        false when Handling =:= optional -> ok;
        false -> {error, unsupported};
        true -> validate_tree(Tree, Handling, CidRefs)
    end;
check_mixed_child({leaf, Part}, CidRefs) ->
    {DispType, Handling} = parse_disposition(
        maps:get(disposition, Part, undefined)
    ),
    case identity_encoding(maps:get(encoding, Part, undefined)) of
        false when Handling =:= optional ->
            ok;
        false ->
            {error, unsupported};
        true ->
            check_leaf(
                media_type(maps:get(content_type, Part)),
                DispType,
                Handling,
                Part,
                CidRefs
            )
    end.

%% RFC 5621 8.4 & 9.4: check content type, disposition type, and by-reference.
check_leaf(_Type, <<"by-reference">>, Handling, Part, CidRefs) ->
    case is_referenced(Part, CidRefs) of
        true -> ok;
        false when Handling =:= optional -> ok;
        false -> {error, unsupported}
    end;
check_leaf(<<"application/sdp">>, DispType, Handling, _Part, _CidRefs) ->
    case
        DispType =:= undefined orelse DispType =:= <<"session">> orelse
            DispType =:= <<"early-session">>
    of
        true -> ok;
        false when Handling =:= optional -> ok;
        false -> {error, unsupported}
    end;
check_leaf(Type, DispType, Handling, _Part, _CidRefs) when
    Type =:= <<"application/rs-metadata+xml">>;
    Type =:= <<"application/rs-metadata">>
->
    case DispType =:= undefined orelse DispType =:= <<"recording-session">> of
        true -> ok;
        false when Handling =:= optional -> ok;
        false -> {error, unsupported}
    end;
check_leaf(_Type, _DispType, optional, _Part, _CidRefs) ->
    ok;
check_leaf(_Type, _DispType, required, _Part, _CidRefs) ->
    {error, unsupported}.

%% For multipart/alternative, a child is understood if its encoding is
%% identity and its own type/tree is understood (inner handling ignored).
alt_understood({multipart, _Sub, Meta, _} = Tree, CidRefs) ->
    identity_encoding(maps:get(encoding, Meta, undefined)) andalso
        validate_tree(Tree, required, CidRefs) =:= ok;
alt_understood({leaf, Part}, CidRefs) ->
    {DispType, _} = parse_disposition(maps:get(disposition, Part, undefined)),
    identity_encoding(maps:get(encoding, Part, undefined)) andalso
        check_leaf(
            media_type(maps:get(content_type, Part)),
            DispType,
            required,
            Part,
            CidRefs
        ) =:= ok.

%% ---- SDP extraction ----

pick_sdp({leaf, #{content_type := CT, body := Body} = Part}, CidRefs) ->
    {DispType, _} = parse_disposition(maps:get(disposition, Part, undefined)),
    ValidDisp =
        DispType =:= undefined orelse DispType =:= <<"session">> orelse
            DispType =:= <<"early-session">> orelse
            (DispType =:= <<"by-reference">> andalso
                is_referenced(Part, CidRefs)),
    case
        media_type(CT) =:= <<"application/sdp">> andalso
            identity_encoding(maps:get(encoding, Part, undefined)) andalso
            ValidDisp
    of
        true -> {ok, Body};
        false -> error
    end;
pick_sdp({multipart, <<"alternative">>, Meta, Children}, CidRefs) ->
    case identity_encoding(maps:get(encoding, Meta, undefined)) of
        false -> error;
        %% RFC 5621 6.1: richest/most preferred alternative is LAST
        true -> first_sdp(lists:reverse(Children), CidRefs)
    end;
pick_sdp({multipart, _Subtype, Meta, Children}, CidRefs) ->
    case identity_encoding(maps:get(encoding, Meta, undefined)) of
        false -> error;
        true -> first_sdp(Children, CidRefs)
    end.

first_sdp([], _CidRefs) ->
    error;
first_sdp([Child | Rest], CidRefs) ->
    case pick_sdp(Child, CidRefs) of
        {ok, _} = Ok -> Ok;
        error -> first_sdp(Rest, CidRefs)
    end.

%% ---- bounded recursive MIME parser ----

parse_node(#{content_type := CT, body := Body} = Part, Depth, Budget) ->
    case media_type(CT) of
        <<"multipart/", Subtype/binary>> when Depth >= ?MAX_DEPTH ->
            _ = Subtype,
            {error, max_depth};
        <<"multipart/", Subtype/binary>> ->
            case boundary(CT) of
                {ok, B} ->
                    case split_raw(B, Body, Budget) of
                        {ok, RawParts, Budget1} ->
                            parse_children(
                                RawParts,
                                Depth + 1,
                                Budget1,
                                [],
                                Subtype,
                                maps:remove(body, Part)
                            );
                        {error, _} = E ->
                            E
                    end;
                error ->
                    {error, no_boundary}
            end;
        Type ->
            {ok, {leaf, Part#{content_type => Type}}, Budget}
    end.

parse_children([], _Depth, Budget, Acc, Subtype, Meta) ->
    {ok, {multipart, Subtype, Meta, lists:reverse(Acc)}, Budget};
parse_children([Raw | Rest], Depth, Budget, Acc, Subtype, Meta) ->
    case part(Raw) of
        {ok, P} ->
            case parse_node(P, Depth, Budget) of
                {ok, Node, Budget1} ->
                    parse_children(
                        Rest, Depth, Budget1, [Node | Acc], Subtype, Meta
                    );
                {error, _} = E ->
                    E
            end;
        {error, _} = E ->
            E
    end.

flatten({leaf, Part}) ->
    [Part];
flatten({multipart, _Sub, _Meta, Children}) ->
    lists:append([flatten(C) || C <- Children]).

%% The boundary parameter of a multipart Content-Type, unquoted.
boundary(CT) ->
    case chappe_sip_hdr:params(CT) of
        #{<<"boundary">> := B0} when is_binary(B0) ->
            case unquote(B0) of
                <<>> -> error;
                B when byte_size(B) =< 70 -> {ok, B};
                _ -> error
            end;
        _ ->
            error
    end.

unquote(<<$", Rest/binary>>) ->
    case binary:split(Rest, <<"\"">>) of
        [B, _] -> B;
        [B] -> B
    end;
unquote(B) ->
    B.

media_type(CT) ->
    [Type | _] = binary:split(CT, <<";">>),
    chappe_sip_lib:lower(chappe_sip_lib:trim(Type)).

%% Body as delimited by --B lines: the preamble is ignored, each part runs
%% up to the CRLF before the next delimiter, the epilogue after --B-- too.
split_raw(B, Body, Budget) ->
    Delim = <<"--", B/binary>>,
    case binary:split(Body, Delim) of
        [_Preamble, Rest] -> raw_parts(Delim, after_line(Rest), Budget, []);
        [_] -> {error, no_delimiter}
    end.

raw_parts(_Delim, _Rest, Budget, _Acc) when Budget =< 0 ->
    {error, too_many_parts};
raw_parts(Delim, Rest, Budget, Acc) ->
    case binary:split(Rest, <<"\r\n", Delim/binary>>) of
        [Raw, <<"--", _/binary>>] ->
            {ok, lists:reverse([Raw | Acc]), Budget - 1};
        [Raw, Next] ->
            raw_parts(Delim, after_line(Next), Budget - 1, [Raw | Acc]);
        [_] ->
            {error, no_close_delimiter}
    end.

%% what follows a delimiter on its line (transport padding) is skipped
after_line(Bin) ->
    case binary:split(Bin, <<"\n">>) of
        [_, Rest] -> Rest;
        [_] -> <<>>
    end.

part(<<"\r\n", Body/binary>>) ->
    %% no header at all
    {ok, #{content_type => <<"text/plain">>, body => Body}};
part(Raw) ->
    case binary:split(Raw, [<<"\r\n\r\n">>, <<"\n\n">>]) of
        [Head, Body] -> {ok, headers(lines(Head), #{body => Body})};
        [<<>>] -> {ok, #{content_type => <<"text/plain">>, body => <<>>}};
        [_] -> {error, part_headers}
    end.

lines(Head) ->
    binary:split(Head, [<<"\r\n">>, <<"\n">>], [global, trim_all]).

%% RFC 2046 5.1: a part with no Content-Type is text/plain
headers([], P) ->
    maps:merge(#{content_type => <<"text/plain">>}, P);
headers([L | Ls], P) ->
    case binary:split(L, <<":">>) of
        [Name, Value] ->
            headers(
                Ls,
                header(
                    chappe_sip_lib:lower(chappe_sip_lib:trim(Name)),
                    chappe_sip_lib:trim(Value),
                    P
                )
            );
        [_] ->
            headers(Ls, P)
    end.

header(<<"content-type">>, V, P) -> P#{content_type => V};
header(<<"content-disposition">>, V, P) -> P#{disposition => V};
header(<<"content-encoding">>, V, P) -> P#{encoding => V};
header(<<"content-id">>, V, P) -> P#{content_id => V};
header(_, _V, P) -> P.

%% ---- disposition, encoding, and Content-ID helpers ----

parse_disposition(undefined) ->
    {undefined, required};
parse_disposition(Bin) ->
    [Type0 | _] = binary:split(Bin, <<";">>),
    Type = chappe_sip_lib:lower(chappe_sip_lib:trim(Type0)),
    Handling =
        case maps:get(<<"handling">>, chappe_sip_hdr:params(Bin), undefined) of
            V when is_binary(V) ->
                case chappe_sip_lib:lower(V) of
                    <<"optional">> -> optional;
                    _ -> required
                end;
            _ ->
                required
        end,
    {Type, Handling}.

identity_encoding(undefined) ->
    true;
identity_encoding(Enc) ->
    chappe_sip_lib:lower(chappe_sip_lib:trim(Enc)) =:= <<"identity">>.

header_cid_refs(Msg) ->
    lists:append([
        cid_refs(Val)
     || {Norm, _Name, Val} <- chappe_sip_msg:all_headers(Msg),
        Norm =/= <<"content-id">>
    ]).

cid_refs(Val) ->
    case
        re:run(Val, <<"cid:([^>;\\s,\"]+)">>, [
            global, caseless, {capture, [1], binary}
        ])
    of
        {match, Matches} -> [Cid || [Cid] <- Matches];
        nomatch -> []
    end.

is_referenced(#{content_id := RawCid}, CidRefs) ->
    lists:member(norm_cid(RawCid), CidRefs);
is_referenced(_Part, _CidRefs) ->
    false.

norm_cid(Raw) ->
    T = chappe_sip_lib:trim(Raw),
    case T of
        <<"<", Rest/binary>> ->
            case binary:split(Rest, <<">">>) of
                [Id, _] -> Id;
                _ -> T
            end;
        _ ->
            T
    end.

maybe_put(_K, undefined, M) -> M;
maybe_put(K, V, M) -> M#{K => V}.
