%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc The wire side of chappe_esl_call: the sendmsg execute carrying an
%% Event-UUID, the wait for its CHANNEL_EXECUTE_COMPLETE from the controlling
%% process (chappe_esl_call:exec/5), uuid_break, the audio fork commands,
%% the quoting of the arguments FreeSWITCH splits on spaces, and the
%% variables an option gives one application only (scoped/2: the keys that
%% stop a playback or a recording, a recording's rate, the hold music).
-module(chappe_esl_exec).

-export([expands/1, one_line/1, event_word/1, event_names/1]).
-export([exec/5, send/6, break/3, app_uuid/0, arg/1, channel_uuid/1]).
-export([record_session_arg/2, scoped/2]).
-export([playback_vars/1, record_vars/1, playable/1, music_source/1]).
-export([displace_cmd/3]).
-export([record_stop_cmd/2]).
-export([fork_key/1, fork_start_cmd/4, fork_ctl_cmd/4, cleanup_cmds/3]).

-define(EXEC_TIMEOUT, 60000).
-define(BREAK_TIMEOUT, 2000).
%% Longer arguments (or any with a line break) travel in the sendmsg body.
-define(MAX_HEADER_ARG, 1024).
%% The keys FreeSWITCH compares a digit with (on_dtmf in mod_dptools).
-define(DTMF_KEYS, "0123456789*#ABCD").
%% The rates a recording takes (switch_is_valid_rate, switch_utils.h).
-define(RATES, [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]).
%% beep => true: half a second at 1 kHz, generated at the channel's rate.
-define(BEEP, <<"tone_stream://%(500,0,1000)">>).

%% See chappe_esl_call:exec/5.
-spec exec(pid(), binary() | undefined, iodata(), iodata(), map()) ->
    {ok, chappe_esl_event:event() | binary()} | {error, term()}.
exec(Conn, Uuid, App, Args, Opts) ->
    AppUuid = app_uuid(),
    Sent = send(Conn, Uuid, AppUuid, App, Args, Opts),
    case {Sent, maps:get(wait, Opts, true)} of
        {ok, true} ->
            Deadline = deadline(maps:get(timeout, Opts, ?EXEC_TIMEOUT)),
            case await_complete(Conn, Uuid, AppUuid, Deadline, false, []) of
                {timeout, Started} ->
                    raw_break(Conn, Uuid, Started),
                    {error, timeout};
                Result ->
                    Result
            end;
        {ok, false} ->
            {ok, AppUuid};
        {Error, _} ->
            Error
    end.

%% Send a sendmsg execute whose completion carries AppUuid.
-spec send(pid(), binary() | undefined, binary(), iodata(), iodata(), map()) ->
    ok | {error, term()}.
send(Conn, Uuid, AppUuid, App, Args0, Opts) ->
    Args = iolist_to_binary(Args0),
    Headers =
        [
            {<<"call-command">>, <<"execute">>},
            {<<"execute-app-name">>, App},
            {<<"Event-UUID">>, AppUuid}
        ] ++
            [{<<"event-lock">>, <<"true">>} || maps:get(lock, Opts, true)] ++
            [
                {<<"loops">>, integer_to_binary(N)}
             || N <- [maps:get(loops, Opts, 1)], N =/= 1
            ],
    case long_arg(Args) of
        false when Args =:= <<>> ->
            chappe_esl:sendmsg(Conn, Uuid, Headers);
        false ->
            chappe_esl:sendmsg(
                Conn, Uuid, Headers ++ [{<<"execute-app-arg">>, Args}]
            );
        true ->
            %% FreeSWITCH takes a text/plain body as the argument when the
            %% execute-app-arg header is missing
            Type = {<<"Content-Type">>, <<"text/plain">>},
            chappe_esl:sendmsg(Conn, Uuid, Headers ++ [Type], Args)
    end.

long_arg(Args) ->
    byte_size(Args) > ?MAX_HEADER_ARG orelse
        binary:match(Args, [<<"\n">>, <<"\r">>]) =/= nomatch.

await_complete(Conn, Uuid, AppUuid, Deadline, Started, Stash) ->
    receive
        {chappe_esl_event, Conn, Ev} = Msg ->
            case completes(Ev, Uuid, AppUuid) of
                done ->
                    requeue(Stash),
                    {ok, Ev};
                hangup ->
                    requeue([Msg | Stash]),
                    {error, hangup};
                started ->
                    await_complete(
                        Conn, Uuid, AppUuid, Deadline, true, [Msg | Stash]
                    );
                no ->
                    await_complete(
                        Conn, Uuid, AppUuid, Deadline, Started, [Msg | Stash]
                    )
            end;
        {Tag, Conn} = Msg when
            Tag =:= chappe_esl_closed; Tag =:= chappe_esl_disconnect
        ->
            requeue([Msg | Stash]),
            {error, closed}
    after remaining(Deadline) ->
        requeue(Stash),
        {timeout, Started}
    end.

completes(Ev, Uuid, AppUuid) ->
    case chappe_esl_event:name(Ev) of
        <<"CHANNEL_EXECUTE_COMPLETE">> ->
            case chappe_esl_event:header(<<"Application-UUID">>, Ev) of
                AppUuid -> done;
                _ -> no
            end;
        <<"CHANNEL_EXECUTE">> ->
            case chappe_esl_event:header(<<"Application-UUID">>, Ev) of
                AppUuid -> started;
                _ -> no
            end;
        <<"CHANNEL_HANGUP_COMPLETE">> when Uuid =:= undefined ->
            hangup;
        <<"CHANNEL_HANGUP_COMPLETE">> ->
            case chappe_esl_event:header(<<"Unique-ID">>, Ev) of
                Uuid -> hangup;
                _ -> no
            end;
        _ ->
            no
    end.

requeue(Stash) ->
    lists:foreach(fun(Msg) -> self() ! Msg end, lists:reverse(Stash)).

deadline(infinity) -> infinity;
deadline(Timeout) -> erlang:monotonic_time(millisecond) + Timeout.

remaining(infinity) -> infinity;
remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

%% A random (version 4) UUID, the form FreeSWITCH uses.
-spec app_uuid() -> binary().
app_uuid() ->
    <<A:32, B:16, _:4, C:12, _:2, D:14, E:48>> = rand:bytes(16),
    iolist_to_binary(
        io_lib:format(
            "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
            [A, B, C, 16#8000 bor D, E]
        )
    ).

%% Stop a timed out application: break it when it runs; when it is still
%% queued, flush the channel's queue so it never runs.
raw_break(Conn, undefined, Started) ->
    case chappe_esl_conn:channel(Conn) of
        undefined -> ok;
        Channel -> raw_break(Conn, channel_uuid(Channel), Started)
    end;
raw_break(Conn, Uuid, true) ->
    break(Conn, Uuid, current);
raw_break(Conn, Uuid, false) ->
    break(Conn, Uuid, all).

%% uuid_break: stop the media of the running application, or with `all'
%% also flush the applications queued behind it.
-spec break(pid(), binary(), current | all) -> ok.
break(Conn, Uuid, Scope) ->
    All =
        case Scope of
            current -> <<>>;
            all -> <<" all">>
        end,
    _ = chappe_esl:api(Conn, [<<"uuid_break ">>, Uuid, All], ?BREAK_TIMEOUT),
    ok.

%% Whether text would be expanded by FreeSWITCH in an application
%% argument: switch_core_session_execute_application runs every argument
%% through switch_channel_expand_variables, which replaces ${var} and
%% $${global}, and, with api expansion (on unless switch.conf sets
%% api-expansion false), ${api(args)}: ${system(...)} runs a command on
%% the node. The typed helpers refuse such text; execute/4 is raw.
-spec expands(iodata()) -> boolean().
expands(Text) ->
    binary:match(iolist_to_binary(Text), <<"${">>) =/= nomatch.

%% One line of text that FreeSWITCH takes as it is: no line break, nothing
%% it would expand (expands/1).
-spec one_line(binary()) -> boolean().
one_line(Text) ->
    binary:match(Text, [<<"\n">>, <<"\r">>]) =:= nomatch andalso
        not expands(Text).

%% One word of an event command: no blank, no line break.
-spec event_word(term()) -> boolean().
event_word(W) when is_binary(W), W =/= <<>> ->
    binary:match(W, [<<" ">>, <<"\t">>, <<"\n">>, <<"\r">>]) =:= nomatch;
event_word(_) ->
    false.

%% The event names of a subscribe, CUSTOM subclasses last: FreeSWITCH
%% reads every word after CUSTOM as a subclass.
-spec event_names([atom() | binary() | {custom, binary()}]) ->
    {ok, [binary()]} | error.
event_names(Events) ->
    event_names(Events, [], []).

event_names([], Names, []) ->
    {ok, lists:reverse(Names)};
event_names([], Names, Subs) ->
    {ok, lists:reverse(Names) ++ [<<"CUSTOM">> | lists:reverse(Subs)]};
event_names([{custom, Sub} | T], Names, Subs) ->
    case event_word(Sub) of
        true -> event_names(T, Names, [Sub | Subs]);
        false -> error
    end;
event_names([Name | T], Names, Subs) when is_atom(Name) ->
    event_names([atom_to_binary(Name) | T], Names, Subs);
event_names([<<"CUSTOM">> | _], _Names, _Subs) ->
    error;
event_names([Name | T], Names, Subs) ->
    case event_word(Name) of
        true -> event_names(T, [Name | Names], Subs);
        false -> error
    end.

%% One argument of an application or api command that FreeSWITCH splits on
%% spaces: backslashes and single quotes are escaped, and an argument with a
%% space (or an empty one) is single quoted.
-spec arg(iodata()) -> binary().
arg(Arg0) ->
    Arg = iolist_to_binary(Arg0),
    Escaped = binary:replace(
        binary:replace(Arg, <<"\\">>, <<"\\\\">>, [global]),
        <<"'">>,
        <<"\\'">>,
        [global]
    ),
    case
        Arg =:= <<>> orelse binary:match(Arg, [<<" ">>, <<"\t">>]) =/= nomatch
    of
        true -> <<"'", Escaped/binary, "'">>;
        false -> Escaped
    end.

%% The argument of record_session: Path as arg/1 quotes it, then, with
%% stereo => true, the recording's own variables. mod_dptools'
%% record_session takes `<path> [+<limit>] [{var=value,...}]', and the
%% recording reads a variable there before the channel's
%% (recording_var_true in switch_ivr_async.c), so the channel is left
%% alone. Without stereo the argument is the path alone.
-spec record_session_arg(iodata(), chappe_esl_call:record_opts()) ->
    {ok, binary()} | {error, {bad_option, path | stereo}}.
record_session_arg(Path, Opts) ->
    case {expands(Path), maps:get(stereo, Opts, false)} of
        {true, _} -> {error, {bad_option, path}};
        {false, false} -> {ok, arg(Path)};
        {false, true} -> {ok, <<(arg(Path))/binary, " {RECORD_STEREO=true}">>};
        {false, _} -> {error, {bad_option, stereo}}
    end.

%% Arg with Vars as variables of that one application. An argument that
%% starts with %[var=value,...] gives switch_core_session_exec the
%% variables of the application it runs (switch_core_session.c: it pushes
%% them with switch_channel_set_scope_variables before the application and
%% pops them after); the rest is the argument. While it runs
%% switch_channel_get_variable reads them before the channel's own (a
%% uuid_getvar meanwhile sees them; uuid_dump lists them as
%% scope_variable_*), and when it ends they are gone. The channel's own
%% variables are never set, so nothing is left for the next application or
%% for another process driving the channel. FreeSWITCH reads the brackets
%% this way unless the channel sets app_disable_expand_variables. Names and
%% values are checked by the caller: no `,', `[', `]' or `=' in them.
%% Without variables Arg is as given.
-spec scoped([{binary(), binary()}], iodata()) -> iodata().
scoped([], Arg) ->
    Arg;
scoped(Vars, Arg) ->
    [<<"%[">>, lists:join($,, [[K, $=, V] || {K, V} <- Vars]), $], Arg].

%% The variables of a playback for its terminators option, the keys that
%% stop it: playback_terminators, which on_dtmf (mod_dptools) reads for
%% each digit; [] without the option. The key comes back in the
%% playback's own completion (playback_terminator_used), a channel
%% variable another playback nested in this one would set too: so
%% terminators take event-lock (lock => false is refused), and FreeSWITCH
%% runs no queued application while an event-locked one runs
%% (switch_core_session_dequeue_private_event refuses under
%% CF_EVENT_LOCK).
-spec playback_vars(map()) ->
    {ok, [{binary(), binary()}]} | {error, {bad_option, terminators | lock}}.
playback_vars(#{terminators := _, lock := false}) ->
    {error, {bad_option, lock}};
playback_vars(#{terminators := Keys}) ->
    case dtmf_keys(Keys) of
        true -> {ok, [{<<"playback_terminators">>, Keys}]};
        false -> {error, {bad_option, terminators}}
    end;
playback_vars(#{}) ->
    {ok, []}.

%% uuid_record <uuid> stop <path>: stop a session recording at once, an
%% api and not an application, so nothing queued delays it.
-spec record_stop_cmd(binary(), iodata()) -> iodata().
record_stop_cmd(Uuid, Path) ->
    [<<"uuid_record ">>, Uuid, <<" stop ">>, arg(Path)].

dtmf_keys(<<_, _/binary>> = Keys) ->
    lists:all(fun(K) -> lists:member(K, ?DTMF_KEYS) end, binary_to_list(Keys));
dtmf_keys(_) ->
    false.

%% The variables of a recording and the beep before it: terminators as
%% for a playback (record reads them with the same on_dtmf), rate as
%% record_sample_rate (switch_ivr_record_file_event reads it with
%% get_recording_var, the channel's variable when nothing else sets it),
%% and beep: none, the tone for true, or a file.
-spec record_vars(map()) ->
    {ok, [{binary(), binary()}], none | binary()}
    | {error, {bad_option, terminators | rate | beep}}.
record_vars(Opts) ->
    Rate = maps:get(rate, Opts, undefined),
    case {playback_vars(Opts), Rate, beep(maps:get(beep, Opts, false))} of
        {{error, _} = Err, _, _} ->
            Err;
        {_, R, _} when R =/= undefined, not is_integer(R) ->
            {error, {bad_option, rate}};
        {_, _, error} ->
            {error, {bad_option, beep}};
        {{ok, Keys}, undefined, {ok, Beep}} ->
            {ok, Keys, Beep};
        {{ok, Keys}, R, {ok, Beep}} ->
            case lists:member(R, ?RATES) of
                true ->
                    Var = {<<"record_sample_rate">>, integer_to_binary(R)},
                    {ok, Keys ++ [Var], Beep};
                false ->
                    {error, {bad_option, rate}}
            end
    end.

beep(false) -> {ok, none};
beep(true) -> {ok, ?BEEP};
beep(File) -> playable(File).

%% A file or stream to play: not empty, one line, nothing FreeSWITCH
%% expands.
-spec playable(term()) -> {ok, binary()} | error.
playable(File) when is_binary(File); is_list(File) ->
    case iolist_to_binary(File) of
        <<>> ->
            error;
        Bin ->
            case one_line(Bin) of
                true -> {ok, Bin};
                false -> error
            end
    end;
playable(_) ->
    error.

%% The hold music of chappe_esl_call:hold/2, as uuid_displace takes it: a
%% stream (scheme://, such as local_stream://moh) or an absolute file
%% path with its extension, one line, nothing FreeSWITCH expands.
%% FreeSWITCH names the displace by this text (switch_channel_set_private
%% in switch_ivr_displace_session) after rewriting a relative path (the
%% sound prefix) or one with no extension, and the stop finds it by that
%% name: so only text it keeps as is.
-spec music_source(term()) -> {ok, binary()} | error.
music_source(Music) ->
    case playable(Music) of
        {ok, <<"/", _/binary>> = Path} ->
            case filename:extension(Path) of
                <<>> -> error;
                _ -> {ok, Path}
            end;
        {ok, Bin} ->
            case binary:match(Bin, <<"://">>) of
                nomatch -> error;
                _ -> {ok, Bin}
            end;
        error ->
            error
    end.

%% uuid_displace: the music replaces what the channel sends, a media bug
%% and not an application. start takes no time limit (0) and loops a file
%% (flag l: the bug seeks back to its start when it ends); stop names the
%% music. FreeSWITCH's uuid_hold would not do: it sets CF_HOLD, and
%% switch_core_session_write_frame then writes nothing to the channel,
%% and it plays hold music only to a bridged partner (switch_ivr_hold).
-spec displace_cmd(binary(), start | stop, binary()) -> iodata().
displace_cmd(Uuid, start, Music) ->
    [<<"uuid_displace ">>, Uuid, <<" start ">>, arg(Music), <<" 0 l">>];
displace_cmd(Uuid, stop, Music) ->
    [<<"uuid_displace ">>, Uuid, <<" stop ">>, arg(Music)].

%% The fork an audio_fork_start names: its module (audio_fork, the default,
%% or audio_stream) and its bug name (mod_audio_fork only; undefined for
%% the module default).
-spec fork_key(map()) ->
    {ok, {chappe_esl_call:fork_module(), binary() | undefined}}
    | {error, {bad_option, module | bugname}}.
fork_key(Opts) ->
    case {fork_module(Opts), maps:get(bugname, Opts, undefined)} of
        {error, _} -> {error, {bad_option, module}};
        {{ok, M}, undefined} -> {ok, {M, undefined}};
        {{ok, audio_stream}, _} -> {error, {bad_option, bugname}};
        {{ok, audio_fork}, Bug} -> fork_bug(bug_bin(Bug))
    end.

%% A bug name is one word FreeSWITCH reads back as is.
fork_bug(Bug) ->
    case event_word(Bug) andalso binary:match(Bug, [<<"'">>, <<"\\">>]) of
        nomatch -> {ok, {audio_fork, Bug}};
        _ -> {error, {bad_option, bugname}}
    end.

bug_bin(A) when is_atom(A) -> atom_to_binary(A);
bug_bin(B) -> iolist_to_binary(B).

fork_module(#{module := audio_fork}) -> {ok, audio_fork};
fork_module(#{module := audio_stream}) -> {ok, audio_stream};
fork_module(#{module := _}) -> error;
fork_module(#{}) -> {ok, audio_fork}.

%% uuid_<api> <uuid> start <url> <mix> <rate> [bugname] [metadata]; the
%% bug name is mod_audio_fork's (mod_audio_stream has one bug per channel).
-spec fork_start_cmd(
    chappe_esl_call:fork_module(), binary(), iodata(), map()
) -> iodata().
fork_start_cmd(Module, Uuid, Url, Opts) ->
    Mix = atom_to_binary(maps:get(mix, Opts, mono)),
    Rate = fork_rate(Module, maps:get(rate, Opts, 16000)),
    Bug = maps:get(bugname, Opts, undefined),
    Meta =
        case {Module, Bug, maps:get(metadata, Opts, undefined)} of
            {audio_fork, undefined, undefined} ->
                [];
            {audio_fork, _, undefined} ->
                [<<" ">>, Bug];
            {_, _, undefined} ->
                [];
            {audio_fork, undefined, M} ->
                [<<" ">>, fork_metadata(Module, arg(M))];
            {audio_fork, _, M} ->
                [<<" ">>, Bug, <<" ">>, arg(M)];
            {_, _, M} ->
                [<<" ">>, fork_metadata(Module, arg(M))]
        end,
    [
        fork_api(Module),
        <<" ">>,
        Uuid,
        <<" start ">>,
        Url,
        <<" ">>,
        Mix,
        <<" ">>,
        Rate,
        Meta
    ].

%% stop, pause, resume or send_text on one fork: mod_audio_fork takes the
%% bug name after the verb (and always before the text, which it would
%% otherwise read as a bug name unless it starts with { or [), and
%% mod_audio_stream takes none.
-spec fork_ctl_cmd(
    chappe_esl_call:fork_module(),
    binary(),
    binary() | undefined,
    stop | pause | resume | {send_text, iodata()}
) -> iodata().
fork_ctl_cmd(Module, Uuid, Bug, Verb) ->
    {Name, Text} =
        case Verb of
            {send_text, T} -> {<<"send_text">>, [<<" ">>, arg(T)]};
            V -> {atom_to_binary(V), []}
        end,
    BugArg =
        case {Module, Bug, Verb} of
            {audio_fork, undefined, {send_text, _}} -> [<<" audio_fork">>];
            {audio_fork, undefined, _} -> [];
            {audio_fork, B, _} -> [<<" ">>, B];
            {audio_stream, _, _} -> []
        end,
    [fork_api(Module), <<" ">>, Uuid, <<" ">>, Name, BugArg, Text].

fork_api(audio_fork) -> <<"uuid_audio_fork">>;
fork_api(audio_stream) -> <<"uuid_audio_stream">>.

%% mod_audio_stream names its two classic rates 8k and 16k (the only forms
%% its first releases parse); other rates and mod_audio_fork take the number.
fork_rate(audio_stream, 8000) -> <<"8k">>;
fork_rate(audio_stream, 16000) -> <<"16k">>;
fork_rate(_Module, Rate) when is_integer(Rate) -> integer_to_binary(Rate);
fork_rate(_Module, Rate) -> Rate.

%% mod_audio_fork reads the metadata after the bug name (its default,
%% audio_fork); mod_audio_stream reads it right after the rate.
fork_metadata(audio_fork, Meta) -> [<<"audio_fork ">>, Meta];
fork_metadata(audio_stream, Meta) -> Meta.

%% What a call process sends when its owner dies: stop each fork, then each
%% session recording (in the order given), then kill the channel.
-spec cleanup_cmds(
    binary(),
    [{chappe_esl_call:fork_module(), binary() | undefined}],
    [binary()]
) -> [iodata()].
cleanup_cmds(Uuid, Forks, Recs) ->
    [fork_ctl_cmd(M, Uuid, B, stop) || {M, B} <- Forks] ++
        [record_stop_cmd(Uuid, Path) || Path <- Recs] ++
        [[<<"uuid_kill ">>, Uuid]].

%% The uuid of an outbound connection's channel data.
-spec channel_uuid(chappe_esl_event:event()) -> binary() | undefined.
channel_uuid(Channel) ->
    case chappe_esl_event:header(<<"Unique-ID">>, Channel) of
        undefined -> chappe_esl_event:header(<<"Channel-Unique-ID">>, Channel);
        Uuid -> Uuid
    end.
