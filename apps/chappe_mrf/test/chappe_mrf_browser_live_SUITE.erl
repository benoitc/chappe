%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% A real browser as a WebRTC peer, against the real lab (make
%% interop-mrf): headless Chromium (apps/chappe_mrf/interop/browser) runs
%% JsSIP over this node's WebSocket transport, plays the 16 kHz band probe
%% as its microphone and records what it hears with WebAudio at 16 kHz.
%% Its leg is ICE and DTLS-SRTP, anchored in rtpengine, on Opus, which it
%% sends at 64 kbit/s (browser/1 says why). It calls
%% a G.722 pjsua through an anchored B2B call, then a native 16 kHz room
%% with a G.722 pjsua in. Each direction is judged from where its audio
%% first comes; the browser hears nothing before its DTLS-SRTP handshake
%% is done, which its log stamps. The browser's log must also show Opus
%% both ways. Each case leaves rtpengine and FreeSWITCH as it found them.
%% The calls, the phones and the checks are
%% chappe_mrf_call_hd_live_SUITE's. Skipped unless MRF=1
%% (apps/chappe_mrf/test/e2e.sh) and docker runs.
%%
%% MRF_WS_PORT (17086) is this node's WebSocket port, MRF_BROWSER_NAME
%% (chappe-browser) the browser's container, MRF_BROWSER_CPUS (1) the CPUs
%% it may use.
-module(chappe_mrf_browser_live_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([init_per_testcase/2, end_per_testcase/2]).
-export([browser_to_g722_phone/1, browser_in_hd_room/1]).

-define(HD, chappe_mrf_hd_live_SUITE).
-define(PIN, chappe_mrf_pin_live_SUITE).
-define(CALL, chappe_mrf_call_hd_live_SUITE).
-define(RATE, 16000).

all() ->
    [browser_to_g722_phone, browser_in_hd_room].

%% The browser image of this checkout, built once before the first call
%% (lab_image.sh, as the pjsua's), and this node's WebSocket listener. A
%% browser image that does not build fails the suite, and leaves the node
%% as the next suite expects it.
init_per_suite(Config) ->
    case ?HD:init_per_suite(Config) of
        {skip, _} = Skip ->
            Skip;
        Config1 ->
            case browser_image() of
                ok ->
                    Ws = ?HD:env_port("MRF_WS_PORT", 17086),
                    ok = chappe_sip:ws_listen(#{port => Ws}),
                    [{ws_port, Ws}, {browser_sh, browser_sh()} | Config1];
                {error, Out} ->
                    _ = ?HD:end_per_suite(Config1),
                    {fail, {browser_image, Out}}
            end
    end.

end_per_suite(Config) ->
    ?HD:end_per_suite(Config).

init_per_testcase(Case, Config) ->
    ?CALL:init_per_testcase(Case, Config).

%% a browser a failed case left running would hold its name for the next
end_per_testcase(Case, Config) ->
    _ = os:cmd("docker rm -f " ++ name() ++ " >/dev/null 2>&1"),
    ?CALL:end_per_testcase(Case, Config).

%% ---- the cases ----

%% An anchored B2B call from the browser, offering Opus alone, to a G.722
%% pjsua: rtpengine ends the browser's ICE and DTLS-SRTP and converts Opus
%% to G.722 and back (transcode toward B). B hears the browser's whole
%% band. The browser hears B narrowband only: rtpengine 26.3 opens the
%% Opus encoder it feeds from G.722 at 8000 Hz, the limit
%% chappe_mrf_call_hd_live_SUITE:opus_to_g722_conversion holds for a
%% pjsua; it hears B's 1000 and 2500 Hz.
browser_to_g722_phone(Config) ->
    R = ?CALL:run(
        Config,
        ?CALL:two(browser(#{codecs => "opus"}), g722(#{})),
        ?CALL:b2b(#{
            media => anchor,
            anchor_params => #{
                a => ?CALL:host(), b => ?CALL:transcode(<<"G722">>)
            }
        }),
        fun ?CALL:nothing/1
    ),
    #{a := #{rec := RecA}} = R,
    ?CALL:check(
        browser_leg(R) ++
            [
                ?CALL:hears(R, a, b, fun first_heard/2),
                {{b, a}, ?PIN:judge(8000, ?RATE, first_heard(RecA, ?RATE))}
            ]
    ),
    ?CALL:same_codec(R, [b], <<"G722">>).

%% The browser, offering every codec it has (Opus first), and a G.722
%% pjsua in a native 16 kHz room: rtpengine converts each to the mixer's
%% L16 and back. Each hears the other's whole band: B the browser from
%% where its audio first comes, the browser B within 1.5 s of its DTLS
%% being up (once_up/2).
browser_in_hd_room(Config) ->
    {ok, Conf} = chappe_mrf:conference(<<"browser-hd-room">>, #{
        rate => 16000, anchor_params => #{b => ?CALL:host()}
    }),
    R = ?CALL:run(
        Config,
        [
            {b, g722(#{dur => 30}), <<"room">>},
            {a, browser(#{dur => 12}), <<"room">>}
        ],
        room(Conf),
        fun(_) -> joins() end
    ),
    ok = chappe_mrf_conf:stop(Conf),
    ct:log("joins ~p", [maps:get(during, R)]),
    ?assertMatch([{ok, _}, {ok, _}], maps:get(during, R)),
    #{a := #{log := Log}} = R,
    ?CALL:check(
        browser_leg(R) ++
            [
                ?CALL:hears(R, a, b, fun first_heard/2),
                ?CALL:once_up(R, dtls_up(Log))
            ]
    ),
    ?CALL:same_codec(R, [b], <<"G722">>).

%% ---- the browser ----

%% A browser phone for ?CALL:run/4 (its start and container), playing the
%% probe start/2 gives it and recording at 16 kHz; Extra: dur, codecs
%% (offered alone, comma-separated). It sends Opus at 64 kbit/s
%% (opus_bps): at Chrome's default 32 kbit/s libopus codes the probe in
%% its hybrid mode, which drops its 5000 Hz tone about 23 dB, also on a
%% call from Chrome to Chrome; from 48 kbit/s the whole probe goes
%% through.
browser(Extra) ->
    maps:merge(
        #{
            start => fun browser/4,
            container => name(),
            rate => ?RATE,
            opus_bps => 64000
        },
        Extra
    ).

g722(Extra) ->
    maps:merge(#{codec => "G722", rate => ?RATE}, Extra).

%% The browser through browser.sh, in the background, as ?HD:pjsua/4
%% starts a pjsua: its recording lands in the case's priv_dir as
%% Name.wav, its log as its container's name with .log. It calls Target,
%% or with none registers and answers the first call. Returns once its
%% WebSocket is up (or its registration, to answer): a browser that exits
%% first, or is not up within 60 s, fails the case with what it printed.
browser(Config, Name, Opts, Target) ->
    Dir = ?config(priv_dir, Config),
    Ws =
        "ws://127.0.0.1:" ++ integer_to_list(?config(ws_port, Config)) ++ "/ws",
    Args =
        [
            "-o",
            filename:join(Dir, atom_to_list(Name) ++ ".wav"),
            "-d",
            integer_to_list(maps:get(dur, Opts)),
            "-r",
            integer_to_list(maps:get(rate, Opts)),
            "-N",
            name(),
            "-k",
            os:getenv("MRF_BROWSER_CPUS", "1")
        ] ++
            lists:append([
                [Flag, arg(V)]
             || {K, Flag} <- [{play, "-p"}, {codecs, "-c"}, {opus_bps, "-b"}],
                {ok, V} <- [maps:find(K, Opts)]
            ]) ++
            [Ws] ++
            case Target of
                none -> [];
                _ -> [Target]
            end,
    Port = open_port({spawn_executable, ?config(browser_sh, Config)}, [
        {args, Args}, exit_status, stderr_to_stdout, binary
    ]),
    Up =
        case Target of
            none -> <<"registered">>;
            _ -> <<"ws connected">>
        end,
    ok = up(Port, Up, <<>>, erlang:monotonic_time(millisecond) + 60000),
    {Name, Port}.

arg(V) when is_integer(V) -> integer_to_list(V);
arg(V) -> V.

up(Port, Up, Out, Deadline) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    case binary:match(Out, Up) of
        nomatch ->
            receive
                {Port, {data, D}} ->
                    up(Port, Up, <<Out/binary, D/binary>>, Deadline);
                {Port, {exit_status, S}} ->
                    ct:fail({browser_exited, S, Out})
            after Left -> ct:fail({browser_not_up, Out})
            end;
        _ ->
            ok
    end.

%% the browser's container name, also its SIP user
name() ->
    os:getenv("MRF_BROWSER_NAME", "chappe-browser").

browser_image() ->
    LabImage = filename:join([?HD:root(), "scripts", "lab_image.sh"]),
    Out = os:cmd(LabImage ++ " browser 2>&1; echo \"exit $?\""),
    ct:log("browser image: ~s", [Out]),
    case string:find(Out, "exit 0") of
        nomatch -> {error, Out};
        _ -> ok
    end.

browser_sh() ->
    filename:join([
        ?HD:root(), "apps", "chappe_mrf", "interop", "browser", "browser.sh"
    ]).

%% ---- the room ----

%% Every INVITE joins Conf: run/4 takes the first join for its call, the
%% case gets each join's result
room(Conf) ->
    Test = self(),
    fun(Req, Res) ->
        J = chappe_mrf_conf:join(Conf, {call, Req, Res}, #{}),
        Test ! {call, Conf, self()},
        Test ! {joined, J}
    end.

%% both joins, and the second join's call, which came before its result
joins() ->
    Joins = [?CALL:joined(), ?CALL:joined()],
    receive
        {call, _, _} -> ok
    after 0 -> ok
    end,
    Joins.

%% ---- what the browser heard and logged ----

%% 3 s of Rec (at Rate) from 1 s after the far end's audio came in
first_heard(Rec, Rate) ->
    ?HD:heard(Rec, Rate, 3).

%% The ms from the browser's first remote track, where its recording
%% starts, to its DTLS transport being connected, both on the page's
%% clock in its log: 0 when DTLS came first.
dtls_up(Log) ->
    case {stamp(Log, <<"rec start">>), stamp(Log, <<"dtls connected">>)} of
        {{ok, T0}, {ok, T1}} -> {ok, max(0, T1 - T0)};
        _ -> error
    end.

stamp(Log, What) ->
    case
        re:run(Log, <<"(?m)^([0-9]+) \\Q", What/binary, "\\E">>, [
            {capture, all_but_first, binary}
        ])
    of
        {match, [Ms]} -> {ok, binary_to_integer(Ms)};
        nomatch -> error
    end.

%% the browser's leg as its log tells it: DTLS up, Opus both ways
browser_leg(R) ->
    #{a := #{log := Log}} = R,
    [
        {{browser, What}, logged(Log, Line)}
     || {What, Line} <- [
            {dtls, <<" dtls connected">>},
            {opus_in, <<" codec in audio/opus/48000">>},
            {opus_out, <<" codec out audio/opus/48000">>}
        ]
    ].

logged(Log, Line) ->
    case binary:match(Log, Line) of
        nomatch -> {error, not_logged};
        _ -> ok
    end.
