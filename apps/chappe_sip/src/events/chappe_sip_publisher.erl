%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc An event publication agent (RFC 3903): one process per state you
%% publish (chappe_sip:publish_state/4).
%%
%% It sends the initial PUBLISH with the body, keeps the entity-tag of
%% each 2xx, refreshes before the granted Expires runs out (no body,
%% SIP-If-Match), modifies on update/2 (the body, SIP-If-Match) and
%% removes on unpublish/1 (Expires: 0, SIP-If-Match). A 412 drops the
%% entity-tag and the whole body goes out again in an initial PUBLISH; a
%% 423 is retried with its Min-Expires.
%%
%% RFC 3903 section 4 allows only one PUBLISH in flight at a time. Updates
%% made while one is pending wait in a bounded FIFO queue (`max_queue',
%% default `publisher_max_queue' = 16); excess updates are rejected with
%% `{error, overloaded}' before allocating payload binaries. Calling
%% `unpublish/1' supersedes any queued updates (removing the published
%% state makes pending modifications obsolete per RFC 3903 section 4.5)
%% and stops the process once the remove completes.
%%
%% The owner gets {chappe_sip_publication, Pub, Event}:
%%   {published, Expires}       a 2xx to an initial PUBLISH or a modify
%%   {failed, Status | term()}  the PUBLISH failed; the process stops
%%   unpublished                the state was removed; the process stops
-module(chappe_sip_publisher).
-behaviour(gen_statem).

-include("chappe_sip.hrl").

-export([start/4, update/2, unpublish/1, stats/1]).
-export([start_link/1]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).
-export_type([publication/0]).

-type publication() :: pid().

-define(MAX_423_RETRIES, 2).

%% Opts: content_type (default application/pidf+xml for presence),
%% expires (3600), owner (default self()), max_queue (default
%% publisher_max_queue), max_body_size (default publisher_max_body_size),
%% from, to, proxy, route_set, auth, flow, headers (as chappe_sip_uac).
-spec start(binary(), binary(), iodata(), map()) ->
    {ok, publication()} | {error, term()}.
start(Uri, Event, Body, Opts) when is_map(Opts) ->
    case validate_opts(Opts) of
        {ok, MaxQueue, MaxBody, Owner} ->
            case iolist_size(Body) > MaxBody of
                true ->
                    {error, body_too_large};
                false ->
                    chappe_sip_events_sup:start_publisher(#{
                        uri => Uri,
                        event => Event,
                        body => iolist_to_binary(Body),
                        opts => Opts,
                        owner => Owner,
                        max_queue => MaxQueue,
                        max_body_size => MaxBody
                    })
            end;
        {error, _} = Err ->
            Err
    end.

%% Publish this body instead (a modify).
-spec update(publication(), iodata()) ->
    ok | {error, overloaded | body_too_large | unpublishing | closed | term()}.
update(Pub, Body) ->
    call(Pub, {update, Body}).

%% Remove the published state.
-spec unpublish(publication()) -> ok | {error, closed | term()}.
unpublish(Pub) ->
    call(Pub, unpublish).

%% Current queue depth, in-flight state, and overload count.
-spec stats(publication()) -> map() | {error, closed}.
stats(Pub) ->
    call(Pub, stats).

start_link(Args) ->
    gen_statem:start_link(?MODULE, Args, []).

callback_mode() -> handle_event_function.

init(#{owner := Owner, max_queue := MaxQueue, max_body_size := MaxBody} = Args) ->
    Tag = chappe_sip_dialog:gen_tag(),
    D = #{
        uri => maps:get(uri, Args),
        event => maps:get(event, Args),
        body => maps:get(body, Args),
        opts => maps:get(opts, Args),
        owner => Owner,
        owner_mon => erlang:monitor(process, Owner),
        call_id => <<
            (binary:encode_hex(crypto:strong_rand_bytes(8), lowercase))/binary,
            "@chappe"
        >>,
        tag => Tag,
        cseq => 0,
        etag => undefined,
        expires => maps:get(expires, maps:get(opts, Args), 3600),
        uac => undefined,
        queue => queue:new(),
        queue_len => 0,
        max_queue => MaxQueue,
        max_body_size => MaxBody,
        overloaded => 0,
        unpublishing => false,
        retries_423 => 0
    },
    case send(initial, D) of
        {ok, D1} -> {ok, busy, D1};
        {error, Why} -> {stop, Why}
    end.

