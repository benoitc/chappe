%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% chappe_esl_call against the fake FreeSWITCH: as an outbound client
%% connecting to a listener (the dialplan socket application) and as an
%% inbound event socket with a channel.
-module(chappe_esl_call_SUITE).
-behaviour(chappe_esl_handler).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([
    outbound_subscribes/1,
    exec_matches_its_completion/1,
    exec_timeout/1,
    timeout_breaks_running/1,
    timeout_breaks_queued/1,
    raw_timeout_breaks/1,
    args_with_spaces/1,
    raw_exec_interleaved/1,
    raw_exec_long_arg/1,
    inbound_call/1,
    call_ref/1,
    play_and_get_digits/1,
    play_and_get_digits_full/1,
    playback_options/1,
    subscribe_events/1,
    variables_and_audio/1,
    fork_commands/1,
    say_and_speak/1,
    no_expansion/1,
    detection/1,
    dtmf_and_hangup/1,
    helpers/1,
    record_session_stereo/1,
    playback_terminators/1,
    break_commands/1,
    hold_music/1,
    hold_music_fails/1,
    hold_ends_for_commands/1,
    break_queued_playback/1,
    break_targets_request/1,
    break_waits_for_nothing/1,
    break_targets_media/1,
    break_dropped_when_done/1,
    break_all_flushes/1,
    break_count_refuses/1,
    hold_starts_in_order/1,
    hold_break_all_and_hangup/1,
    hold_end_reasons/1,
    record_session_stop_now/1,
    record_beep_opts/1,
    record_options/1,
    audio_stream_commands/1,
    owner_death_cleanup/1,
    owner_death_after_hangup/1,
    owner_death_audio_stream/1,
    connection_closed/1,
    stop_leaves_channel/1,
    api_held_hangup/1,
    api_held_dtmf/1,
    api_held_exec_timeout/1,
    api_held_exec_sent/1,
    api_held_past_send_limit/1,
    api_held_owner_death/1,
    api_held_fork_stop_owner_death/1,
    api_held_replies_in_order/1,
    api_held_connection_closed/1,
    api_helper_killed/1,
    api_helper_quiet/1,
    fork_start_failed/1,
    fork_start_failed_while_running/1,
    call_linger_then_disconnect/1,
    call_disconnect_only/1
]).
-export([handle_channel/3]).
-export([log/2]).

-define(UUID, <<"fake-uuid-1">>).

all() ->
    [
        outbound_subscribes,
        exec_matches_its_completion,
        exec_timeout,
        timeout_breaks_running,
        timeout_breaks_queued,
        raw_timeout_breaks,
        args_with_spaces,
        raw_exec_interleaved,
        raw_exec_long_arg,
        inbound_call,
        call_ref,
        play_and_get_digits,
        play_and_get_digits_full,
        playback_options,
        subscribe_events,
        variables_and_audio,
        fork_commands,
        say_and_speak,
        no_expansion,
        detection,
        dtmf_and_hangup,
        helpers,
        record_session_stereo,
        playback_terminators,
        break_commands,
        hold_music,
        hold_music_fails,
        hold_ends_for_commands,
        break_queued_playback,
        break_targets_request,
        break_waits_for_nothing,
        break_targets_media,
        break_dropped_when_done,
        break_all_flushes,
        break_count_refuses,
        hold_starts_in_order,
        hold_break_all_and_hangup,
        hold_end_reasons,
        record_session_stop_now,
        record_beep_opts,
        record_options,
        audio_stream_commands,
        owner_death_cleanup,
        owner_death_after_hangup,
        owner_death_audio_stream,
        connection_closed,
        stop_leaves_channel,
        api_held_hangup,
        api_held_dtmf,
        api_held_exec_timeout,
        api_held_exec_sent,
        api_held_past_send_limit,
        api_held_owner_death,
        api_held_fork_stop_owner_death,
        api_held_replies_in_order,
        api_held_connection_closed,
        api_helper_killed,
        api_helper_quiet,
        fork_start_failed,
        fork_start_failed_while_running,
        call_linger_then_disconnect,
        call_disconnect_only
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(chappe_esl),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(chappe_esl),
    ok.

%% The handler hands the connection to a call process owned by the test
%% (or the owner it was given) and returns: the connection follows the call
%% process, not the handler.
handle_channel(Conn, _Channel, {TestPid, Owner}) ->
    TestPid ! {call, chappe_esl_call:start(Conn, #{owner => Owner})},
    ok.

%% req: ESL-34
outbound_subscribes(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ?assertMatch(<<"connect", _/binary>>, next_block()),
    ?assertMatch(<<"linger", _/binary>>, next_block()),
    ?assertMatch(<<"myevents plain", _/binary>>, next_block()),
    ?assertEqual(?UUID, chappe_esl_call:uuid(Call)).

%% Two executes in flight, the slow one sent first, plus a completion no
%% request waits for: each request gets its own completion, the stray one
%% reaches the owner.
%% req: ESL-35
exec_matches_its_completion(_Config) ->
    Apps = #{<<"playback">> => #{delay => 300, response => <<"FILE PLAYED">>}},
    {Call, Fake} = outbound(#{apps => Apps}),
    Self = self(),
    spawn(fun() -> Self ! {pb, chappe_esl_call:playback(Call, "a.wav")} end),
    _ = block_with(<<"execute-app-name: playback">>),
    ok = chappe_esl_fake_server:inject(
        Fake,
        chappe_esl_fake_server:plain_event(<<"CHANNEL_EXECUTE_COMPLETE">>, [
            {<<"Unique-ID">>, ?UUID},
            {<<"Application">>, <<"park">>},
            {<<"Application-UUID">>, <<"stray">>}
        ])
    ),
    ?assertEqual(ok, chappe_esl_call:answer(Call)),
    ?assertMatch({complete, <<"park">>, _}, owner_msg_skip_events(Call)),
    receive
        {pb, {ok, Ev}} ->
            ?assertEqual(<<"playback">>, hdr(<<"Application">>, Ev)),
            ?assertEqual(
                <<"FILE PLAYED">>, hdr(<<"Application-Response">>, Ev)
            )
    after 5000 ->
        ct:fail(no_playback_result)
    end.

%% req: ESL-35
exec_timeout(_Config) ->
    {Call, _Fake} = outbound(#{apps => #{<<"park">> => silent}}),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Call, "park", "", #{timeout => 200})
    ),
    ?assertEqual(ok, chappe_esl_call:answer(Call)).

%% A timed out application that is running is broken with uuid_break, and
%% its late completion does not reach the owner.
%% req: ESL-35
timeout_breaks_running(_Config) ->
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => #{delay => 500}}}),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Call, "playback", "long.wav", #{timeout => 200})
    ),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    no_completion(Call, 700).

%% A timed out application still queued is broken once it starts.
%% req: ESL-35
timeout_breaks_queued(_Config) ->
    Spec = #{execute_delay => 500, delay => 700},
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => Spec}}),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Call, "playback", "long.wav", #{timeout => 100})
    ),
    receive
        {fake_server, _, <<"api uuid_break", _/binary>> = Early} ->
            ct:fail({broken_before_start, Early})
    after 200 ->
        ok
    end,
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    no_completion(Call, 700).

%% exec/5 breaks a running application, and flushes the queue when its
%% application has not started yet.
%% req: ESL-35
raw_timeout_breaks(_Config) ->
    Apps = #{
        <<"park">> => #{delay => silent},
        <<"playback">> => #{execute_delay => 5000, delay => silent}
    },
    {ok, Fake, Port} = chappe_esl_fake_server:start(#{
        channel => <<"in-1">>, apps => Apps
    }),
    {ok, Conn} = chappe_esl:connect(#{host => {127, 0, 0, 1}, port => Port}),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Conn, <<"in-1">>, "park", "", #{timeout => 100})
    ),
    ?assertEqual(<<"api uuid_break in-1">>, block_with(<<"uuid_break">>)),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Conn, <<"in-1">>, "playback", "x", #{
            timeout => 100
        })
    ),
    ?assertEqual(<<"api uuid_break in-1 all">>, block_with(<<"uuid_break">>)),
    ok = chappe_esl:close(Conn),
    ok = chappe_esl_fake_server:stop(Fake).

%% Arguments FreeSWITCH splits on spaces are quoted and escaped; playback and
%% stop_record_session take the path as is.
%% req: ESL-37
args_with_spaces(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{}, Owner),
    {ok, _} = chappe_esl_call:record(Call, "/r/my msg.wav", #{max_secs => 5}),
    expect_app(<<"record">>, <<"'/r/my msg.wav' 5">>),
    {ok, _} = chappe_esl_call:record(Call, "/r/it's\\x.wav", #{}),
    expect_app(<<"record">>, <<"/r/it\\'s\\\\x.wav">>),
    {ok, _} = chappe_esl_call:play_and_get_digits(Call, #{
        file => "/s/enter pin.wav", regexp => <<"\\d+">>
    }),
    expect_app(
        <<"play_and_get_digits">>,
        <<"1 1 1 5000 # '/s/enter pin.wav' silence_stream://250 chappe_digits ",
            "\\\\d+ 5000">>
    ),
    {ok, _} = chappe_esl_call:playback(Call, "/s/hello world.wav"),
    expect_app(<<"playback">>, <<"/s/hello world.wav">>),
    ok = chappe_esl_call:record_session(Call, "/r/whole call.wav"),
    expect_app(<<"record_session">>, <<"'/r/whole call.wav'">>),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{
        metadata => <<"{\"a\": 1}">>
    }),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 start ws://x mono 16000 audio_fork ",
            "'{\"a\": 1}'">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    flush_blocks(),
    exit(Owner, kill),
    _ = block_with(<<"uuid_audio_fork fake-uuid-1 stop">>),
    ?assertEqual(
        <<"api uuid_record fake-uuid-1 stop '/r/whole call.wav'">>,
        block_with(<<"uuid_record">>)
    ).

