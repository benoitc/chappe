%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
-module(chappe_mrf_ep_native_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(F, chappe_mrf_fake).

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([
    connect_default_native/1,
    play_sources_and_events/1,
    play_barge_in_and_stop/1,
    dtmf_rx_and_tx/1,
    play_collect_end_to_end/1,
    record_store_and_file/1,
    record_session_stereo/1,
    speak_tts_oneshot_and_stream/1,
    echo_mute_and_tap/1,
    hold_and_unhold/1,
    create_endpoint_bridge_and_conf/1,
    wideband_and_fullband/1,
    native_advertise_sdp/1,
    detect_tones_native_french/1,
    detect_fax_native_cng/1,
    v18_native_french_minitel/1,
    unsupported_fs_verbs/1
]).

all() ->
    [
        connect_default_native,
        play_sources_and_events,
        play_barge_in_and_stop,
        dtmf_rx_and_tx,
        play_collect_end_to_end,
        record_store_and_file,
        record_session_stereo,
        speak_tts_oneshot_and_stream,
        echo_mute_and_tap,
        hold_and_unhold,
        create_endpoint_bridge_and_conf,
        wideband_and_fullband,
        native_advertise_sdp,
        detect_tones_native_french,
        detect_fax_native_cng,
        v18_native_french_minitel,
        unsupported_fs_verbs
    ].

init_per_suite(Config) ->
    application:set_env(chappe_sip, engine_mod, chappe_sip_nif, [
        {persistent, true}
    ]),
    {ok, _} = application:ensure_all_started(chappe_mrf),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(chappe_mrf),
    _ = application:stop(chappe_esl),
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

init_per_testcase(_Case, Config) ->
    EP = ?F:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    ok = chappe_mrf:start(#{}),
    Rtpe = ?F:rtpe_start(self()),
    Dir = filename:join(?config(priv_dir, Config), integer_to_list(EP)),
    ok = chappe_audio_store:configure(#{dir => Dir}),
    [{ep, EP}, {rtpe, Rtpe}, {rec_dir, Dir} | Config].

end_per_testcase(_Case, Config) ->
    _ = [chappe_mrf_conf:stop(C) || {_, C} <- chappe_mrf:conferences()],
    _ = application:unset_env(chappe_mrf, endpoint_backend),
    _ = application:unset_env(chappe_mrf, tts),
    _ = application:unset_env(chappe_mrf, native_ip),
    _ = application:unset_env(chappe_mrf, native_advertise),
    _ = application:unset_env(chappe_mrf, native_ports),
    ?F:rtpe_stop(?config(rtpe, Config)),
    _ = chappe_sip:stop(),
    _ = chappe_sip_engine:reset_routes(),
    ok.

%% ---- helpers ----

ivr(Config) ->
    ivr(Config, #{}).

ivr(_Config, Extra) ->
    Test = self(),
    ok = chappe_sip:invite(fun(Req, Res) ->
        Opts = maps:merge(#{notify => Test}, Extra),
        case chappe_mrf:connect_caller(Req, Res, Opts) of
            {ok, Ep, B2b} ->
                Test ! {connected, Ep, B2b, self()},
                owner_loop(Test);
            Err ->
                Test ! {connect_failed, Err}
        end
    end).

owner_loop(Test) ->
    receive
        {chappe_mrf, _, _} = M ->
            Test ! {owner, M},
            owner_loop(Test);
        stop ->
            ok
    end.

call_in(Config) ->
    call_in(Config, #{}).

call_in(Config, UaOpts) ->
    Ua = ?F:ua_call(?config(ep, Config), UaOpts),
    {Ep, B2b, Owner} =
        receive
            {connected, E, B, O} -> {E, B, O}
        after 10000 -> ct:fail(no_connect)
        end,
    {ok, 200} = ua_final(Ua),
    {Ua, Ep, B2b, Owner}.

ua_final(Ua) ->
    receive
        {ua, Ua, {final, Status, _}} -> {ok, Status}
    after 10000 -> ct:fail(no_final)
    end.

expect_owner(Ep, Match) ->
    receive
        {owner, {chappe_mrf, Ep, Ev}} ->
            case Match(Ev) of
                true -> Ev;
                false -> expect_owner(Ep, Match)
            end
    after 5000 -> ct:fail(no_owner_event)
    end.

pcm_tone(Rate, Ms) ->
    {ok, Tone} = chappe_audio_tone:new(
        #{freqs => [440], on_ms => Ms, off_ms => 0, repeat => 1}, Rate
    ),
    {ok, Pcm, _} = chappe_audio_tone:next((Rate * Ms) div 1000, Tone),
    Pcm.

wav_bytes(Rate, Ms) ->
    Pcm = pcm_tone(Rate, Ms),
    Hdr = chappe_audio_wav:header(Rate, 1, byte_size(Pcm)),
    <<Hdr/binary, Pcm/binary>>.

%% ---- test cases ----

%% With no FreeSWITCH ESL nodes configured, connect_caller/3 and
%% create_endpoint/1 choose the native backend by default.
connect_default_native(Config) ->
    ivr(Config, #{call_ref => <<"ref-native-1">>}),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Info = chappe_mrf:info(Ep),
    ?assertEqual(native, maps:get(backend, Info)),
    ?assertEqual(ready, maps:get(state, Info)),
    ?assertEqual(<<"ref-native-1">>, maps:get(call_ref, Info)),
    ?assertMatch({ok, <<_, _/binary>>}, chappe_mrf:uuid(Ep)),
    ?assertEqual({ok, undefined}, chappe_mrf:node(Ep)),
    ?F:ua_bye(Ua),
    {hangup, _} = expect_owner(Ep, fun
        ({hangup, _}) -> true;
        (_) -> false
    end),
    Owner ! stop.

play_sources_and_events(Config) ->
    ivr(Config, #{events => [playback_start, playback_stop]}),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Wav = wav_bytes(8000, 80),
    ok = chappe_mrf:play(Ep, {wav, Wav}),
    {playback_start, <<"wav">>} = expect_owner(Ep, fun
        ({playback_start, _}) -> true;
        (_) -> false
    end),
    {playback_stop, <<"wav">>, <<"done">>} = expect_owner(Ep, fun
        ({playback_stop, _, _}) -> true;
        (_) -> false
    end),
    %% Caller heard real RTP packets from chappe_audio_ep
    receive
        {ua, Ua, rtp} -> ok
    after 3000 -> ct:fail(no_rtp_heard)
    end,
    %% play_info on a tone_stream URI + playlist + missing file error
    {ok, #{ms := Ms, response := <<"FILE PLAYED">>}} =
        chappe_mrf:play_info(
            Ep, <<"tone_stream://%(60,0,440);loops=1">>, #{}
        ),
    ?assert(Ms >= 40),
    ok = chappe_mrf:play(Ep, [
        {silence, 40}, {tone, #{freqs => [440], on_ms => 40}}
    ]),
    ?assertEqual(
        {error, not_found},
        chappe_mrf:play(Ep, <<"/nonexistent/chappe-native-prompt.wav">>)
    ),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

play_barge_in_and_stop(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Self = self(),
    spawn_link(fun() ->
        Self !
            {barge,
                chappe_mrf:play(
                    Ep,
                    {tone, fr_dial},
                    #{terminators => <<"#*">>}
                )}
    end),
    timer:sleep(80),
    ?F:ua_dtmf(Ua, <<"#">>),
    receive
        {barge, {ok, {stopped, <<"#">>}}} -> ok
    after 3000 -> ct:fail(no_barge_in)
    end,
    {dtmf, <<"#">>} = expect_owner(Ep, fun
        ({dtmf, _}) -> true;
        (_) -> false
    end),
    %% stop_play(Ep, current) returns ok; stop_play(Ep, all) returns flushed
    spawn_link(fun() ->
        Self ! {stopped_cur, chappe_mrf:play(Ep, {tone, fr_dial})}
    end),
    timer:sleep(60),
    ok = chappe_mrf:stop_play(Ep, current),
    receive
        {stopped_cur, ok} -> ok
    after 3000 -> ct:fail(no_stop_current)
    end,
    spawn_link(fun() ->
        Self ! {stopped_all, chappe_mrf:play(Ep, {tone, fr_dial})}
    end),
    timer:sleep(60),
    ok = chappe_mrf:stop_play(Ep, all),
    receive
        {stopped_all, {error, flushed}} -> ok
    after 3000 -> ct:fail(no_stop_all)
    end,
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

dtmf_rx_and_tx(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    ?F:ua_rtp_events(Ua, true),
    ?F:ua_dtmf(Ua, <<"7">>),
    {dtmf, <<"7">>} = expect_owner(Ep, fun
        ({dtmf, _}) -> true;
        (_) -> false
    end),
    ok = chappe_mrf:send_dtmf(Ep, <<"9">>),
    wait_dtmf_pt(Ua, 101, 3000),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

wait_dtmf_pt(Ua, Pt, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    wait_dtmf_loop(Ua, Pt, Deadline).

wait_dtmf_loop(Ua, Pt, Deadline) ->
    Rem = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {ua, Ua, {rtp_pkt, <<2:2, _:6, _:1, Pt:7, _/binary>>}} ->
            ok;
        {ua, Ua, {rtp_pkt, _}} ->
            wait_dtmf_loop(Ua, Pt, Deadline)
    after Rem ->
        ct:fail(no_dtmf_tx_packet)
    end.

play_collect_end_to_end(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Self = self(),
    spawn_link(fun() ->
        Self !
            {collected,
                chappe_mrf:play_collect(Ep, #{
                    file => {tone, fr_dial},
                    min => 2,
                    max => 4,
                    terminators => <<"#">>,
                    timeout => 2000,
                    digit_timeout => 1500,
                    result => full
                })}
    end),
    timer:sleep(80),
    ?F:ua_dtmf(Ua, <<"1">>),
    timer:sleep(40),
    ?F:ua_dtmf(Ua, <<"2">>),
    timer:sleep(40),
    ?F:ua_dtmf(Ua, <<"#">>),
    receive
        {collected,
            {ok, #{digits := <<"12">>, terminator := <<"#">>, invalid := <<>>}}} ->
            ok
    after 5000 -> ct:fail(no_collect_result)
    end,
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

record_store_and_file(Config) ->
    ivr(Config, #{call_ref => <<"rec-native-call">>}),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Self = self(),
    %% Record directly into chappe_audio_store with beep and DTMF terminator
    spawn_link(fun() ->
        Self !
            {rec_store,
                chappe_mrf:record(Ep, store, #{
                    store => default,
                    beep => true,
                    terminators => <<"#">>,
                    max_secs => 5
                })}
    end),
    timer:sleep(320),
    ?F:ua_rtp(Ua, 160),
    timer:sleep(200),
    ?F:ua_dtmf(Ua, <<"#">>),
    {ok, RecId} =
        receive
            {rec_store, R} -> R
        after 5000 -> ct:fail(no_rec_store)
        end,
    ?assertMatch(
        [#{id := RecId}], chappe_audio_store:find(<<"rec-native-call">>)
    ),
    %% Record to a filesystem path without store => default
    OutFile = filename:join(?config(rec_dir, Config), "vm.wav"),
    spawn_link(fun() ->
        Self !
            {rec_file,
                chappe_mrf:record(Ep, OutFile, #{
                    max_ms => 160
                })}
    end),
    ?F:ua_rtp(Ua, 160),
    receive
        {rec_file, ok} -> ok
    after 5000 -> ct:fail(no_rec_file)
    end,
    {ok, Bin} = file:read_file(OutFile),
    ?assertMatch(
        {ok, #{encoding := pcm, channels := 1}}, chappe_audio_wav:info(Bin)
    ),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

record_session_stereo(Config) ->
    ivr(Config, #{call_ref => <<"sess-native-call">>}),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    ok = chappe_mrf:record_session(Ep, <<>>, #{
        stereo => true, store => default
    }),
    ?F:ua_rtp(Ua, 120),
    ok = chappe_mrf:play(Ep, {tone, #{freqs => [440], on_ms => 100}}),
    ok = chappe_mrf:record_session_stop(Ep, <<>>),
    {recorded, RecId} = expect_owner(Ep, fun
        ({recorded, _}) -> true;
        (_) -> false
    end),
    {ok, #{path := Path}} = chappe_audio_store:get(RecId),
    {ok, Bin} = file:read_file(Path),
    ?assertMatch(
        {ok, #{encoding := pcm, channels := 2}}, chappe_audio_wav:info(Bin)
    ),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

speak_tts_oneshot_and_stream(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    %% Without a TTS callback, speak/3 returns {error, unsupported}
    ?assertEqual(
        {error, unsupported}, chappe_mrf:speak(Ep, <<"Bonjour">>, #{})
    ),
    %% One-shot TTS callback returning WAV binary
    OneShot = fun(<<"Bonjour">>, _Opts) -> {ok, {wav, wav_bytes(8000, 80)}} end,
    ok = chappe_mrf:speak(Ep, <<"Bonjour">>, #{tts => OneShot}),
    receive
        {ua, Ua, rtp} -> ok
    after 3000 -> ct:fail(no_tts_rtp)
    end,
    %% Streaming TTS callback pushing PCM chunks
    StreamTts = fun(<<"Streaming">>, _Opts) ->
        {ok,
            {stream, 8000, fun(Push) ->
                Chunk = pcm_tone(8000, 40),
                ok = Push(Chunk),
                ok = Push(Chunk),
                ok
            end}}
    end,
    ok = chappe_mrf:speak(Ep, <<"Streaming">>, #{tts => StreamTts}),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

echo_mute_and_tap(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    ok = chappe_mrf:tap(Ep, #{pid => self(), dir => read}),
    ok = chappe_mrf:echo(Ep, true),
    ?F:ua_rtp(Ua, 140),
    receive
        {chappe_audio_ep, _Audio, {audio, read, Pcm}} when byte_size(Pcm) > 0 ->
            ok
    after 3000 -> ct:fail(no_tap_frame)
    end,
    receive
        {ua, Ua, rtp} -> ok
    after 3000 -> ct:fail(no_echo_rtp)
    end,
    ok = chappe_mrf:mute(Ep, read),
    ok = chappe_mrf:unmute(Ep, read),
    ok = chappe_mrf:mute(Ep, write),
    ok = chappe_mrf:unmute(Ep, write),
    ok = chappe_mrf:echo(Ep, false),
    ok = chappe_mrf:untap(Ep, self()),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

hold_and_unhold(Config) ->
    ivr(Config),
    {_Ua, Ep, _B2b, Owner} = call_in(Config),
    ok = chappe_mrf:hold(Ep, #{music => <<"/music/hold.wav">>}),
    ?assertEqual(
        {error, already_held},
        chappe_mrf:hold(Ep, #{music => <<"/music/hold.wav">>})
    ),
    %% FS-only unsupported verb does not disturb the hold
    ?assertEqual({error, unsupported}, chappe_mrf:say(Ep, <<"123">>, #{})),
    %% stop_play(Ep, current) ends the hold with {unheld, stopped}
    ok = chappe_mrf:stop_play(Ep, current),
    {unheld, stopped} = expect_owner(Ep, fun
        ({unheld, _}) -> true;
        (_) -> false
    end),
    ?assertEqual({error, not_held}, chappe_mrf:unhold(Ep)),
    %% play/2 ends a hold with {unheld, {exec, <<"playback">>}}
    ok = chappe_mrf:hold(Ep, #{music => <<"/music/hold.wav">>}),
    ok = chappe_mrf:play(Ep, {silence, 40}),
    {unheld, {exec, <<"playback">>}} = expect_owner(Ep, fun
        ({unheld, _}) -> true;
        (_) -> false
    end),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.

create_endpoint_bridge_and_conf(Config) ->
    ivr(Config),
    {Ua, Ep1, B2b, Owner} = call_in(Config),
    %% Pre-create a second native endpoint and bridge the caller onto it
    {ok, Ep2} = chappe_mrf:create_endpoint(#{backend => native}),
    ?assertEqual(native, maps:get(backend, chappe_mrf:info(Ep2))),
    ok = chappe_mrf:bridge(B2b, Ep2),
    %% Caller must see no re-INVITE; Ep1 hangs up; Ep2 plays to caller
    receive
        {ua, Ua, {reinvite, _}} -> ct:fail(unexpected_reinvite)
    after 150 -> ok
    end,
    {hangup, _} = expect_owner(Ep1, fun
        ({hangup, _}) -> true;
        (_) -> false
    end),
    ok = chappe_mrf:play(Ep2, {tone, #{freqs => [440], on_ms => 60}}),
    %% Move B2b from Ep2 into a native chappe_mix conference
    {ok, Conf} = chappe_mrf:conference(<<"nat-ep-room">>, #{backend => native}),
    {ok, _Mid} = chappe_mrf_conf:join(Conf, B2b, #{}),
    ok = chappe_mrf_conf:stop(Conf),
    ok = chappe_mrf:destroy(Ep2),
    Owner ! stop.

wideband_and_fullband(Config) ->
    ivr(Config, #{backend => native, rate => 16000}),
    {Ua16, Ep16, _B2b16, Owner16} = call_in(Config),
    ?assertEqual(16000, maps:get(rate, chappe_mrf:info(Ep16))),
    ok = chappe_mrf:play(Ep16, {tone, #{freqs => [440], on_ms => 60}}),
    ?F:ua_bye(Ua16),
    {hangup, _} = expect_owner(Ep16, fun
        ({hangup, _}) -> true;
        (_) -> false
    end),
    Owner16 ! stop,
    ivr(Config, #{backend => native, rate => 48000}),
    {Ua48, Ep48, _B2b48, Owner48} = call_in(Config),
    ?assertEqual(48000, maps:get(rate, chappe_mrf:info(Ep48))),
    ok = chappe_mrf:play(Ep48, {tone, #{freqs => [440], on_ms => 60}}),
    ?F:ua_bye(Ua48),
    {hangup, _} = expect_owner(Ep48, fun
        ({hangup, _}) -> true;
        (_) -> false
    end),
    Owner48 ! stop.

native_advertise_sdp(_Config) ->
    ok = chappe_mrf:start(#{
        native_ip => "127.0.0.1",
        native_advertise => "198.51.100.7"
    }),
    Offer = chappe_mrf:inactive_sdp(8000),
    Net = chappe_mrf_ep_native_sdp:endpoint_net(#{}),
    ?assertEqual({127, 0, 0, 1}, maps:get(ip, Net)),
    ?assertEqual({198, 51, 100, 7}, maps:get(advertise, Net)),
    {ok, Audio, Answer} = chappe_mrf_ep_native_sdp:open_audio(
        Offer, 8000, maps:get(ip, Net), maps:get(advertise, Net), undefined
    ),
    ?assertNotEqual(nomatch, binary:match(Answer, <<"c=IN IP4 198.51.100.7">>)),
    ok = chappe_audio_ep:stop(Audio),
    ?assertEqual(
        {error, {bad_option, native_advertise}},
        chappe_mrf:start(#{native_advertise => "not-an-ip"})
    ).

detect_tones_native_french(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Audio = maps:get(audio, chappe_mrf:info(Ep)),
    ok = chappe_mrf:detect_tones(Ep, <<"fr">>),
    On440 = sine_pcm(440, 500),
    Off500 = binary:copy(<<0, 0>>, 4000),
    Pcm = iolist_to_binary([On440, Off500, On440, Off500, On440, Off500]),
    Sender = start_rtp_sender(Audio, Pcm),
    try
        {tone, <<"busy">>} = expect_owner(Ep, fun
            ({tone, <<"busy">>}) -> true;
            (_) -> false
        end)
    after
        Sender ! stop
    end,
    ok = chappe_mrf:stop_detect_tones(Ep),
    ?F:ua_bye(Ua),
    Owner ! stop.

detect_fax_native_cng(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Audio = maps:get(audio, chappe_mrf:info(Ep)),
    ok = chappe_mrf:detect_fax(Ep, #{tone => cng}),
    CngOn = sine_pcm(1100, 500),
    CngOff = binary:copy(<<0, 0>>, 8000 * 3),
    Sender = start_rtp_sender(
        Audio, <<CngOn/binary, CngOff/binary, CngOn/binary>>
    ),
    try
        {fax, detected} = expect_owner(Ep, fun
            ({fax, detected}) -> true;
            (_) -> false
        end)
    after
        Sender ! stop
    end,
    ok = chappe_mrf:stop_detect_fax(Ep),
    ?F:ua_bye(Ua),
    Owner ! stop.

v18_native_french_minitel(Config) ->
    ivr(Config),
    {Ua, Ep, _B2b, Owner} = call_in(Config),
    Audio = maps:get(audio, chappe_mrf:info(Ep)),
    ok = chappe_mrf:start_v18(Ep, #{calling => false, mode => v23}),
    {ok, Peer} = chappe_dsp:start_v18(#{calling => true, mode => v23}),
    ok = chappe_dsp:v18_send(Peer, <<"114">>),
    Pcm = iolist_to_binary([
        element(2, chappe_dsp:tx_pcm(Peer, 160))
     || _ <- lists:seq(1, 100)
    ]),
    ok = chappe_dsp:stop(Peer),
    Sender = start_rtp_sender(Audio, Pcm),
    Got =
        try
            collect_v18_owner(Ep, <<"114">>, <<>>, 5000)
        after
            Sender ! stop
        end,
    ?assertNotEqual(nomatch, binary:match(Got, <<"114">>)),
    ok = chappe_mrf:send_v18(Ep, <<"OK">>),
    ok = chappe_mrf:stop_v18(Ep),
    ?F:ua_bye(Ua),
    Owner ! stop.

sine_pcm(Freq, Ms) ->
    Count = 8 * Ms,
    Step = 2.0 * math:pi() * Freq / 8000,
    <<
        <<(round(12000 * math:sin(I * Step))):16/signed-little>>
     || I <- lists:seq(0, Count - 1)
    >>.

start_rtp_sender(Audio, Pcm) ->
    #{port := Port, codec := Codec, pt := Pt} = chappe_audio_ep:info(Audio),
    Self = self(),
    Ref = make_ref(),
    Pid = spawn_link(fun() ->
        {ok, Sock} = gen_udp:open(0, [binary, {ip, {127, 0, 0, 1}}]),
        {ok, LocalPort} = inet:port(Sock),
        Self ! {Ref, LocalPort},
        try
            receive
                go ->
                    T0 = erlang:monotonic_time(millisecond),
                    send_rtp_frames(Sock, Port, Codec, Pt, Pcm, 1, 160, T0);
                stop ->
                    ok
            end
        after
            gen_udp:close(Sock)
        end
    end),
    receive
        {Ref, LocalPort} ->
            ok = chappe_audio_ep:set_remote(Audio, {{127, 0, 0, 1}, LocalPort}),
            Pid ! go,
            Pid
    after 2000 ->
        ct:fail(rtp_sender_start_timeout)
    end.

send_rtp_frames(
    Sock, Port, Codec, Pt, <<Frame:320/binary, Rest/binary>>, Seq, Ts, NextMs
) ->
    Payload = encode_rtp_frame(Codec, Frame),
    Pkt =
        <<2:2, 0:1, 0:1, 0:4, 0:1, Pt:7, Seq:16, Ts:32, 16#12345678:32,
            Payload/binary>>,
    ok = gen_udp:send(Sock, {127, 0, 0, 1}, Port, Pkt),
    Next1 = NextMs + 20,
    Wait = max(0, Next1 - erlang:monotonic_time(millisecond)),
    receive
        stop ->
            ok
    after Wait ->
        send_rtp_frames(
            Sock, Port, Codec, Pt, Rest, (Seq + 1) band 16#FFFF, Ts + 160, Next1
        )
    end;
send_rtp_frames(_Sock, _Port, _Codec, _Pt, _Tail, _Seq, _Ts, _NextMs) ->
    ok.

encode_rtp_frame(pcmu, Frame) -> chappe_audio_pcm:encode(ulaw, Frame);
encode_rtp_frame(pcma, Frame) -> chappe_audio_pcm:encode(alaw, Frame);
encode_rtp_frame(l16, Frame) -> chappe_audio_pcm:l16_to_net(Frame).

collect_v18_owner(Ep, Target, Acc, Timeout) ->
    case binary:match(Acc, Target) of
        nomatch ->
            receive
                {owner, {chappe_mrf, Ep, {v18_text, Chunk}}} ->
                    collect_v18_owner(
                        Ep, Target, <<Acc/binary, Chunk/binary>>, Timeout
                    )
            after Timeout ->
                Acc
            end;
        _ ->
            Acc
    end.

unsupported_fs_verbs(Config) ->
    ivr(Config),
    {_Ua, Ep, _B2b, Owner} = call_in(Config),
    ?assertEqual({error, unsupported}, chappe_mrf:say(Ep, <<"42">>, #{})),
    ?assertEqual({error, unsupported}, chappe_mrf:api(Ep, <<"status">>)),
    ?assertEqual(
        {error, unsupported}, chappe_mrf:execute(Ep, <<"park">>, <<>>)
    ),
    ?assertEqual({error, unsupported}, chappe_mrf:set(Ep, <<"a">>, <<"b">>)),
    ?assertEqual({error, unsupported}, chappe_mrf:export(Ep, <<"a">>, <<"b">>)),
    ?assertEqual({error, unsupported}, chappe_mrf:var(Ep, <<"a">>)),
    ?assertEqual({error, unsupported}, chappe_mrf:vars(Ep)),
    ?assertEqual(
        {error, unsupported},
        chappe_mrf:fork_audio_start(Ep, <<"ws://127.0.0.1:9999">>, #{})
    ),
    ?assertEqual({error, unsupported}, chappe_mrf:modify(Ep, hold)),
    ok = chappe_mrf:destroy(Ep),
    Owner ! stop.