%% ---- events ----

handle_event({call, From}, stats, State, D) ->
    {keep_state, D, [{reply, From, stats_map(State, D)}]};
handle_event(
    {call, From}, {update, _Body}, _State, #{unpublishing := true} = D
) ->
    {keep_state, D, [{reply, From, {error, unpublishing}}]};
handle_event({call, From}, {update, Body}, busy, D) ->
    enqueue_update(Body, From, D);
handle_event({call, From}, {update, Body}, idle, D) ->
    start_update(Body, From, D);
handle_event({call, From}, unpublish, _State, #{unpublishing := true} = D) ->
    {keep_state, D, [{reply, From, ok}]};
handle_event({call, From}, unpublish, busy, D) ->
    %% RFC 3903 4.5: removal supersedes any queued modifications
    {keep_state, queue_unpublish(D), [{reply, From, ok}]};
handle_event({call, From}, unpublish, idle, D) ->
    go(remove, clear_queue(D#{unpublishing := true}), From);
handle_event({call, From}, _Other, _State, D) ->
    {keep_state, D, [{reply, From, {error, unknown_call}}]};
handle_event(internal, {queued, {update, Body}}, idle, D) ->
    go(modify, D#{body := Body}, undefined);
handle_event(internal, {queued, unpublish}, idle, D) ->
    go(remove, D, undefined);
handle_event({timeout, refresh}, go, _State, #{unpublishing := true}) ->
    keep_state_and_data;
handle_event({timeout, refresh}, go, idle, D) ->
    go(refresh, D, undefined);
handle_event({timeout, refresh}, go, busy, _D) ->
    {keep_state_and_data, [postpone]};
handle_event(info, {chappe_sip_uac, Ref, Event}, busy, #{uac := {Ref, Op}} = D) ->
    response(Event, Op, D);
handle_event(
    info, {'DOWN', MRef, process, _, _}, State, #{owner_mon := MRef} = D
) ->
    owner_down(State, D);
handle_event(_Type, _Msg, _State, _D) ->
    keep_state_and_data.

terminate(_Reason, _State, _D) ->
    ok.

stats_map(State, D) ->
    #{
        state => State,
        pending => maps:get(queue_len, D),
        max_queue => maps:get(max_queue, D),
        in_flight => maps:get(uac, D) =/= undefined,
        overloaded => maps:get(overloaded, D),
        unpublishing => maps:get(unpublishing, D)
    }.

owner_down(idle, #{etag := ETag} = D) when is_binary(ETag) ->
    go(remove, clear_queue(D#{unpublishing := true}), undefined);
owner_down(busy, #{etag := ETag} = D) when is_binary(ETag) ->
    {keep_state, queue_unpublish(D)};
owner_down(_State, D) ->
    {stop, normal, clear_queue(D)}.

queue_unpublish(D) ->
    D#{
        queue := queue:from_list([unpublish]),
        queue_len := 1,
        unpublishing := true
    }.

enqueue_update(
    _Body, From, #{queue_len := Len, max_queue := Max, overloaded := N} = D
) when Len >= Max ->
    {keep_state, D#{overloaded := N + 1}, [{reply, From, {error, overloaded}}]};
enqueue_update(Body, From, #{queue := Q, queue_len := Len} = D) ->
    with_body(Body, From, D, fun(Bin) ->
        %% RFC 3903 4: not before the final response to the one out
        Q1 = queue:in({update, Bin}, Q),
        {keep_state, D#{queue := Q1, queue_len := Len + 1}, [{reply, From, ok}]}
    end).

start_update(Body, From, D) ->
    with_body(Body, From, D, fun(Bin) ->
        go(modify, D#{body := Bin}, From)
    end).

with_body(Body, From, #{max_body_size := MaxBody} = D, Fun) ->
    case iolist_size(Body) > MaxBody of
        true -> {keep_state, D, [{reply, From, {error, body_too_large}}]};
        false -> Fun(iolist_to_binary(Body))
    end.

response({request_sent, _}, _Op, _D) ->
    keep_state_and_data;
response({provisional, _}, _Op, _D) ->
    keep_state_and_data;
response({response, Msg}, Op, D0) ->
    D = seen(Msg, D0#{uac := undefined, retries_423 := 0}),
    case Op of
        remove ->
            tell(D, unpublished),
            {stop, normal, clear_queue(D)};
        _ ->
            %% RFC 3903 4.3, 4.4: keep the new entity-tag
            ETag = chappe_sip_msg:get(<<"sip-etag">>, Msg),
            Exp = expires(Msg, maps:get(expires, D)),
            _ = Op =/= refresh andalso tell(D, {published, Exp}),
            next(D#{etag := ETag}, [refresh_timer(Exp)])
    end;
response({error, #chappe_sip_error{status = 412, response = Msg}}, Op, D0) when
    Op =/= initial
->
    %% RFC 3903 5: drop the entity-tag, publish the whole state again
    D = seen(Msg, D0#{uac := undefined, etag := undefined, retries_423 := 0}),
    case Op of
        remove ->
            tell(D, unpublished),
            {stop, normal, clear_queue(D)};
        _ ->
            go(initial, D, undefined)
    end;
response({error, #chappe_sip_error{status = 423, response = Msg}}, Op, D0) ->
    %% RFC 3903 5: again, with the Expires the 423 asks for
    D = seen(Msg, D0#{uac := undefined}),
    Retries = maps:get(retries_423, D),
    case
        Retries < ?MAX_423_RETRIES andalso
            parse_min_expires(chappe_sip_msg:get(<<"min-expires">>, Msg))
    of
        {ok, MinExp} ->
            go(
                Op, D#{expires := MinExp, retries_423 := Retries + 1}, undefined
            );
        _ ->
            failed(423, D, undefined)
    end;
response({error, #chappe_sip_error{status = S, response = Msg}}, _Op, D) ->
    failed(S, seen(Msg, D#{uac := undefined}), undefined);
response({error, Why}, _Op, D) ->
    failed(Why, D#{uac := undefined}, undefined).

failed(Why, D, From) ->
    tell(D, {failed, Why}),
    Actions = reply_action(From, {error, Why}),
    {stop_and_reply, normal, Actions, clear_queue(D)}.

go(Op, D, From) ->
    case send(Op, D) of
        {ok, D1} ->
            {next_state, busy, D1, reply_action(From, ok)};
        {error, Why} ->
            failed(Why, D, From)
    end.

reply_action(undefined, _Reply) -> [];
reply_action(From, Reply) -> [{reply, From, Reply}].

next(#{queue := Q, queue_len := Len} = D, Actions) when Len > 0 ->
    {{value, Op}, Rest} = queue:out(Q),
    D1 = D#{queue := Rest, queue_len := Len - 1},
    {next_state, idle, D1, [{next_event, internal, {queued, Op}} | Actions]};
next(D, Actions) ->
    {next_state, idle, D, Actions}.

clear_queue(D) ->
    D#{queue := queue:new(), queue_len := 0, uac := undefined}.

%% ---- options & calls ----

validate_opts(Opts) ->
    MaxQueue = maps:get(
        max_queue, Opts, chappe_sip_config:get(publisher_max_queue)
    ),
    MaxBody = maps:get(
        max_body_size, Opts, chappe_sip_config:get(publisher_max_body_size)
    ),
    Owner = maps:get(owner, Opts, self()),
    case
        {
            is_pos_int(MaxQueue),
            is_pos_int(MaxBody),
            is_pid(Owner)
        }
    of
        {false, _, _} -> {error, {bad_option, max_queue}};
        {_, false, _} -> {error, {bad_option, max_body_size}};
        {_, _, false} -> {error, {bad_option, owner}};
        {true, true, true} -> {ok, MaxQueue, MaxBody, Owner}
    end.

is_pos_int(N) -> is_integer(N) andalso N > 0.

call(Pub, Req) ->
    try
        gen_statem:call(Pub, Req)
    catch
        exit:{noproc, _} -> {error, closed};
        exit:{normal, _} -> {error, closed};
        exit:{shutdown, _} -> {error, closed}
    end.

%% ---- the PUBLISH ----

send(Op, D) ->
    Opts = maps:get(opts, D),
    Seq = maps:get(cseq, D) + 1,
    {Expires, Body, IfMatch} =
        case Op of
            initial -> {maps:get(expires, D), maps:get(body, D), []};
            modify -> {maps:get(expires, D), maps:get(body, D), if_match(D)};
            refresh -> {maps:get(expires, D), <<>>, if_match(D)};
            remove -> {0, <<>>, if_match(D)}
        end,
    Uac = maps:merge(
        maps:with([to, contact, proxy, route_set, auth, flow], Opts),
        #{
            method => <<"PUBLISH">>,
            call_id => maps:get(call_id, D),
            cseq => Seq,
            from => from(D),
            headers =>
                [
                    {<<"Event">>, maps:get(event, D)},
                    {<<"Expires">>, integer_to_binary(Expires)}
                ] ++ IfMatch ++ maps:get(headers, Opts, []),
            notify => self(),
            owner => self()
        }
    ),
    Uac1 =
        case Body of
            <<>> -> Uac;
            _ -> Uac#{body => Body, content_type => content_type(D)}
        end,
    case chappe_sip_uac:start(maps:get(uri, D), Uac1) of
        {ok, Ref} -> {ok, D#{uac := {Ref, Op}, cseq := Seq}};
        {error, _} = Err -> Err
    end.

if_match(#{etag := ETag}) when is_binary(ETag) -> [{<<"SIP-If-Match">>, ETag}];
if_match(_D) -> [].

content_type(#{opts := #{content_type := CT}}) -> CT;
content_type(_D) -> chappe_sip_pidf:content_type().

from(#{opts := #{from := From}, tag := Tag}) ->
    <<(hd(binary:split(From, <<";tag=">>)))/binary, ";tag=", Tag/binary>>;
from(#{uri := Uri, tag := Tag}) ->
    <<"<", Uri/binary, ">;tag=", Tag/binary>>.

%% the CSeq the UAC ended on (a digest retry takes the next one)
seen(undefined, D) ->
    D;
seen(Msg, D) ->
    case chappe_sip_msg:cseq(Msg) of
        {ok, #{seq := N}} -> D#{cseq := max(N, maps:get(cseq, D))};
        _ -> D
    end.

expires(Msg, Default) ->
    case chappe_sip_msg:get(<<"expires">>, Msg) of
        undefined ->
            Default;
        V ->
            try binary_to_integer(string:trim(V)) of
                N when N >= 0 -> N;
                _ -> Default
            catch
                error:badarg -> Default
            end
    end.

parse_min_expires(undefined) ->
    error;
parse_min_expires(V) ->
    try binary_to_integer(string:trim(V)) of
        N when N > 0 -> {ok, N};
        _ -> error
    catch
        error:badarg -> error
    end.

%% refresh a little before the expiry: a third early, at most 32 s
refresh_timer(Exp) ->
    Ms = Exp * 1000,
    {{timeout, refresh}, Ms - min(Ms div 3, 32000), go}.

tell(#{owner := Owner}, Event) ->
    Owner ! {chappe_sip_publication, self(), Event},
    ok.