%% exec/5 from the controlling process of an inbound connection: messages
%% that are not its completion stay in the mailbox, in order.
%% req: ESL-35
raw_exec_interleaved(_Config) ->
    Apps = #{<<"playback">> => #{delay => 100}, <<"park">> => silent},
    {ok, Fake, Port} = chappe_esl_fake_server:start(#{
        channel => <<"in-1">>, apps => Apps
    }),
    {ok, Conn} = chappe_esl:connect(#{host => {127, 0, 0, 1}, port => Port}),
    Stray = chappe_esl_fake_server:plain_event(
        <<"CHANNEL_EXECUTE_COMPLETE">>, [
            {<<"Application-UUID">>, <<"other">>}
        ]
    ),
    ok = chappe_esl_fake_server:inject(Fake, Stray),
    {ok, Ev} = chappe_esl_call:exec(Conn, <<"in-1">>, "playback", "b.wav", #{}),
    ?assertEqual(<<"b.wav">>, hdr(<<"Application-Data">>, Ev)),
    receive
        {chappe_esl_event, Conn, E1} ->
            ?assertEqual(<<"other">>, hdr(<<"Application-UUID">>, E1))
    after 1000 ->
        ct:fail(stray_lost)
    end,
    receive
        {chappe_esl_event, Conn, E2} ->
            ?assertEqual(<<"CHANNEL_EXECUTE">>, chappe_esl_event:name(E2))
    after 1000 ->
        ct:fail(execute_event_lost)
    end,
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:exec(Conn, <<"in-1">>, "park", "", #{timeout => 100})
    ),
    ?assertMatch(
        {ok, <<_:36/binary>>},
        chappe_esl_call:exec(Conn, <<"in-1">>, "park", "", #{wait => false})
    ),
    ok = chappe_esl:close(Conn),
    ok = chappe_esl_fake_server:stop(Fake).

%% An argument with a line break travels as a text/plain body.
%% req: ESL-36
raw_exec_long_arg(_Config) ->
    {ok, Fake, Port} = chappe_esl_fake_server:start(#{channel => <<"in-1">>}),
    {ok, Conn} = chappe_esl:connect(#{host => {127, 0, 0, 1}, port => Port}),
    Arg = <<"line one\nline two">>,
    {ok, Ev} = chappe_esl_call:exec(Conn, <<"in-1">>, "speak", Arg, #{}),
    ?assertEqual(<<"speak">>, hdr(<<"Application">>, Ev)),
    Block = block_with(<<"execute-app-name: speak">>),
    ?assert(contains(Block, <<"Content-Type: text/plain">>)),
    ?assert(contains(Block, <<"\n\nline one\nline two">>)),
    ?assertNot(contains(Block, <<"execute-app-arg">>)),
    ok = chappe_esl:close(Conn),
    ok = chappe_esl_fake_server:stop(Fake).

%% Over an inbound connection the call filters on the channel uuid and
%% subscribes to every event.
%% req: ESL-34
inbound_call(_Config) ->
    {ok, Fake, Port} = chappe_esl_fake_server:start(#{channel => <<"in-1">>}),
    {ok, Conn} = chappe_esl:connect(#{host => {127, 0, 0, 1}, port => Port}),
    ?assertEqual(
        {error, {missing_option, uuid}}, chappe_esl_call:start(Conn, #{})
    ),
    {ok, Call} = chappe_esl_call:start(Conn, #{uuid => <<"in-1">>}),
    _ = block_with(<<"filter Unique-ID in-1">>),
    _ = block_with(<<"event plain ALL">>),
    ?assertEqual(ok, chappe_esl_call:answer(Call)),
    ?assert(contains(block_with(<<"answer">>), <<"sendmsg in-1">>)),
    ?assertEqual({ok, <<"+OK">>}, chappe_esl_call:api(Call, "status")),
    ok = chappe_esl_call:stop(Call),
    ok = chappe_esl_fake_server:stop(Fake).

%% A call started with a ref returns it from ref/1 and in every owner
%% message; without one the messages keep their three elements.
call_ref(_Config) ->
    {ok, Fake, Port} = chappe_esl_fake_server:start(#{channel => <<"in-2">>}),
    {ok, Conn} = chappe_esl:connect(#{host => {127, 0, 0, 1}, port => Port}),
    ?assertEqual(
        {error, {bad_option, ref}},
        chappe_esl_call:start(Conn, #{uuid => <<"in-2">>, ref => call})
    ),
    {ok, Call} = chappe_esl_call:start(Conn, #{
        uuid => <<"in-2">>, ref => <<"c-7">>
    }),
    ?assertEqual(<<"c-7">>, chappe_esl_call:ref(Call)),
    ok = chappe_esl_fake_server:dtmf(Fake, <<"3">>),
    %% one message shape with or without a ref; ref/1 gives the ref
    receive
        {chappe_esl_call, Call, {dtmf, <<"3">>}} -> ok;
        {chappe_esl_call, Call, {dtmf, <<"3">>}, _} -> ct:fail(four_tuple)
    after 5000 -> ct:fail(no_message)
    end,
    ok = chappe_esl_call:stop(Call),
    ok = chappe_esl_fake_server:stop(Fake),
    {Call2, _} = outbound(#{}),
    ?assertEqual(undefined, chappe_esl_call:ref(Call2)).

%% req: ESL-37
play_and_get_digits(_Config) ->
    Vars = [{<<"variable_chappe_digits">>, <<"1234">>}],
    {Call, _Fake} = outbound(#{
        apps => #{<<"play_and_get_digits">> => #{vars => Vars}}
    }),
    ?assertEqual(
        {ok, <<"1234">>},
        chappe_esl_call:play_and_get_digits(Call, #{
            file => <<"prompt.wav">>, max => 4, tries => 3
        })
    ),
    Block = block_with(<<"play_and_get_digits">>),
    ?assert(
        contains(
            Block,
            <<"execute-app-arg: 1 4 3 5000 # prompt.wav silence_stream://250 ",
                "chappe_digits [0-9*#]+ 5000">>
        )
    ),
    %% nothing entered: no variable on the completion
    {Call2, _} = outbound(#{}),
    ?assertEqual(
        {ok, <<>>},
        chappe_esl_call:play_and_get_digits(Call2, #{file => <<"p.wav">>})
    ).

%% result => full also reads the terminator and the refused entry.
%% req: ESL-37
play_and_get_digits_full(_Config) ->
    Vars = [
        {<<"variable_pin">>, <<"42">>},
        {<<"variable_read_terminator_used">>, <<"#">>},
        {<<"variable_pin_invalid">>, <<"9">>}
    ],
    {Call, _Fake} = outbound(#{
        apps => #{<<"play_and_get_digits">> => #{vars => Vars}}
    }),
    ?assertEqual(
        {ok, #{digits => <<"42">>, terminator => <<"#">>, invalid => <<"9">>}},
        chappe_esl_call:play_and_get_digits(Call, #{
            file => <<"p.wav">>, var => <<"pin">>, result => full
        })
    ),
    {Call2, _} = outbound(#{}),
    ?assertEqual(
        {ok, #{digits => <<>>, terminator => <<>>, invalid => <<>>}},
        chappe_esl_call:play_and_get_digits(Call2, #{
            file => <<"p.wav">>, result => full
        })
    ).

%% Tone and fax detection subscribe to DETECTED_TONE, start mod_spandsp's
%% detector, and turn its events into {tone, Name} and {fax, detected}; a
%% detector that does not start is an error.
%% req: ESL-37 ESL-38
detection(_Config) ->
    Apps = #{
        <<"spandsp_start_tone_detect">> => #{response => <<"+OK started">>}
    },
    {Call, Fake} = outbound(#{apps => Apps}),
    ok = chappe_esl_call:detect_tones(Call, <<"chappe">>),
    ?assertEqual(
        <<"event plain DETECTED_TONE">>, block_with(<<"event plain">>)
    ),
    expect_app(<<"spandsp_start_tone_detect">>, <<"chappe">>),
    ok = chappe_esl_call:detect_fax(Call, #{tone => ced, timeout => 30}),
    expect_app(
        <<"spandsp_start_fax_detect">>,
        <<"set chappe_fax_detected=true 30 ced">>
    ),
    Inject = fun(Headers) ->
        chappe_esl_fake_server:inject(
            Fake,
            chappe_esl_fake_server:plain_event(
                <<"DETECTED_TONE">>, [{<<"Unique-ID">>, ?UUID} | Headers]
            )
        )
    end,
    ok = Inject([{<<"Detected-Tone">>, <<"BUSY_TONE">>}]),
    ?assertEqual({tone, <<"BUSY_TONE">>}, owner_msg_skip_events(Call)),
    ok = Inject([{<<"Detected-Fax-Tone">>, <<"true">>}]),
    ?assertEqual({fax, detected}, owner_msg_skip_events(Call)),
    ok = chappe_esl_call:stop_detect_tones(Call),
    _ = block_with(<<"execute-app-name: spandsp_stop_tone_detect">>),
    ok = chappe_esl_call:stop_detect_fax(Call),
    _ = block_with(<<"execute-app-name: spandsp_stop_fax_detect">>),
    {Call2, _} = outbound(#{
        apps => #{
            <<"spandsp_start_tone_detect">> => #{
                response => <<"-ERR failed to start tone detector">>
            }
        }
    }),
    ?assertEqual(
        {error, <<"-ERR failed to start tone detector">>},
        chappe_esl_call:detect_tones(Call2, <<"nope">>)
    ),
    [
        ?assertEqual(Err, F())
     || {Err, F} <- [
            {{error, {bad_option, name}}, fun() ->
                chappe_esl_call:detect_tones(Call2, <<"a b">>)
            end},
            {{error, {bad_option, tone}}, fun() ->
                chappe_esl_call:detect_fax(Call2, #{tone => v21})
            end},
            {{error, {bad_option, timeout}}, fun() ->
                chappe_esl_call:detect_fax(Call2, #{timeout => -1})
            end}
        ]
    ].

%% FreeSWITCH expands ${var} and ${api(args)} in every application
%% argument before the application runs (switch_core_session_execute_
%% application, api expansion on unless switch.conf says api-expansion
%% false), so text a typed helper takes is refused when it holds `${':
%% ${system(...)} would run a command on the node. execute/4 stays raw.
no_expansion(_Config) ->
    {Call, _Fake} = outbound(#{}),
    Evil = <<"x ${system(touch /tmp/pwn)}">>,
    Bad = fun(K, R) -> ?assertEqual({error, {bad_option, K}}, R) end,
    Bad(text, chappe_esl_call:speak(Call, Evil, #{})),
    Bad(text, chappe_esl_call:say(Call, Evil, #{})),
    Bad(vars, chappe_esl_call:multiset(Call, #{<<"a">> => Evil})),
    Bad(value, chappe_esl_call:set(Call, <<"a">>, Evil)),
    Bad(value, chappe_esl_call:export(Call, <<"a">>, Evil)),
    Bad(var, chappe_esl_call:set(Call, <<"${a}">>, <<"1">>)),
    Bad(file, chappe_esl_call:playback(Call, <<"/m/${x}.wav">>)),
    Bad(file, chappe_esl_call:play_and_get_digits(Call, #{file => <<"${x}">>})),
    Bad(path, chappe_esl_call:record(Call, <<"/m/${x}.wav">>, #{})),
    Bad(path, chappe_esl_call:record_session(Call, <<"/m/$${x}.wav">>)),
    Bad(digits, chappe_esl_call:send_dtmf(Call, <<"1${x}">>)),
    no_app(500),
    %% a `$' that starts no expansion is plain text
    ok = chappe_esl_call:speak(Call, <<"costs $5">>, #{}),
    expect_app(<<"speak">>, <<"costs $5">>).

%% say builds `<lang> <type> <method> [gender] <text>', speak
%% `[engine|]voice|text'; options that would change how FreeSWITCH splits
%% the argument are refused.
%% req: ESL-37
say_and_speak(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:say(Call, <<"42">>, #{}),
    expect_app(<<"say">>, <<"en number pronounced 42">>),
    ok = chappe_esl_call:say(Call, "2026-11-14 10:00", #{
        language => fr,
        type => current_date,
        method => pronounced,
        gender => feminine
    }),
    expect_app(
        <<"say">>, <<"fr current_date pronounced feminine '2026-11-14 10:00'">>
    ),
    ok = chappe_esl_call:speak(Call, <<"hello | world">>, #{
        engine => <<"flite">>, voice => <<"kal">>
    }),
    expect_app(<<"speak">>, <<"flite|kal|hello | world">>),
    ok = chappe_esl_call:speak(Call, <<"hi">>, #{voice => <<"slt">>}),
    expect_app(<<"speak">>, <<"slt|hi">>),
    ok = chappe_esl_call:speak(Call, <<"plain">>, #{}),
    expect_app(<<"speak">>, <<"plain">>),
    [
        ?assertEqual({error, {bad_option, K}}, chappe_esl_call:say(Call, T, O))
     || {K, T, O} <- [
            {type, <<"1">>, #{type => date}},
            {method, <<"1">>, #{method => loud}},
            {gender, <<"1">>, #{gender => other}},
            {language, <<"1">>, #{language => <<"en us">>}},
            {language, <<"1">>, #{language => 42}},
            {text, <<>>, #{}},
            {text, <<"1\n2">>, #{}}
        ]
    ],
    [
        ?assertEqual(
            {error, {bad_option, K}}, chappe_esl_call:speak(Call, T, O)
        )
     || {K, T, O} <- [
            {text, <<"a|b">>, #{}},
            {text, <<"a|b">>, #{voice => <<"kal">>}},
            {voice, <<"a">>, #{engine => <<"flite">>}},
            {engine, <<"a">>, #{engine => <<"fl|ite">>, voice => <<"k">>}},
            {voice, <<"a">>, #{voice => <<"k l">>}},
            {text, <<"a\r\nb">>, #{}}
        ]
    ].

%% Named forks: the bug name goes after the rate (before the metadata) and
%% after each verb; pause, resume and send_text reach the forks the
%% selection names, in each module's grammar; a stopped fork is no longer
%% tracked; the owner's death stops each fork still running by its name.
%% req: ESL-37 ESL-39
fork_commands(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{}, Owner),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://a", #{
        bugname => <<"left">>, mix => stereo, rate => 8000
    }),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 start ws://a stereo 8000 left">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://b", #{
        bugname => <<"right">>, metadata => <<"{\"a\": 1}">>
    }),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 start ws://b mono 16000 right ",
            "'{\"a\": 1}'">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://c", #{
        module => audio_stream
    }),
    _ = block_with(<<"uuid_audio_stream">>),
    ok = chappe_esl_call:audio_fork_pause(Call, #{bugname => <<"left">>}),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 pause left">>,
        block_with(<<"pause">>)
    ),
    ok = chappe_esl_call:audio_fork_resume(Call, #{module => audio_stream}),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 resume">>,
        block_with(<<"resume">>)
    ),
    ok = chappe_esl_call:audio_fork_send_text(Call, "hi there", #{}),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 send_text left 'hi there'">>,
        block_with(<<"send_text">>)
    ),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 send_text right 'hi there'">>,
        block_with(<<"send_text">>)
    ),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 send_text 'hi there'">>,
        block_with(<<"send_text">>)
    ),
    ok = chappe_esl_call:audio_fork_stop(Call, #{bugname => <<"right">>}),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 stop right">>,
        block_with(<<"stop">>)
    ),
    ?assertEqual(
        {error, not_forking},
        chappe_esl_call:audio_fork_pause(Call, #{bugname => <<"right">>})
    ),
    [
        ?assertEqual(Err, chappe_esl_call:audio_fork_start(Call, "ws://d", O))
     || {Err, O} <- [
            {{error, {bad_option, bugname}}, #{
                module => audio_stream, bugname => <<"x">>
            }},
            {{error, {bad_option, bugname}}, #{bugname => <<"a b">>}},
            {{error, {bad_option, bugname}}, #{bugname => <<"a'b">>}}
        ]
    ],
    ?assertEqual(
        {error, {bad_option, text}},
        chappe_esl_call:audio_fork_send_text(Call, <<"a\nb">>, #{})
    ),
    ?assertEqual(
        {error, {bad_option, select}},
        chappe_esl_call:audio_fork_pause(Call, all)
    ),
    exit(Owner, kill),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 stop left">>,
        block_with(<<"stop">>)
    ),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 stop">>,
        block_with(<<"stop">>)
    ),
    ?assertMatch(
        <<"api uuid_kill fake-uuid-1", _/binary>>, block_with(<<"uuid_kill">>)
    ).

%% multiset picks a delimiter no value contains; getvar and dump read the
%% channel over api; mute and unmute use uuid_audio. Bad input is refused
%% before anything is sent.
%% req: ESL-37
variables_and_audio(_Config) ->
    Dump =
        <<"{\"Unique-ID\": \"fake-uuid-1\", \"variable_a\": \"1\", ",
            "\"variable_b\": \"x|y\"}">>,
    {Call, _Fake} = outbound(#{
        api => #{
            <<"uuid_getvar fake-uuid-1 a">> => <<"1">>,
            <<"uuid_getvar fake-uuid-1 nope">> => <<"_undef_">>,
            <<"uuid_dump fake-uuid-1 json">> => Dump
        }
    }),
    ok = chappe_esl_call:multiset(Call, #{<<"a">> => <<"1">>, "b" => "x y"}),
    expect_app(<<"multiset">>, <<"^^|a=1|b=x y">>),
    ok = chappe_esl_call:multiset(Call, #{<<"b">> => <<"x|y">>}),
    expect_app(<<"multiset">>, <<"^^~b=x|y">>),
    ok = chappe_esl_call:multiset(Call, #{}),
    [
        ?assertEqual(
            {error, {bad_option, vars}}, chappe_esl_call:multiset(Call, V)
        )
     || V <- [
            #{<<"a=b">> => <<"1">>},
            #{<<"a b">> => <<"1">>},
            #{<<"a">> => <<"1\n2">>},
            #{<<"a">> => <<"|~^;#!">>},
            nope
        ]
    ],
    ?assertEqual({ok, <<"1">>}, chappe_esl_call:getvar(Call, <<"a">>)),
    ?assertEqual({ok, undefined}, chappe_esl_call:getvar(Call, "nope")),
    ?assertEqual(
        {error, {bad_option, var}}, chappe_esl_call:getvar(Call, <<"a b">>)
    ),
    ?assertEqual(
        {ok, #{<<"a">> => <<"1">>, <<"b">> => <<"x|y">>}},
        chappe_esl_call:dump(Call)
    ),
    ok = chappe_esl_call:mute(Call, read),
    ?assertEqual(
        <<"api uuid_audio fake-uuid-1 start read mute 1">>,
        block_with(<<"uuid_audio">>)
    ),
    ok = chappe_esl_call:unmute(Call, write),
    ?assertEqual(
        <<"api uuid_audio fake-uuid-1 start write mute 0">>,
        block_with(<<"uuid_audio">>)
    ),
    ?assertEqual(
        {error, {bad_option, direction}}, chappe_esl_call:mute(Call, both)
    ).

%% subscribe/2 adds events with CUSTOM and its subclasses last, and
%% refuses words that would break the command.
%% req: ESL-34
subscribe_events(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:subscribe(Call, [
        {custom, <<"a::b">>}, 'PLAYBACK_START', <<"DETECTED_TONE">>
    ]),
    ?assertEqual(
        <<"event plain PLAYBACK_START DETECTED_TONE CUSTOM a::b">>,
        block_with(<<"event plain">>)
    ),
    ok = chappe_esl_call:subscribe(Call, []),
    [
        ?assertEqual(
            {error, {bad_option, events}}, chappe_esl_call:subscribe(Call, E)
        )
     || E <- [[<<"A B">>], [{custom, <<"x\ny">>}], [<<"CUSTOM">>], [<<>>], [1]]
    ].

%% offset seeks with File@@Samples; limit_secs sets playback_timeout_sec
%% around the playback and clears it after; bad values are refused before
%% anything is sent.
%% req: ESL-37
playback_options(_Config) ->
    {Call, _Fake} = outbound(#{}),
    {ok, _} = chappe_esl_call:playback(Call, "a.wav", #{offset => 8000}),
    expect_app(<<"playback">>, <<"a.wav@@8000">>),
    {ok, _} = chappe_esl_call:playback(Call, "b.wav", #{limit_secs => 3}),
    expect_app(
        <<"multiset">>,
        <<"playback_timeout_sec=3 playback_timeout_as_success=true">>
    ),
    expect_app(<<"playback">>, <<"b.wav">>),
    expect_app(<<"unset">>, <<"playback_timeout_sec">>),
    [
        ?assertEqual(
            {error, {bad_option, K}}, chappe_esl_call:playback(Call, "c", O)
        )
     || {K, O} <- [
            {offset, #{offset => -1}},
            {offset, #{offset => <<"1">>}},
            {limit_secs, #{limit_secs => 1}},
            {limit_secs, #{limit_secs => 2.5}}
        ]
    ].

%% req: ESL-38
dtmf_and_hangup(_Config) ->
    {Call, Fake} = outbound(#{apps => #{<<"park">> => silent}}),
    ok = chappe_esl_fake_server:dtmf(Fake, <<"5">>),
    ?assertEqual({dtmf, <<"5">>}, owner_msg(Call)),
    Self = self(),
    spawn(fun() -> Self ! {park, chappe_esl_call:exec(Call, "park", "")} end),
    _ = block_with(<<"execute-app-name: park">>),
    ?assertMatch({event, _}, owner_msg(Call)),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    ?assertEqual({hangup, <<"NORMAL_CLEARING">>}, owner_msg(Call)),
    {event, Ev} = owner_msg(Call),
    ?assertEqual(<<"CHANNEL_HANGUP_COMPLETE">>, chappe_esl_event:name(Ev)),
    receive
        {park, Result} -> ?assertEqual({error, hangup}, Result)
    after 5000 ->
        ct:fail(park_not_released)
    end,
    ?assertEqual({error, hangup}, chappe_esl_call:answer(Call)),
    ?assertEqual(ok, chappe_esl_call:hangup(Call)).

%% Each helper sends the application and argument FreeSWITCH expects.
%% req: ESL-37
helpers(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:set(Call, "a", "1"),
    expect_app(<<"set">>, <<"a=1">>),
    ok = chappe_esl_call:export(Call, "b", "2"),
    expect_app(<<"export">>, <<"b=2">>),
    ok = chappe_esl_call:send_dtmf(Call, "12#"),
    expect_app(<<"send_dtmf">>, <<"12#">>),
    {ok, _} = chappe_esl_call:record(Call, "/tmp/r.wav", #{max_secs => 5}),
    expect_app(<<"record">>, <<"/tmp/r.wav 5">>),
    ok = chappe_esl_call:record_session(Call, "/tmp/s.wav"),
    expect_app(<<"record_session">>, <<"/tmp/s.wav">>),
    ok = chappe_esl_call:record_session_stop(Call, "/tmp/s.wav"),
    expect_app(<<"stop_record_session">>, <<"/tmp/s.wav">>),
    {ok, AppUuid} = chappe_esl_call:conference(Call, "room1", #{
        flags => [mute, moderator]
    }),
    expect_app(<<"conference">>, <<"room1@default+flags{mute|moderator}">>),
    {complete, <<"conference">>, Ev} = owner_msg_skip_events(Call),
    ?assertEqual(AppUuid, hdr(<<"Application-UUID">>, Ev)),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x/y", #{
        mix => stereo, rate => 8000, metadata => <<"{}">>
    }),
    ?assertMatch(
        <<"api uuid_audio_fork fake-uuid-1 start ws://x/y stereo 8000 audio_fork {}">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    ok = chappe_esl_call:audio_fork_stop(Call),
    ?assertMatch(
        <<"api uuid_audio_fork fake-uuid-1 stop">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    ok = chappe_esl_call:hangup(Call, "USER_BUSY"),
    expect_app(<<"hangup">>, <<"USER_BUSY">>).

%% stereo => true passes RECORD_STEREO to the recording itself (the
%% {var=value} argument after the path), so the caller is on the left and
%% what FreeSWITCH plays on the right, and the channel's variables are
%% left alone; without it (or with false) the command is as before. The
%% recording is still known by its path.
%% req: ESL-37
record_session_stereo(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:record_session(Call, "/tmp/m.wav"),
    ?assertEqual({<<"record_session">>, <<"/tmp/m.wav">>}, next_app()),
    ok = chappe_esl_call:record_session(Call, "/tmp/f.wav", #{stereo => false}),
    ?assertEqual({<<"record_session">>, <<"/tmp/f.wav">>}, next_app()),
    ok = chappe_esl_call:record_session(Call, "/r/st 1.wav", #{stereo => true}),
    ?assertEqual(
        {<<"record_session">>, <<"'/r/st 1.wav' {RECORD_STEREO=true}">>},
        next_app()
    ),
    ok = chappe_esl_call:record_session_stop(Call, "/r/st 1.wav"),
    ?assertEqual({<<"stop_record_session">>, <<"/r/st 1.wav">>}, next_app()),
    ?assertEqual(
        {error, {bad_option, stereo}},
        chappe_esl_call:record_session(Call, "/tmp/x.wav", #{stereo => yes})
    ),
    ?assertEqual(
        {error, {bad_option, path}},
        chappe_esl_call:record_session(Call, "/m/${x}.wav", #{stereo => true})
    ),
    no_app(300).

%% terminators go with that one playback: %[playback_terminators=Keys]
%% before the file makes them variables of that application only, and the
%% completion's playback_terminator_used says which key stopped it.
%% Without them the command is as before, limit_secs and offset included.
%% req: ESL-40
playback_terminators(_Config) ->
    Used = [{<<"variable_playback_terminator_used">>, <<"#">>}],
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => #{vars => Used}}}),
    {ok, Ev} = chappe_esl_call:playback(Call, "/m/a.wav", #{
        terminators => <<"#*">>
    }),
    ?assertEqual(
        {<<"playback">>, <<"%[playback_terminators=#*]/m/a.wav">>}, next_app()
    ),
    ?assertEqual(<<"#">>, hdr(<<"variable_playback_terminator_used">>, Ev)),
    {ok, _} = chappe_esl_call:playback(Call, "/m/b c.wav", #{
        terminators => <<"0123456789ABCD">>, offset => 800
    }),
    ?assertEqual(
        {<<"playback">>,
            <<"%[playback_terminators=0123456789ABCD]/m/b c.wav@@800">>},
        next_app()
    ),
    {ok, _} = chappe_esl_call:playback(Call, "/m/d.wav", #{
        terminators => <<"#">>, limit_secs => 3
    }),
    expect_app(
        <<"multiset">>,
        <<"playback_timeout_sec=3 playback_timeout_as_success=true">>
    ),
    ?assertEqual(
        {<<"playback">>, <<"%[playback_terminators=#]/m/d.wav">>}, next_app()
    ),
    expect_app(<<"unset">>, <<"playback_timeout_sec">>),
    {ok, _} = chappe_esl_call:playback(Call, "/m/e.wav"),
    ?assertEqual({<<"playback">>, <<"/m/e.wav">>}, next_app()),
    {ok, _} = chappe_esl_call:playback(Call, "/m/f.wav", #{offset => 8}),
    ?assertEqual({<<"playback">>, <<"/m/f.wav@@8">>}, next_app()),
    [
        ?assertEqual(
            {error, {bad_option, terminators}},
            chappe_esl_call:playback(Call, "/m/g.wav", #{terminators => T})
        )
     || T <- [<<>>, <<"#,1">>, <<"1]">>, <<"x">>, <<"any">>, 5, "#"]
    ],
    no_app(300).

%% break/1,2 stop what the channel plays (uuid_break), or that and what
%% is queued behind it (uuid_break all).
%% req: ESL-40
break_commands(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:break(Call),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    ok = chappe_esl_call:break(Call, current),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    ok = chappe_esl_call:break(Call, all),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1 all">>, block_with(<<"uuid_break">>)
    ),
    ?assertEqual(
        {error, {bad_option, scope}}, chappe_esl_call:break(Call, both)
    ).

%% hold/2 displaces what the channel sends with the music, an api and no
%% application (uuid_displace <uuid> start <music> 0 l: looped), until
%% unhold/1 stops it (uuid_displace <uuid> stop <music>). Without music it
%% plays the channel's hold_music, silence without one. It needs
%% send_silence_when_idle on the channel (an idle channel writes no frame
%% to displace otherwise). Nothing is set on the channel.
%% req: ESL-41
hold_music(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Var = <<"uuid_getvar fake-uuid-1 hold_music">>,
    {Call, Fake} = outbound(#{
        api => #{Idle => <<"-1">>, Var => <<"local_stream://moh">>}
    }),
    ok = chappe_esl_call:hold(Call, #{}),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 start local_stream://moh 0 l">>,
        block_with(<<"uuid_displace">>)
    ),
    ?assertEqual({error, already_held}, chappe_esl_call:hold(Call, #{})),
    ok = chappe_esl_call:unhold(Call),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 stop local_stream://moh">>,
        block_with(<<"uuid_displace">>)
    ),
    ?assertEqual({error, not_held}, chappe_esl_call:unhold(Call)),
    ok = chappe_esl_call:hold(Call, #{music => <<"/m/moh 1.wav">>}),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 start '/m/moh 1.wav' 0 l">>,
        block_with(<<"uuid_displace">>)
    ),
    ok = chappe_esl_call:unhold(Call),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 stop '/m/moh 1.wav'">>,
        block_with(<<"uuid_displace">>)
    ),
    ok = chappe_esl_fake_server:set_api(Fake, Var, <<"_undef_">>),
    ok = chappe_esl_call:hold(Call, #{}),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 start silence_stream://-1 0 l">>,
        block_with(<<"uuid_displace">>)
    ),
    ok = chappe_esl_call:unhold(Call),
    _ = block_with(<<"uuid_displace">>),
    [
        ?assertEqual(
            {error, {bad_option, music}},
            chappe_esl_call:hold(Call, #{music => M})
        )
     || M <- [
            <<>>,
            <<"/m/${x}.wav">>,
            <<"/m/a\nb.wav">>,
            <<"moh.wav">>,
            <<"/m/noext">>,
            5
        ]
    ],
    ok = chappe_esl_fake_server:set_api(Fake, Var, <<"/m/${x}.wav">>),
    ?assertEqual(
        {error, {bad_option, hold_music}}, chappe_esl_call:hold(Call, #{})
    ),
    %% the idle frames are asked once: a channel that does not set them
    {Call2, _Fake2} = outbound(#{api => #{Idle => <<"_undef_">>}}),
    ?assertEqual(
        {error, {not_set, send_silence_when_idle}},
        chappe_esl_call:hold(Call2, #{music => <<"/m/x.wav">>})
    ),
    ?assertEqual({error, not_held}, chappe_esl_call:unhold(Call2)),
    no_app(200),
    no_displace(100),
    receive
        {fake_server, _, <<"api uuid_setvar", _/binary>> = Set} ->
            ct:fail({channel_changed, Set})
    after 0 -> ok
    end,
    ok = chappe_esl_fake_server:set_api(Fake, Idle, <<"-1">>),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    ?assertEqual({hangup, <<"NORMAL_CLEARING">>}, owner_msg_skip_events(Call)),
    ?assertEqual(
        {error, hangup}, chappe_esl_call:hold(Call, #{music => <<"/m/x.wav">>})
    ).

%% A music FreeSWITCH cannot open is refused at hold/2, with its reason,
%% and the next hold plays.
%% req: ESL-41
hold_music_fails(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Start = <<"uuid_displace fake-uuid-1 start /m/missing.wav 0 l">>,
    {Call, _Fake} = outbound(#{
        api => #{
            Idle => <<"-1">>, Start => <<"-ERR Cannot displace session!\n">>
        }
    }),
    ?assertEqual(
        {error, {music, <<"-ERR Cannot displace session!">>}},
        chappe_esl_call:hold(Call, #{music => <<"/m/missing.wav">>})
    ),
    ?assertEqual({error, not_held}, chappe_esl_call:unhold(Call)),
    ok = chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>}),
    ok = chappe_esl_call:unhold(Call),
    no_unheld(Call, 100).

%% No command waits behind the music: an application sent during a hold
%% (a prompt, a hangup) stops the music first, its displace stop on the
%% wire before the application, and the owner gets {unheld, {exec, App}};
%% stop_play during a hold is an unhold, told as {unheld, stopped}, and
%% breaks nothing. The next hold plays.
%% req: ESL-41
hold_ends_for_commands(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Apps = #{<<"playback">> => #{delay => silent}},
    {Call, _Fake} = outbound(#{apps => Apps, api => #{Idle => <<"-1">>}}),
    Music = <<"/m/song.wav">>,
    Stop = <<"api uuid_displace fake-uuid-1 stop /m/song.wav">>,
    ok = chappe_esl_call:hold(Call, #{music => Music}),
    _ = block_with(<<"uuid_displace fake-uuid-1 start">>),
    Self = self(),
    spawn(fun() -> Self ! {pb, chappe_esl_call:playback(Call, "/m/p.wav")} end),
    ?assertEqual(Stop, next_block_with([<<"uuid_displace">>, <<"sendmsg">>])),
    ?assertEqual({<<"playback">>, <<"/m/p.wav">>}, next_app()),
    ?assertEqual({unheld, {exec, <<"playback">>}}, owner_unheld(Call)),
    ?assertEqual({error, not_held}, chappe_esl_call:unhold(Call)),
    ok = chappe_esl_call:hold(Call, #{music => Music}),
    _ = block_with(<<"uuid_displace fake-uuid-1 start">>),
    ok = chappe_esl_call:break(Call),
    ?assertEqual(Stop, block_with(<<"uuid_displace">>)),
    ?assertEqual({unheld, stopped}, owner_unheld(Call)),
    no_break(300),
    ok = chappe_esl_call:hold(Call, #{music => Music}),
    _ = block_with(<<"uuid_displace fake-uuid-1 start">>),
    %% a hangup goes out at once, with no stop: the music goes with the
    %% channel
    spawn(fun() -> Self ! {hu, chappe_esl_call:hangup(Call)} end),
    ?assertMatch(
        <<"sendmsg", _/binary>>,
        next_block_with([<<"uuid_displace">>, <<"sendmsg">>])
    ),
    ?assertEqual({unheld, hangup}, owner_unheld(Call)),
    no_displace(300).

%% stop_play while the playback it should stop is still queued (sent, not
%% started) breaks it once it starts, not whatever ran before.
%% req: ESL-40
break_queued_playback(_Config) ->
    Spec = #{execute_delay => 400, delay => 600, response => <<"FILE PLAYED">>},
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => Spec}}),
    Self = self(),
    spawn(fun() -> Self ! {pb, chappe_esl_call:playback(Call, "/m/q.wav")} end),
    _ = block_with(<<"execute-app-name: playback">>),
    ok = chappe_esl_call:break(Call),
    no_break(250),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    receive
        {pb, {ok, _}} -> ok
    after 5000 -> ct:fail(no_playback_result)
    end,
    no_break(300).

%% A deferred break is for the request that runs next: a timed out one
%% queued ahead of it, broken when it starts as a cancelled application,
%% does not take it, and the next request is broken too.
%% req: ESL-40
break_targets_request(_Config) ->
    Spec = #{execute_delay => 600, delay => 900, response => <<"FILE PLAYED">>},
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => Spec}}),
    Self = self(),
    spawn(fun() ->
        Self !
            {p0, chappe_esl_call:playback(Call, "/m/p0.wav", #{timeout => 150})}
    end),
    _ = block_with(<<"/m/p0.wav">>),
    spawn(fun() -> Self ! {p1, chappe_esl_call:playback(Call, "/m/p1.wav")} end),
    _ = block_with(<<"/m/p1.wav">>),
    receive
        {p0, {error, timeout}} -> ok
    after 2000 -> ct:fail(no_p0_timeout)
    end,
    ok = chappe_esl_call:break(Call),
    _ = block_with(<<"uuid_break">>),
    _ = block_with(<<"uuid_break">>),
    receive
        {p1, {ok, _}} -> ok
    after 5000 -> ct:fail(no_p1_result)
    end,
    no_break(400).

%% A break that waits for a request to start waits for nothing once no
%% request is left (it completed first, timed out or was refused): it
%% never hits an application that starts later.
%% req: ESL-40
break_waits_for_nothing(_Config) ->
    Spec = #{execute_delay => 600, delay => 200, response => <<"FILE PLAYED">>},
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => Spec}}),
    Self = self(),
    spawn(fun() -> Self ! {pb, chappe_esl_call:playback(Call, "/m/q.wav")} end),
    _ = block_with(<<"execute-app-name: playback">>),
    ok = chappe_esl_call:break(Call),
    receive
        {pb, {ok, _}} -> ok
    after 5000 -> ct:fail(no_playback_result)
    end,
    no_break(900).

%% A deferred break is for the oldest waiting media request (a playback,
%% a recording, a prompt that collects digits), not for a set queued
%% before it.
%% req: ESL-40
break_targets_media(_Config) ->
    Apps = #{
        <<"set">> => #{execute_delay => 300, delay => 350},
        <<"playback">> => #{
            execute_delay => 700, delay => 900, response => <<"FILE PLAYED">>
        }
    },
    {Call, _Fake} = outbound(#{apps => Apps}),
    Self = self(),
    spawn(fun() -> Self ! {set, chappe_esl_call:set(Call, "a", "1")} end),
    _ = block_with(<<"execute-app-name: set">>),
    spawn(fun() -> Self ! {pb, chappe_esl_call:playback(Call, "/m/p.wav")} end),
    _ = block_with(<<"execute-app-name: playback">>),
    ok = chappe_esl_call:break(Call),
    no_break(500),
    _ = block_with(<<"uuid_break">>),
    no_break(300).

%% A deferred break whose target has already ended when its start is seen
%% (its completion is queued behind it) is dropped: it would stop the
%% application after it.
%% req: ESL-40
break_dropped_when_done(_Config) ->
    Spec = #{execute_delay => 300, delay => 300, response => <<"FILE PLAYED">>},
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => Spec}}),
    Self = self(),
    spawn(fun() ->
        Self ! {pb, chappe_esl_call:playback(Call, "/m/short.wav")}
    end),
    _ = block_with(<<"execute-app-name: playback">>),
    ok = chappe_esl_call:break(Call),
    ok = sys:suspend(Call),
    timer:sleep(600),
    ok = sys:resume(Call),
    receive
        {pb, {ok, _}} -> ok
    after 5000 -> ct:fail(no_playback_result)
    end,
    no_break(400).

%% break(all) flushes what is queued: those requests are answered
%% {error, flushed} at once, and a later deferred break is for the next
%% request, not for one of them. A request sent with wait => false is a
%% target too.
%% req: ESL-40
break_all_flushes(_Config) ->
    Apps = #{
        <<"playback">> => #{execute_delay => 400, delay => 700},
        <<"park">> => #{execute_delay => 10000, delay => silent}
    },
    {Call, _Fake} = outbound(#{apps => Apps}),
    Self = self(),
    spawn(fun() ->
        Self !
            {p0, chappe_esl_call:exec(Call, "park", "", #{timeout => infinity})}
    end),
    _ = block_with(<<"execute-app-name: park">>),
    ok = chappe_esl_call:break(Call, all),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1 all">>, block_with(<<"uuid_break">>)
    ),
    receive
        {p0, {error, flushed}} -> ok
    after 2000 -> ct:fail(no_flushed_reply)
    end,
    {ok, _} = chappe_esl_call:exec(Call, "playback", "/m/w.wav", #{
        wait => false
    }),
    _ = block_with(<<"/m/w.wav">>),
    ok = chappe_esl_call:break(Call),
    no_break(250),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ).

%% A playback given the break count it started with is refused, sent
%% nowhere, once a break came since: play/3 on a list stops there.
%% req: ESL-40
break_count_refuses(_Config) ->
    {Call, _Fake} = outbound(#{}),
    N = chappe_esl_call:break_count(Call),
    {ok, _} = chappe_esl_call:playback(Call, "/m/a.wav", #{break_count => N}),
    ?assertEqual({<<"playback">>, <<"/m/a.wav">>}, next_app()),
    ok = chappe_esl_call:break(Call),
    ?assertEqual(N + 1, chappe_esl_call:break_count(Call)),
    ?assertEqual(
        {error, stopped},
        chappe_esl_call:playback(Call, "/m/b.wav", #{break_count => N})
    ),
    no_app(300).

%% Each hold's start is its own: an unhold and a new hold of the same
%% music while the first start is still out go on the wire in order
%% (start, stop, start), and the first start's reply (here a refusal)
%% does not touch the second hold.
%% req: ESL-41
hold_starts_in_order(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Start = <<"uuid_displace fake-uuid-1 start /m/song.wav 0 l">>,
    Refused = <<"-ERR Cannot displace session!\n">>,
    {Call, Fake} = outbound(#{
        api => #{Idle => <<"-1">>, Start => {hold, Refused}}
    }),
    Self = self(),
    spawn(fun() ->
        Self ! {h1, chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>})}
    end),
    ?assertEqual(<<"api ", Start/binary>>, block_with(<<"uuid_displace">>)),
    ok = chappe_esl_fake_server:set_api(Fake, Start, <<"+OK Success\n">>),
    Unhold = spawn_call(fun() -> chappe_esl_call:unhold(Call) end),
    timer:sleep(100),
    Hold2 = spawn_call(fun() ->
        chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>})
    end),
    timer:sleep(100),
    ok = chappe_esl_fake_server:release_api(Fake),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 stop /m/song.wav">>,
        block_with(<<"uuid_displace">>)
    ),
    ?assertEqual(<<"api ", Start/binary>>, block_with(<<"uuid_displace">>)),
    ?assertEqual(ok, result(Unhold)),
    ?assertEqual(ok, result(Hold2)),
    receive
        {h1, H1} ->
            ?assertEqual(
                {error, {music, <<"-ERR Cannot displace session!">>}}, H1
            )
    after 3000 -> ct:fail(no_first_hold_reply)
    end,
    ?assertEqual(
        {error, already_held},
        chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>})
    ),
    ok = chappe_esl_call:unhold(Call),
    ?assertEqual(
        <<"api uuid_displace fake-uuid-1 stop /m/song.wav">>,
        block_with(<<"uuid_displace">>)
    ).

%% break(all) during a hold stops the music and breaks everything else
%% (uuid_break all). A hangup during a hold goes out at once, even while
%% the music's start is still out, and nothing follows it; the owner gets
%% {unheld, hangup}, and unhold/1 then returns hangup.
%% req: ESL-41
hold_break_all_and_hangup(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Start = <<"uuid_displace fake-uuid-1 start /m/song.wav 0 l">>,
    {Call, Fake} = outbound(#{api => #{Idle => <<"-1">>}}),
    ok = chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>}),
    _ = block_with(<<"start /m/song.wav">>),
    ok = chappe_esl_call:break(Call, all),
    ?assertEqual(
        [
            <<"api uuid_break fake-uuid-1 all">>,
            <<"api uuid_displace fake-uuid-1 stop /m/song.wav">>
        ],
        lists:sort([
            next_block_with([<<"uuid_displace">>, <<"uuid_break">>])
         || _ <- [1, 2]
        ])
    ),
    ?assertEqual({unheld, stopped}, owner_unheld(Call)),
    ok = chappe_esl_fake_server:set_api(Fake, Start, {hold, <<"+OK\n">>}),
    spawn(fun() -> chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>}) end),
    _ = block_with(<<"start /m/song.wav">>),
    T0 = erlang:monotonic_time(millisecond),
    spawn(fun() -> chappe_esl_call:hangup(Call) end),
    _ = block_with(<<"execute-app-name: hangup">>),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1000),
    ?assertEqual({unheld, hangup}, owner_unheld(Call)),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    receive
        {chappe_esl_call, Call, {hangup, _}} -> ok
    after 5000 -> ct:fail(no_hangup)
    end,
    ?assertEqual({error, hangup}, chappe_esl_call:unhold(Call)),
    no_displace(1000).

%% The owner hears a hold end once the music's stop ran, with what it
%% found: a music FreeSWITCH no longer had (removed elsewhere) is {unheld,
%% ended}, not the command that came; a far end hanging up while held is
%% {unheld, hangup}.
%% req: ESL-41
hold_end_reasons(_Config) ->
    Idle = <<"uuid_getvar fake-uuid-1 send_silence_when_idle">>,
    Stop = <<"uuid_displace fake-uuid-1 stop /m/song.wav">>,
    {Call, Fake} = outbound(#{
        api => #{
            Idle => <<"-1">>, Stop => <<"-ERR Cannot stop displace session!\n">>
        }
    }),
    ok = chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>}),
    {ok, _} = chappe_esl_call:playback(Call, "/m/p.wav"),
    ?assertEqual({unheld, ended}, owner_unheld(Call)),
    ok = chappe_esl_call:hold(Call, #{music => <<"/m/song.wav">>}),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    ?assertEqual({unheld, hangup}, owner_unheld(Call)),
    ?assertEqual({error, hangup}, chappe_esl_call:unhold(Call)).

spawn_call(Fun) ->
    Self = self(),
    Ref = make_ref(),
    spawn(fun() -> Self ! {Ref, Fun()} end),
    Ref.

result(Ref) ->
    receive
        {Ref, R} -> R
    after 5000 -> ct:fail(no_result)
    end.

%% record_session_stop/3 with now => true stops a session recording with
%% the api (uuid_record stop), at once whatever the channel runs, and the
%% recording is no longer stopped again at the owner's death.
%% req: ESL-39
record_session_stop_now(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{}, Owner),
    ok = chappe_esl_call:record_session(Call, "/r/s 1.wav"),
    _ = block_with(<<"execute-app-name: record_session">>),
    ok = chappe_esl_call:record_session_stop(Call, "/r/s 1.wav", #{now => true}),
    ?assertEqual(
        <<"api uuid_record fake-uuid-1 stop '/r/s 1.wav'">>,
        block_with(<<"uuid_record">>)
    ),
    no_app(200),
    exit(Owner, kill),
    ?assertEqual(
        <<"api uuid_kill fake-uuid-1">>, block_with(<<"api uuid_">>)
    ).

%% The beep runs with the record's timeout and lock; terminators need
%% event-lock, so nothing nests in the playback that reports the key.
%% req: ESL-42
record_beep_opts(_Config) ->
    {Call, _Fake} = outbound(#{apps => #{<<"playback">> => #{delay => silent}}}),
    ?assertEqual(
        {error, timeout},
        chappe_esl_call:record(Call, "/r/x.wav", #{
            beep => true, timeout => 200, lock => false
        })
    ),
    Beep = block_with(<<"execute-app-name: playback">>),
    ?assertNot(contains(Beep, <<"event-lock">>)),
    no_app(300),
    ?assertEqual(
        {error, {bad_option, lock}},
        chappe_esl_call:playback(Call, "/m/a.wav", #{
            terminators => <<"#">>, lock => false
        })
    ).

%% record/3 takes terminators (the keys that end it) and rate (the file's
%% rate), both for that recording only (%[...] before the path), and beep:
%% true plays a short tone first, a file plays that file. Without them the
%% command is as before.
%% req: ESL-42
record_options(_Config) ->
    {Call, _Fake} = outbound(#{
        apps => #{<<"playback">> => #{response => <<"FILE PLAYED">>}}
    }),
    {ok, _} = chappe_esl_call:record(Call, "/r/m.wav", #{
        max_secs => 30, terminators => <<"#">>, rate => 16000
    }),
    ?assertEqual(
        {<<"record">>,
            <<"%[playback_terminators=#,record_sample_rate=16000]/r/m.wav 30">>},
        next_app()
    ),
    {ok, _} = chappe_esl_call:record(Call, "/r/b 1.wav", #{beep => true}),
    ?assertEqual(
        {<<"playback">>, <<"tone_stream://%(500,0,1000)">>}, next_app()
    ),
    ?assertEqual({<<"record">>, <<"'/r/b 1.wav'">>}, next_app()),
    {ok, _} = chappe_esl_call:record(Call, "/r/c.wav", #{
        beep => <<"/s/beep.wav">>, rate => 48000, max_secs => 5
    }),
    ?assertEqual({<<"playback">>, <<"/s/beep.wav">>}, next_app()),
    ?assertEqual(
        {<<"record">>, <<"%[record_sample_rate=48000]/r/c.wav 5">>},
        next_app()
    ),
    {ok, _} = chappe_esl_call:record(Call, "/r/d.wav", #{
        max_secs => 5, beep => false
    }),
    ?assertEqual({<<"record">>, <<"/r/d.wav 5">>}, next_app()),
    [
        ?assertEqual(
            {error, {bad_option, K}},
            chappe_esl_call:record(Call, "/r/e.wav", #{beep => true, K => V})
        )
     || {K, V} <- [
            {terminators, <<"x">>},
            {terminators, <<>>},
            {rate, 9000},
            {rate, <<"16000">>},
            {beep, <<"/s/${x}.wav">>},
            {beep, 1}
        ]
    ],
    no_app(300),
    {Call2, _Fake2} = outbound(#{
        apps => #{<<"playback">> => #{response => <<"FILE NOT FOUND">>}}
    }),
    ?assertEqual(
        {error, {beep, <<"FILE NOT FOUND">>}},
        chappe_esl_call:record(Call2, "/r/f.wav", #{beep => <<"/s/no.wav">>})
    ),
    ?assertEqual({<<"playback">>, <<"/s/no.wav">>}, next_app()),
    no_app(300).

%% module => audio_stream speaks mod_audio_stream: 8000 and 16000 as 8k and
%% 16k, metadata right after the rate, and its own stop. module =>
%% audio_fork is the default grammar; another module is refused.
%% req: ESL-37
audio_stream_commands(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x/y", #{
        module => audio_stream,
        mix => stereo,
        rate => 8000,
        metadata => <<"{}">>
    }),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 start ws://x/y stereo 8k {}">>,
        block_with(<<"uuid_audio_stream">>)
    ),
    ok = chappe_esl_call:audio_fork_stop(Call),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 stop">>,
        block_with(<<"uuid_audio_stream">>)
    ),
    ok = chappe_esl_call:audio_fork_start(Call, "wss://a", #{
        module => audio_stream, metadata => <<"{\"a\": 1}">>
    }),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 start wss://a mono 16k ",
            "'{\"a\": 1}'">>,
        block_with(<<"uuid_audio_stream">>)
    ),
    ok = chappe_esl_call:audio_fork_start(Call, "wss://b", #{
        module => audio_stream, rate => 24000
    }),
    ?assertEqual(
        <<"api uuid_audio_stream fake-uuid-1 start wss://b mono 24000">>,
        block_with(<<"uuid_audio_stream">>)
    ),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://c", #{
        module => audio_fork
    }),
    ?assertEqual(
        <<"api uuid_audio_fork fake-uuid-1 start ws://c mono 16000">>,
        block_with(<<"uuid_audio_fork">>)
    ),
    ?assertEqual(
        {error, {bad_option, module}},
        chappe_esl_call:audio_fork_start(Call, "ws://d", #{module => fork})
    ).

%% The owner dies: the fork and the session recording stop, then the
%% channel is killed, and the call process and connection end.
%% req: ESL-39
owner_death_cleanup(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{}, Owner),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{}),
    ok = chappe_esl_call:record_session(Call, "/tmp/s1.wav"),
    ok = chappe_esl_call:record_session(Call, "/tmp/s2.wav"),
    flush_blocks(),
    Mon = monitor(process, Call),
    exit(Owner, kill),
    ?assertEqual(
        [
            <<"api uuid_audio_fork fake-uuid-1 stop">>,
            <<"api uuid_record fake-uuid-1 stop /tmp/s1.wav">>,
            <<"api uuid_record fake-uuid-1 stop /tmp/s2.wav">>,
            <<"api uuid_kill fake-uuid-1">>
        ],
        [next_block() || _ <- lists:seq(1, 4)]
    ),
    receive
        {'DOWN', Mon, process, Call, normal} -> ok
    after 5000 ->
        ct:fail(call_not_stopped)
    end.

%% A mod_audio_stream fork is stopped with its own command before the kill.
%% req: ESL-39
owner_death_audio_stream(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{}, Owner),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{
        module => audio_stream
    }),
    flush_blocks(),
    exit(Owner, kill),
    ?assertEqual(
        [
            <<"api uuid_audio_stream fake-uuid-1 stop">>,
            <<"api uuid_kill fake-uuid-1">>
        ],
        [next_block() || _ <- lists:seq(1, 2)]
    ).

%% After the hangup there is nothing left to kill.
%% req: ESL-39
owner_death_after_hangup(_Config) ->
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, Fake} = outbound(#{}, Owner),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    %% the call has seen the hangup once a later request is refused
    ok = wait(fun() -> chappe_esl_call:answer(Call) =:= {error, hangup} end),
    flush_blocks(),
    Mon = monitor(process, Call),
    exit(Owner, kill),
    receive
        {'DOWN', Mon, process, Call, normal} -> ok
    after 5000 ->
        ct:fail(call_not_stopped)
    end,
    receive
        {fake_server, _, Block} -> ct:fail({unexpected, Block})
    after 200 ->
        ok
    end.

%% req: ESL-38
connection_closed(_Config) ->
    {Call, Fake} = outbound(#{apps => #{<<"park">> => silent}}),
    Self = self(),
    spawn(fun() -> Self ! {park, chappe_esl_call:exec(Call, "park", "")} end),
    _ = block_with(<<"execute-app-name: park">>),
    ok = chappe_esl_fake_server:drop(Fake),
    ?assertEqual(closed, owner_msg_skip_events(Call)),
    receive
        {park, Result} -> ?assertEqual({error, closed}, Result)
    after 5000 ->
        ct:fail(park_not_released)
    end,
    ?assertEqual({error, closed}, chappe_esl_call:answer(Call)).

%% stop/1 releases the channel: no cleanup commands.
stop_leaves_channel(_Config) ->
    {Call, _Fake} = outbound(#{}),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{}),
    flush_blocks(),
    ok = chappe_esl_call:stop(Call),
    ?assertNot(is_process_alive(Call)),
    receive
        {fake_server, _, Block} -> ct:fail({unexpected, Block})
    after 200 ->
        ok
    end.

%% While an api reply is withheld the call process still handles events:
%% this is about the process, the fake sends events a real node would hold
%% back during a synchronous api.
%% req: ESL-38
api_held_hangup(_Config) ->
    {Call, Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK late">>}}}),
    held_api(Call, <<"slow">>),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    ?assertEqual({hangup, <<"NORMAL_CLEARING">>}, owner_msg_soon(Call)),
    responsive(Call),
    ok = chappe_esl_fake_server:release_api(Fake),
    ?assertEqual({ok, <<"+OK late">>}, api_result()).

%% req: ESL-38
api_held_dtmf(_Config) ->
    {Call, Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK">>}}}),
    held_api(Call, <<"slow">>),
    ok = chappe_esl_fake_server:dtmf(Fake, <<"7">>),
    ?assertEqual({dtmf, <<"7">>}, owner_msg_soon(Call)).

%% The exec timer fires, and its uuid_break, queued behind the withheld
%% reply, does not stop the process either.
%% req: ESL-35
api_held_exec_timeout(_Config) ->
    {Call, _Fake} = outbound(#{
        apps => #{<<"park">> => silent},
        api => #{<<"slow">> => {hold, <<"+OK">>}}
    }),
    Self = self(),
    spawn(fun() ->
        Self ! {park, chappe_esl_call:exec(Call, "park", "", #{timeout => 300})}
    end),
    _ = block_with(<<"execute-app-name: park">>),
    held_api(Call, <<"slow">>),
    receive
        {park, Result} -> ?assertEqual({error, timeout}, Result)
    after 2000 ->
        ct:fail(exec_timeout_not_handled)
    end,
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    responsive(Call).

%% An exec sent behind the withheld reply waits for its own sendmsg reply
%% outside the process, and still times out.
%% req: ESL-35
api_held_exec_sent(_Config) ->
    {Call, Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK">>}}}),
    held_api(Call, <<"slow">>),
    Self = self(),
    spawn(fun() ->
        Self !
            {answer,
                chappe_esl_call:exec(Call, "answer", "", #{timeout => 300})}
    end),
    _ = block_with(<<"execute-app-name: answer">>),
    responsive(Call),
    receive
        {answer, Result} -> ?assertEqual({error, timeout}, Result)
    after 2000 ->
        ct:fail(exec_timeout_not_handled)
    end,
    ok = chappe_esl_fake_server:release_api(Fake),
    ?assertEqual({ok, <<"+OK">>}, api_result()),
    no_completion(Call, 200).

%% A slow api holds two sendmsg past their 10 s reply limit. They are still
%% queued and will run, so each exec's own timeout rules: the one without a
%% timeout keeps waiting and gets its completion, the one that timed out is
%% broken when it starts and its completion is dropped.
%% req: ESL-35
api_held_past_send_limit(_Config) ->
    {Call, Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK">>}}}),
    held_api(Call, <<"slow">>),
    Self = self(),
    spawn(fun() ->
        Opts = #{timeout => infinity},
        Self ! {long, chappe_esl_call:exec(Call, "playback", "a.wav", Opts)}
    end),
    _ = block_with(<<"execute-app-name: playback">>),
    spawn(fun() ->
        Opts = #{timeout => 11000},
        Self ! {timed, chappe_esl_call:exec(Call, "record", "b.wav", Opts)}
    end),
    _ = block_with(<<"execute-app-name: record">>),
    receive
        {long, Early} -> ct:fail({failed_at_send_limit, Early})
    after 10500 ->
        ok
    end,
    responsive(Call),
    receive
        {timed, Timed} -> ?assertEqual({error, timeout}, Timed)
    after 2000 ->
        ct:fail(exec_timeout_not_handled)
    end,
    ok = chappe_esl_fake_server:release_api(Fake),
    ?assertEqual(
        <<"api uuid_break fake-uuid-1">>, block_with(<<"uuid_break">>)
    ),
    receive
        {long, {ok, Ev}} ->
            ?assertEqual(<<"playback">>, hdr(<<"Application">>, Ev))
    after 2000 ->
        ct:fail(no_completion_for_long_exec)
    end,
    no_completion(Call, 300).

%% The owner dies with a fork start unanswered: the fork is stopped, the
%% channel killed, the waiting caller released, and the process is gone
%% within the cleanup bound of each command (2 s).
%% req: ESL-39
api_held_owner_death(_Config) ->
    Start = <<"uuid_audio_fork fake-uuid-1 start ws://x mono 16000">>,
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{api => #{Start => {hold, <<"+OK">>}}}, Owner),
    Self = self(),
    spawn(fun() ->
        Self ! {api, chappe_esl_call:audio_fork_start(Call, "ws://x", #{})}
    end),
    _ = block_with(<<"api ", Start/binary>>),
    Mon = monitor(process, Call),
    T0 = erlang:monotonic_time(millisecond),
    exit(Owner, kill),
    ?assertEqual(
        [
            <<"api uuid_audio_fork fake-uuid-1 stop">>,
            <<"api uuid_kill fake-uuid-1">>
        ],
        [next_block() || _ <- lists:seq(1, 2)]
    ),
    receive
        {'DOWN', Mon, process, Call, normal} -> ok
    after 6000 ->
        ct:fail(call_not_stopped)
    end,
    ?assert(erlang:monotonic_time(millisecond) - T0 < 5000),
    ?assertEqual({error, closed}, api_result()).

%% The owner dies during a withheld fork stop: its stop went out once, and
%% the kill follows.
%% req: ESL-39
api_held_fork_stop_owner_death(_Config) ->
    Stop = <<"uuid_audio_fork fake-uuid-1 stop">>,
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{api => #{Stop => {hold, <<"+OK">>}}}, Owner),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{}),
    flush_blocks(),
    Self = self(),
    spawn(fun() -> Self ! {api, chappe_esl_call:audio_fork_stop(Call)} end),
    ?assertEqual(<<"api ", Stop/binary>>, next_block()),
    exit(Owner, kill),
    ?assertEqual(<<"api uuid_kill fake-uuid-1">>, next_block()),
    ?assertEqual({error, closed}, api_result()).

%% Requests behind the withheld reply stay unanswered until it comes, and
%% each caller gets its own reply.
%% req: ESL-37
api_held_replies_in_order(_Config) ->
    {Call, Fake} = outbound(#{
        api => #{
            <<"first">> => {hold, <<"+OK first">>},
            <<"second">> => <<"+OK second">>
        }
    }),
    Self = self(),
    Run = fun(Tag, Fun) -> spawn(fun() -> Self ! {Tag, Fun()} end) end,
    Run(first, fun() -> chappe_esl_call:api(Call, <<"first">>) end),
    _ = block_with(<<"api first">>),
    Run(second, fun() -> chappe_esl_call:api(Call, <<"second">>) end),
    _ = block_with(<<"api second">>),
    Run(nowait, fun() ->
        chappe_esl_call:exec(Call, "set", "a=1", #{wait => false})
    end),
    _ = block_with(<<"execute-app-name: set">>),
    responsive(Call),
    receive
        {Tag, Early} when Tag =:= first; Tag =:= second; Tag =:= nowait ->
            ct:fail({answered_early, Tag, Early})
    after 200 ->
        ok
    end,
    ok = chappe_esl_fake_server:release_api(Fake),
    receive
        {first, First} -> ?assertEqual({ok, <<"+OK first">>}, First)
    after 2000 ->
        ct:fail(no_first_reply)
    end,
    receive
        {second, Second} -> ?assertEqual({ok, <<"+OK second">>}, Second)
    after 2000 ->
        ct:fail(no_second_reply)
    end,
    receive
        {nowait, Nowait} -> ?assertMatch({ok, <<_:36/binary>>}, Nowait)
    after 2000 ->
        ct:fail(no_nowait_reply)
    end.

%% req: ESL-38
api_held_connection_closed(_Config) ->
    {Call, Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK">>}}}),
    held_api(Call, <<"slow">>),
    ok = chappe_esl_fake_server:drop(Fake),
    ?assertEqual(closed, owner_msg_soon(Call)),
    ?assertEqual({error, closed}, api_result()).

%% A helper that dies abnormally answers its caller {error, closed}, and
%% the call goes on.
api_helper_killed(_Config) ->
    {Call, _Fake} = outbound(#{api => #{<<"slow">> => {hold, <<"+OK">>}}}),
    held_api(Call, <<"slow">>),
    {monitors, Mons} = process_info(Call, monitors),
    [Helper] = [
        P
     || {process, P} <- Mons,
        P =/= self(),
        process_info(P, initial_call) =:= {initial_call, {erlang, apply, 2}}
    ],
    exit(Helper, kill),
    ?assertEqual({error, closed}, api_result()),
    responsive(Call).

%% A helper exits with its result: that is no crash, nothing gets logged. A
%% crash at the end shows the capture works.
api_helper_quiet(_Config) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{
        level => warning, config => self()
    }),
    try
        {Call, _Fake} = outbound(#{api => #{<<"bad">> => <<"-ERR bad">>}}),
        ?assertEqual({ok, <<"+OK">>}, chappe_esl_call:api(Call, "status")),
        ?assertMatch({error, _}, chappe_esl_call:api(Call, "bad")),
        ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{}),
        ok = chappe_esl_call:audio_fork_stop(Call),
        ok = chappe_esl_call:answer(Call),
        receive
            {logged, Logged} -> ct:fail({logged, Logged})
        after 300 ->
            ok
        end,
        spawn(fun() -> error(control_crash) end),
        receive
            {logged, _} -> ok
        after 2000 ->
            ct:fail(capture_sees_nothing)
        end
    after
        ok = logger:remove_handler(?MODULE)
    end.

log(#{msg := Msg}, #{config := Pid}) ->
    Pid ! {logged, Msg},
    ok.

%% A fork that failed to start is not stopped at the owner's death.
%% req: ESL-39
fork_start_failed(_Config) ->
    Start = <<"uuid_audio_fork fake-uuid-1 start ws://x mono 16000">>,
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{api => #{Start => <<"-ERR no">>}}, Owner),
    ?assertMatch(
        {error, _}, chappe_esl_call:audio_fork_start(Call, "ws://x", #{})
    ),
    flush_blocks(),
    exit(Owner, kill),
    ?assertEqual(<<"api uuid_kill fake-uuid-1">>, next_block()).

%% A second start refused while the first fork runs does not forget it.
%% req: ESL-39
fork_start_failed_while_running(_Config) ->
    Second = <<"uuid_audio_fork fake-uuid-1 start ws://y mono 16000">>,
    Owner = spawn(fun() -> receive
        after infinity -> ok
        end end),
    {Call, _Fake} = outbound(#{api => #{Second => <<"-ERR busy">>}}, Owner),
    ok = chappe_esl_call:audio_fork_start(Call, "ws://x", #{}),
    ?assertMatch(
        {error, _}, chappe_esl_call:audio_fork_start(Call, "ws://y", #{})
    ),
    flush_blocks(),
    exit(Owner, kill),
    ?assertEqual(<<"api uuid_audio_fork fake-uuid-1 stop">>, next_block()),
    ?assertEqual(<<"api uuid_kill fake-uuid-1">>, next_block()).

%% The channel hung up with the socket lingering: the owner hears linger,
%% the final events still follow, then disconnect, and closed only when the
%% socket goes.
%% req: ESL-38
call_linger_then_disconnect(_Config) ->
    {Call, Fake} = outbound(#{}),
    Mon = monitor(process, Call),
    ok = chappe_esl_fake_server:hangup(Fake, <<"NORMAL_CLEARING">>),
    ?assertEqual({hangup, <<"NORMAL_CLEARING">>}, owner_msg_soon(Call)),
    ok = chappe_esl_fake_server:inject(Fake, notice(<<"linger">>)),
    ?assertEqual(linger, owner_msg_soon(Call)),
    ok = chappe_esl_fake_server:inject(
        Fake, chappe_esl_fake_server:plain_event(<<"CUSTOM">>, [])
    ),
    {event, Ev} = owner_msg(Call),
    ?assertEqual(<<"CUSTOM">>, chappe_esl_event:name(Ev)),
    ok = chappe_esl_fake_server:inject(Fake, notice(<<"disconnect">>)),
    ?assertEqual(disconnect, owner_msg(Call)),
    responsive(Call),
    ok = chappe_esl_fake_server:drop(Fake),
    ?assertEqual(closed, owner_msg(Call)),
    receive
        {'DOWN', Mon, process, Call, normal} -> ok
    after 2000 ->
        ct:fail(call_not_stopped)
    end.

%% Without a lingering socket the notice comes alone, and does not fail the
%% requests in flight: closed does.
%% req: ESL-38
call_disconnect_only(_Config) ->
    {Call, Fake} = outbound(#{apps => #{<<"park">> => silent}}),
    Self = self(),
    spawn(fun() -> Self ! {park, chappe_esl_call:exec(Call, "park", "")} end),
    _ = block_with(<<"execute-app-name: park">>),
    ok = chappe_esl_fake_server:inject(Fake, notice(<<"disconnect">>)),
    ?assertEqual(disconnect, owner_msg_soon(Call)),
    receive
        {park, Early} -> ct:fail({released_early, Early})
    after 100 ->
        ok
    end,
    ok = chappe_esl_fake_server:drop(Fake),
    ?assertEqual(closed, owner_msg_soon(Call)),
    receive
        {park, Result} -> ?assertEqual({error, closed}, Result)
    after 2000 ->
        ct:fail(park_not_released)
    end.

%% helpers

%% A text/disconnect-notice as FreeSWITCH sends it, with its
%% Content-Disposition.
notice(Disposition) ->
    Body = <<"Disconnected, goodbye.\n">>,
    [
        <<"Content-Type: text/disconnect-notice\nContent-Disposition: ">>,
        Disposition,
        <<"\nContent-Length: ">>,
        integer_to_binary(byte_size(Body)),
        <<"\n\n">>,
        Body
    ].

%% Send Cmd from another process, and return once the fake got it. The
%% result comes back through api_result/0.
held_api(Call, Cmd) ->
    Self = self(),
    spawn(fun() -> Self ! {api, chappe_esl_call:api(Call, Cmd)} end),
    _ = block_with(<<"api ", Cmd/binary>>),
    ok.

api_result() ->
    receive
        {api, Result} -> Result
    after 5000 ->
        ct:fail(no_api_result)
    end.

%% The call process answers now, whatever the connection is waiting for.
responsive(Call) ->
    ?assertEqual(?UUID, gen_server:call(Call, uuid, 500)).

owner_msg_soon(Call) ->
    receive
        {chappe_esl_call, Call, {event, _}} -> owner_msg_soon(Call);
        {chappe_esl_call, Call, Msg} -> Msg
    after 2000 ->
        ct:fail(no_owner_msg)
    end.

outbound(FakeOpts) ->
    outbound(FakeOpts, self()).

outbound(FakeOpts, Owner) ->
    Port = pick_port(),
    {ok, _} = chappe_esl:start_listener(Port, ?MODULE, {self(), Owner}),
    {ok, Fake} = chappe_esl_fake_server:start_outbound(Port, FakeOpts),
    receive
        {call, {ok, Call}} ->
            ok = chappe_esl:stop_listener(Port),
            {Call, Fake};
        {call, Error} ->
            ct:fail({call_start, Error})
    after 5000 ->
        ct:fail(no_call)
    end.

pick_port() ->
    {ok, L} = gen_tcp:listen(0, [{reuseaddr, true}]),
    {ok, P} = inet:port(L),
    gen_tcp:close(L),
    P.

next_block() ->
    receive
        {fake_server, _, Block} -> Block
    after 5000 ->
        ct:fail(no_block)
    end.

%% The next block containing Needle, skipping the others.
block_with(Needle) ->
    Block = next_block(),
    case contains(Block, Needle) of
        true -> Block;
        false -> block_with(Needle)
    end.

%% No execute reaches the fake within Ms.
no_app(Ms) ->
    receive
        {fake_server, _, B} when is_binary(B) ->
            case contains(B, <<"execute-app-name">>) of
                true -> ct:fail({sent, B});
                false -> no_app(Ms)
            end;
        {fake_server, _, _} ->
            no_app(Ms)
    after Ms -> ok
    end.

flush_blocks() ->
    receive
        {fake_server, _, _} -> flush_blocks()
    after 100 ->
        ok
    end.

%% The next execute's application and argument.
next_app() ->
    Block = block_with(<<"execute-app-name: ">>),
    {
        block_hdr(<<"execute-app-name: ">>, Block),
        block_hdr(<<"execute-app-arg: ">>, Block)
    }.

block_hdr(Name, Block) ->
    [_, Rest] = binary:split(Block, Name),
    hd(binary:split(Rest, <<"\n">>)).

expect_app(App, Arg) ->
    Block = block_with(<<"execute-app-name: ", App/binary, "\n">>),
    ?assert(contains(Block, <<"execute-app-arg: ", Arg/binary>>)),
    ?assert(contains(Block, <<"Event-UUID: ">>)),
    ?assert(contains(Block, <<"event-lock: true">>)).

%% The next {unheld, Why} the owner gets, skipping events and digits.
owner_unheld(Call) ->
    receive
        {chappe_esl_call, Call, {unheld, _} = Msg} -> Msg
    after 5000 ->
        ct:fail(no_unheld)
    end.

no_unheld(Call, Ms) ->
    receive
        {chappe_esl_call, Call, {unheld, _} = Msg} -> ct:fail({unheld, Msg})
    after Ms -> ok
    end.

%% No uuid_displace reaches the fake within Ms.
no_displace(Ms) ->
    receive
        {fake_server, _, <<"api uuid_displace", _/binary>> = B} ->
            ct:fail({unexpected_displace, B})
    after Ms -> ok
    end.

%% The next block holding one of Needles, skipping the others.
next_block_with(Needles) ->
    Block = next_block(),
    case lists:any(fun(N) -> contains(Block, N) end, Needles) of
        true -> Block;
        false -> next_block_with(Needles)
    end.

%% No uuid_break reaches the fake within Ms.
no_break(Ms) ->
    receive
        {fake_server, _, <<"api uuid_break", _/binary>> = B} ->
            ct:fail({unexpected_break, B})
    after Ms -> ok
    end.

%% No completion reaches the owner within Ms.
no_completion(Call, Ms) ->
    receive
        {chappe_esl_call, Call, {complete, _, _} = Msg} ->
            ct:fail({leaked, Msg})
    after Ms ->
        ok
    end.

owner_msg(Call) ->
    receive
        {chappe_esl_call, Call, Msg} -> Msg
    after 5000 ->
        ct:fail(no_owner_msg)
    end.

%% The next owner message that is not a plain event.
owner_msg_skip_events(Call) ->
    case owner_msg(Call) of
        {event, _} -> owner_msg_skip_events(Call);
        Msg -> Msg
    end.

hdr(Key, Ev) ->
    chappe_esl_event:header(Key, Ev).

contains(Haystack, Needle) ->
    binary:match(Haystack, Needle) =/= nomatch.

wait(Fun) ->
    wait(Fun, 100).

wait(_Fun, 0) ->
    ct:fail(wait_timeout);
wait(Fun, N) ->
    case Fun() of
        true ->
            ok;
        false ->
            timer:sleep(20),
            wait(Fun, N - 1)
    end.
