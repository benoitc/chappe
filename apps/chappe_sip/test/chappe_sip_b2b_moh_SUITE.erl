%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% Music on hold on anchored B2BUA calls, over real SIP on loopback with
%% the fake rtpengine (chappe_sip_test_rtpe).
%%
%% A gen_udp caller (leg A, tag atag) calls the app, which bridges it with
%% create_b2bua/4 and relay/1 to a gen_udp callee (leg B, tag btag). Each
%% party answers the re-INVITEs it gets (sendonly with recvonly, inactive
%% with inactive, or as told: another direction, a failure) and
%% re-INVITEs on demand. The cases look at the play media and stop media
%% commands rtpengine gets, their order against the offers and the
%% requests, the party they name, the SDP each leg sees, and the hold and
%% music the call reports.
-module(chappe_sip_b2b_moh_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, end_per_testcase/2]).
-export([
    hold_and_resume/1,
    hold_announced_on_answer/1,
    inactive_hold_sent_sendonly/1,
    no_hold_music_untouched/1,
    held_party_gets_no_music/1,
    hold_refresh_keeps_music/1,
    refused_play_still_holds/1,
    hangup_stops_music/1,
    replace_restarts_music/1,
    replace_holder_stops_music/1,
    room_member_hold_plays_nothing/1,
    room_replace_stops_music/1,
    music_toward_room_refused/1,
    room_mark_kept_on_failed_move/1,
    room_stops_app_music_left_playing/1,
    created_as_conference/1,
    focus_answer_is_conference/1,
    set_conference_on_a_leg/1,
    conference_mark_survives_failed_switch/1,
    refused_hold_rolls_back/1,
    refused_resume_keeps_music/1,
    rtpengine_refused_resume_keeps_music/1,
    answer_never_holds/1,
    refused_hold_then_replace/1,
    music_on_demand/1,
    music_to_peer_of_a_dialog/1,
    music_plays_through_move/1,
    music_kept_on_failed_move/1,
    app_music_over_hold/1,
    music_needs_anchor/1,
    bad_hold_music/1,
    replace_failure_replies_first/1,
    switch_to_direct_refused_keeps_music/1,
    refused_answer_rolls_back/1,
    early_inactive_stays_inactive/1,
    holder_answer_keeps_music/1,
    stop_failure_keeps_music/1,
    stop_of_ended_file/1,
    refused_app_music_brings_hold_back/1,
    refused_file_tried_once/1,
    refused_reoffer_keeps_holder_answer/1,
    retagged_party_gets_music/1,
    early_update_refused_rolls_back/1,
    relay_turns_music_off/1
]).

-define(UA, chappe_sip_test_ua).
-define(MUSIC, <<"/media/moh.wav">>).
-define(QUEUE, <<"/media/queue.wav">>).
%% the loop rtpengine plays the music with: INT32_MAX repeats
-define(LOOP, 2147483647).

all() ->
    [
        hold_and_resume,
        hold_announced_on_answer,
        inactive_hold_sent_sendonly,
        no_hold_music_untouched,
        held_party_gets_no_music,
        hold_refresh_keeps_music,
        refused_play_still_holds,
        hangup_stops_music,
        replace_restarts_music,
        replace_holder_stops_music,
        room_member_hold_plays_nothing,
        room_replace_stops_music,
        music_toward_room_refused,
        room_mark_kept_on_failed_move,
        room_stops_app_music_left_playing,
        created_as_conference,
        focus_answer_is_conference,
        set_conference_on_a_leg,
        conference_mark_survives_failed_switch,
        refused_hold_rolls_back,
        refused_resume_keeps_music,
        rtpengine_refused_resume_keeps_music,
        answer_never_holds,
        refused_hold_then_replace,
        music_on_demand,
        music_to_peer_of_a_dialog,
        music_plays_through_move,
        music_kept_on_failed_move,
        app_music_over_hold,
        music_needs_anchor,
        bad_hold_music,
        replace_failure_replies_first,
        switch_to_direct_refused_keeps_music,
        refused_answer_rolls_back,
        early_inactive_stays_inactive,
        holder_answer_keeps_music,
        stop_failure_keeps_music,
        stop_of_ended_file,
        refused_app_music_brings_hold_back,
        refused_file_tried_once,
        refused_reoffer_keeps_holder_answer,
        retagged_party_gets_music,
        early_update_refused_rolls_back,
        relay_turns_music_off
    ].

init_per_suite(Config) ->
    application:set_env(
        chappe_sip, engine_mod, chappe_sip_nif, [{persistent, true}]
    ),
    {ok, _} = application:ensure_all_started(chappe_sip),
    Config.

end_per_suite(_Config) ->
    ok = application:stop(chappe_sip),
    application:unset_env(chappe_sip, engine_mod, [{persistent, true}]),
    ok.

end_per_testcase(_Case, _Config) ->
    _ =
        case whereis(b2b_moh_rtpe) of
            undefined ->
                ok;
            Rtpe ->
                unregister(b2b_moh_rtpe),
                chappe_sip_test_rtpe:stop(Rtpe)
        end,
    _ = chappe_sip:stop(),
    _ = chappe_sip_engine:reset_routes(),
    ok.

%% ---- holds and resumes ----

%% With hold_music, a hold from A plays the music toward B once B has
%% answered, looped, with what A sends B blocked; A's resume stops it
%% once rtpengine took the resume, before the resume reaches B.
%% req: B2B-03
hold_and_resume(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {hold, a}),
    ok = event(C, {music, b, on}),
    Held = drain(),
    ?assertEqual(
        [<<"offer">>, <<"answer">>, <<"play media">>], [name(X) || X <- Held]
    ),
    Play = lists:last(Held),
    ?assertEqual(<<"btag">>, maps:get(<<"from-tag">>, Play)),
    ?assertEqual(?MUSIC, maps:get(<<"file">>, Play)),
    ?assertEqual(?LOOP, maps:get(<<"repeat-times">>, Play)),
    ?assertEqual([<<"block-egress">>], maps:get(<<"flags">>, Play)),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)),
    _ = drain(),
    _ = flush_invites(),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ok = event(C, {unhold, a}),
    ok = event(C, {music, b, off}),
    %% in the order they happened: the music stopped before B got the
    %% resume
    ?assertEqual(
        [<<"offer">>, <<"stop media">>, {invite, b}, <<"answer">>],
        [step(X) || X <- trace()]
    ),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% A hold and a resume are announced once B accepted them: B takes 1 s
%% to answer each re-INVITE, and {hold, a} and {unhold, a} come with its
%% 2xx, not while the offer waits for it. A call without hold_music.
%% req: B2B-03
hold_announced_on_answer(_Config) ->
    C = call(#{}),
    A = maps:get(a, get(parties)),
    _ = [
        begin
            next(b, {slow, 1000, ok}),
            A ! {reinvite, dir(<<"caller">>, V, Dir)},
            _ = got_invite(b),
            ?assertEqual([], events(C)),
            R = got_reinvited(a),
            ?assertEqual(200, ?UA:status(R)),
            ?assertEqual([Ev], events(C))
        end
     || {V, Dir, Ev} <- [
            {<<"1">>, <<"sendonly">>, {hold, a}},
            {<<"2">>, <<"sendrecv">>, {unhold, a}}
        ]
    ],
    ok.

%% A hold sent as a=inactive goes to B as a=sendonly, so B can receive
%% the music; A's answer keeps the stream inactive, as A offered it.
%% req: B2B-04
inactive_hold_sent_sendonly(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    Offer = ?UA:body(got_invite(b)),
    ?assert(has(Offer, <<"a=sendonly">>)),
    ?assertNot(has(Offer, <<"a=inactive">>)),
    Answer = ?UA:body(R),
    ?assert(has(Answer, <<"a=inactive">>)),
    ?assertNot(has(Answer, <<"a=recvonly">>)),
    ok = event(C, {music, b, on}).

%% Without hold_music, a hold (inactive here) and a resume reach each leg
%% exactly as rtpengine wrote them, and nothing plays.
%% req: B2B-04
no_hold_music_untouched(_Config) ->
    C = call(#{}),
    Hold = dir(<<"caller">>, <<"1">>, <<"inactive">>),
    R = reinvite(a, Hold),
    ?assertEqual(
        <<Hold/binary, "a=rtpe-offer:atag\r\n">>, ?UA:body(got_invite(b))
    ),
    ?assertEqual(
        <<(answer(<<"callee">>, 1, Hold))/binary, "a=rtpe-answer:btag\r\n">>,
        ?UA:body(R)
    ),
    Resume = dir(<<"caller">>, <<"2">>, <<"sendrecv">>),
    R2 = reinvite(a, Resume),
    ?assertEqual(
        <<Resume/binary, "a=rtpe-offer:atag\r\n">>, ?UA:body(got_invite(b))
    ),
    ?assertEqual(
        <<(answer(<<"callee">>, 2, Resume))/binary, "a=rtpe-answer:btag\r\n">>,
        ?UA:body(R2)
    ),
    ok = event(C, {hold, a}),
    ok = event(C, {unhold, a}),
    ?assertEqual([], [N || N <- names(), N =/= <<"offer">>, N =/= <<"answer">>]).

%% B holds: the music goes to A. Then A holds as well: A no longer
%% receives, so its music stops, and B, on hold itself, gets none.
%% req: B2B-03
held_party_gets_no_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(b, dir(<<"callee">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {music, a, on}),
    [Play] = cmds(<<"play media">>),
    ?assertEqual(<<"atag">>, maps:get(<<"from-tag">>, Play)),
    %% A answered B's hold at version 1: a new offer of its own is 10
    reinvite(a, dir(<<"caller">>, <<"10">>, <<"sendonly">>)),
    ok = event(C, {music, a, off}),
    Cmds = drain(),
    ?assertEqual(
        [<<"offer">>, <<"stop media">>, <<"answer">>], [name(X) || X <- Cmds]
    ),
    ?assertEqual(<<"atag">>, maps:get(<<"from-tag">>, lists:nth(2, Cmds))),
    no_event(C, {music, b, on}).

%% A holds again while held, at a new o= version, so the refresh goes
%% through rtpengine: the music plays on, neither stopped nor started
%% again.
%% req: B2B-03
hold_refresh_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    R = reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendonly">>)),
    ?assertEqual(200, ?UA:status(R)),
    ?assertEqual([], events(C)),
    ?assertEqual([<<"offer">>, <<"answer">>], names()),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% rtpengine refuses the play (a missing file, no media player): the
%% owner hears music_failed, and the hold goes through all the same.
%% req: B2B-03
refused_play_still_holds(_Config) ->
    C = call(#{hold_music => <<"x-fail.wav">>}),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual(200, ?UA:status(R)),
    ok = event_match(C, fun
        ({music_failed, b, Why}) -> Why =/= undefined;
        (_) -> false
    end),
    no_event(C, {music, b, on}),
    ?assertMatch(#{hold := #{a := true}}, info(C)),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% The call ends while the music plays: the owner hears it stop, and the
%% session's delete takes the player with it.
%% req: B2B-03
hangup_stops_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {music, b, on}),
    _ = drain(),
    ok = chappe_sip_b2b:hangup(b2b(C), #{}),
    ok = event(C, {music, b, off}),
    ?assertEqual([<<"delete">>], names()).

%% ---- refused offers: the hold goes back ----

%% B answers A's hold with 491 (its own re-INVITE crossed ours): the
%% call is not on hold, the owner hears nothing of it, nothing plays, and
%% A's retry holds the call and starts the music.
%% req: B2B-03
refused_hold_rolls_back(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    next(b, 491),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual(491, ?UA:status(R)),
    ?assertEqual([], events(C)),
    ?assertMatch(#{hold := #{a := false}}, info(C)),
    ?assertEqual([], cmds(<<"play media">>)),
    R2 = reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendonly">>)),
    ?assertEqual(200, ?UA:status(R2)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    ?assertMatch(#{hold := #{a := true}, music := #{b := ?MUSIC}}, info(C)).

%% B refuses A's resume: A still holds, so the music that stopped for
%% the resume plays again toward B, and the owner hears of no resume.
%% req: B2B-03
refused_resume_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    next(b, 488),
    R = reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ?assertEqual(488, ?UA:status(R)),
    ?assertEqual([{music, b, off}, {music, b, on}], events(C)),
    ?assertMatch(#{hold := #{a := true}, music := #{b := ?MUSIC}}, info(C)),
    ?assertEqual(
        [<<"btag">>, <<"btag">>],
        [maps:get(<<"from-tag">>, X) || X <- drain(), is_media(X)]
    ).

%% rtpengine refuses A's resume: nothing changed, the music never
%% stopped, and the call still reports it.
%% req: B2B-03
rtpengine_refused_resume_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    Resume = <<
        (dir(<<"caller">>, <<"2">>, <<"sendrecv">>))/binary, "a=x-fail\r\n"
    >>,
    R = reinvite(a, Resume),
    ?assertEqual(500, ?UA:status(R)),
    ?assertEqual([<<"offer">>], names()),
    ?assertEqual([], events(C)),
    ?assertMatch(#{hold := #{a := true}, music := #{b := ?MUSIC}}, info(C)).

%% ---- a party holds by its own offers ----

%% B answers A's sendonly hold with a=inactive (RFC 3264 allows it), and
%% A is then replaced (a blind transfer would). B never held the call:
%% B hears the music until the new A answered, the new A gets none, and
%% neither leg is on hold.
%% req: B2B-03
answer_never_holds(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    next(b, {dir, <<"inactive">>}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    ok = chappe_sip_b2b:replace_leg(b2b(C), a, new_party(), #{}),
    ?assertEqual([{replaced, a}, {unhold, a}, {music, b, off}], events(C)),
    ?assertMatch(#{hold := #{a := false, b := false}}, info(C)),
    ?assertEqual(#{}, maps:get(music, info(C))),
    ?assertEqual([], cmds(<<"play media">>)).

%% B holds A (music to A); A's own hold is refused, so A is not held, the
%% owner hears nothing of it, and A's music comes back; then B is
%% replaced: A hears the music while the new B rings, and with B's hold
%% gone it stops for good once the new B answered.
%% req: B2B-03
refused_hold_then_replace(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(b, dir(<<"callee">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, b}, {music, a, on}], events(C)),
    next(b, 488),
    R = reinvite(a, dir(<<"caller">>, <<"10">>, <<"sendonly">>)),
    ?assertEqual(488, ?UA:status(R)),
    ?assertEqual([{music, a, off}, {music, a, on}], events(C)),
    ?assertMatch(
        #{hold := #{a := false, b := true}, music := #{a := ?MUSIC}}, info(C)
    ),
    _ = drain(),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{}),
    ?assertEqual([{replaced, b}, {unhold, b}, {music, a, off}], events(C)),
    ?assertMatch(#{hold := #{a := false, b := false}}, info(C)),
    ?assertEqual(#{}, maps:get(music, info(C))),
    ?assertEqual([], cmds(<<"play media">>)).

%% ---- moves ----

%% A holds (inactive) and B is replaced: the music stops before the move,
%% the new B is offered A's hold as sendonly, and the music starts again
%% toward the new B, under leg B's tag (one offer keeps it).
%% req: B2B-03 B2B-04
replace_restarts_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    ok = event(C, {music, b, on}),
    _ = drain(),
    Uri = new_party(),
    ok = chappe_sip_b2b:replace_b(b2b(C), Uri, #{}),
    ok = event(C, {music, b, off}),
    ok = event(C, {replaced, b}),
    ok = event(C, {music, b, on}),
    Invite = ?UA:body(got_invite(new)),
    ?assert(has(Invite, <<"a=sendonly">>)),
    ?assertNot(has(Invite, <<"a=inactive">>)),
    Cmds = drain(),
    ?assertEqual(
        [<<"stop media">>, <<"offer">>, <<"answer">>, <<"play media">>],
        [name(X) || X <- Cmds]
    ),
    ?assertEqual(
        [<<"btag">>, <<"btag">>],
        [maps:get(<<"from-tag">>, X) || X <- Cmds, is_media(X)]
    ).

%% B holds, A hears the music, and B is replaced: A hears it while the
%% new B rings; the hold left with the old B, so the music stops once the
%% new B answered and does not come back.
%% req: B2B-03
replace_holder_stops_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(b, dir(<<"callee">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {music, a, on}),
    _ = drain(),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{}),
    ok = event(C, {music, a, off}),
    ok = event(C, {unhold, b}),
    no_event(C, {music, a, on}),
    ?assertEqual(
        [<<"offer">>, <<"answer">>, <<"stop media">>],
        [name(X) || X <- drain()]
    ).

%% B is replaced by a conference (conference => true) and A holds: no
%% music goes into the room, where every member would hear it, and the
%% room gets A's hold as A sent it (inactive, not made sendonly). The
%% resume plays nothing either.
%% req: B2B-03 B2B-04
room_member_hold_plays_nothing(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{conference => true}),
    ok = event(C, {replaced, b}),
    _ = drain(),
    _ = flush_invites(),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    ?assertEqual(200, ?UA:status(R)),
    Offer = ?UA:body(got_invite(new)),
    ?assert(has(Offer, <<"a=inactive">>)),
    ?assertNot(has(Offer, <<"a=sendonly">>)),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ?assertEqual([{hold, a}, {unhold, a}], events(C)),
    ?assertEqual(
        [<<"offer">>, <<"answer">>, <<"offer">>, <<"answer">>], names()
    ),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% A holds, the music plays to B, and B is replaced by a conference: the
%% music stops before the move and does not come back, and the room is
%% offered A's hold as A sent it. B then becomes a plain party again
%% while A still holds: the music is back toward it.
%% req: B2B-03 B2B-04
room_replace_stops_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    ok = event(C, {music, b, on}),
    _ = drain(),
    _ = flush_invites(),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{conference => true}),
    ok = event(C, {music, b, off}),
    ok = event(C, {replaced, b}),
    no_event(C, {music, b, on}),
    Room = ?UA:body(got_invite(new)),
    ?assert(has(Room, <<"a=inactive">>)),
    ?assertNot(has(Room, <<"a=sendonly">>)),
    ?assertEqual([<<"stop media">>, <<"offer">>, <<"answer">>], names()),
    ?assertEqual(#{}, maps:get(music, info(C))),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{}),
    ok = event(C, {replaced, b}),
    ok = event(C, {music, b, on}),
    Plain = ?UA:body(got_invite(new)),
    ?assert(has(Plain, <<"a=sendonly">>)),
    ?assertEqual([<<"offer">>, <<"answer">>, <<"play media">>], names()),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% music/3 toward a conference is refused, as every member would hear
%% it; a stop there is no error, and the caller still gets its music. A
%% conference option that is not a boolean is badarg.
%% req: B2B-05
music_toward_room_refused(_Config) ->
    C = call(#{}),
    B2b = b2b(C),
    ?assertEqual(
        {error, badarg},
        chappe_sip_b2b:replace_b(B2b, new_party(), #{conference => yes})
    ),
    ok = chappe_sip_b2b:replace_b(B2b, new_party(), #{conference => true}),
    ok = event(C, {replaced, b}),
    _ = drain(),
    ?assertEqual({error, conference}, chappe_sip_b2b:music(B2b, b, ?QUEUE)),
    ok = chappe_sip_b2b:music(B2b, b, stop),
    ok = chappe_sip_b2b:music(B2b, a, ?QUEUE),
    ok = event(C, {music, a, on}),
    ?assertEqual(
        [{<<"play media">>, <<"atag">>}],
        [{name(X), maps:get(<<"from-tag">>, X)} || X <- drain()]
    ).

%% B is a conference, and a move to a plain party fails (486): B is
%% still the room, so music/3 there is still refused and A's hold plays
%% nothing.
%% req: B2B-03
room_mark_kept_on_failed_move(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    B2b = b2b(C),
    ok = chappe_sip_b2b:replace_b(B2b, new_party(), #{conference => true}),
    ok = event(C, {replaced, b}),
    ?assertMatch({error, _}, chappe_sip_b2b:replace_b(B2b, busy_party(), #{})),
    _ = drain(),
    ?assertEqual({error, conference}, chappe_sip_b2b:music(B2b, b, ?QUEUE)),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {hold, a}),
    no_event(C, {music, b, on}),
    ?assertEqual([], cmds(<<"play media">>)).

%% The app's music plays to B and rtpengine fails to stop it when B is
%% moved into a room (its tag stays, one offer): once B is the room, the
%% stop is asked again, whoever started the music.
%% req: B2B-03 B2B-05
room_stops_app_music_left_playing(_Config) ->
    C = call(#{}, #{b_tag => <<"x-fail-b">>}),
    B2b = b2b(C),
    ok = chappe_sip_b2b:music(B2b, b, ?QUEUE),
    ok = event(C, {music, b, on}),
    _ = drain(),
    ok = chappe_sip_b2b:replace_b(B2b, new_party(), #{conference => true}),
    ok = event(C, {replaced, b}),
    ?assertEqual(
        [<<"stop media">>, <<"offer">>, <<"answer">>, <<"stop media">>],
        names()
    ).

%% create_b2bua/4 with conference => true: B is a conference from the
%% start, A's hold plays nothing there and music/3 toward it is refused.
%% A conference option that is not a boolean is refused (A gets 500).
%% req: B2B-03 B2B-05
created_as_conference(_Config) ->
    C = call(#{hold_music => ?MUSIC, conference => true}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ok = event(C, {hold, a}),
    no_event(C, {music, b, on}),
    ?assertEqual([], cmds(<<"play media">>)),
    ?assertEqual(
        {error, conference}, chappe_sip_b2b:music(b2b(C), b, ?QUEUE)
    ),
    ?assertEqual(badarg, created(#{conference => yes})).

%% B answers as a conference focus (isfocus in its 2xx Contact, RFC 4579
%% 4.2): B is a conference without the app saying so.
%% req: B2B-05
focus_answer_is_conference(_Config) ->
    C = call(#{}, #{b_focus => true}),
    ?assertEqual(
        {error, conference}, chappe_sip_b2b:music(b2b(C), b, ?QUEUE)
    ),
    ok = chappe_sip_b2b:music(b2b(C), a, ?QUEUE),
    ok = event(C, {music, a, on}).

%% set_conference/3 marks a leg of a running call: the music that plays
%% there stops, and none goes there until the mark is taken off, when the
%% hold's music comes back. A leg other than a or b, or a mark other than
%% a boolean, is badarg.
%% req: B2B-03 B2B-05
set_conference_on_a_leg(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    B2b = b2b(C),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    ok = chappe_sip_b2b:set_conference(B2b, b, true),
    ?assertEqual([{music, b, off}], events(C)),
    ?assertEqual({error, conference}, chappe_sip_b2b:music(B2b, b, ?QUEUE)),
    ok = chappe_sip_b2b:set_conference(B2b, b, false),
    ?assertEqual([{music, b, on}], events(C)),
    ?assertEqual({error, badarg}, chappe_sip_b2b:set_conference(B2b, c, true)),
    ?assertEqual({error, badarg}, chappe_sip_b2b:set_conference(B2b, b, 1)).

%% B is marked a conference while a set_media/2 switch runs (A is slow
%% to answer its offerless re-INVITE), and B then refuses the switch:
%% the call goes back to its media, and B is still a conference.
%% req: B2B-03
conference_mark_survives_failed_switch(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    B2b = b2b(C),
    next(a, {slow, 1500, ok}),
    next(b, 488),
    Test = self(),
    _ = spawn(fun() ->
        Test ! {switched, chappe_sip_b2b:set_media(B2b, direct)}
    end),
    timer:sleep(500),
    ok = chappe_sip_b2b:set_conference(B2b, b, true),
    ?assertMatch({error, _}, got(switched)),
    ?assertEqual({error, conference}, chappe_sip_b2b:music(B2b, b, ?QUEUE)).

%% A failed replace on a call without hold_music answers its caller
%% before rtpengine gets the old party's SDP back, as it always did.
replace_failure_replies_first(_Config) ->
    Slow = <<(?UA:sdp(<<"callee">>))/binary, "a=x-slow\r\n">>,
    C = call(#{}, #{callee_sdp => Slow}),
    ?assertMatch(
        {error, _}, chappe_sip_b2b:replace_b(b2b(C), busy_party(), #{})
    ),
    {messages, Ms} = process_info(self(), messages),
    ?assertEqual([], [
        X
     || {rtpe_cmd, #{<<"command">> := <<"answer">>} = X} <- Ms
    ]),
    %% then rtpengine gets the old B's SDP back
    receive
        {rtpe_cmd, #{<<"command">> := <<"answer">>}} -> ok
    after 3000 -> ct:fail(no_restore)
    end.

%% ---- the state follows what happened ----

%% A holds, the music plays to B, and the app switches the call to direct
%% media: A's fresh offer (sendrecv) stops the music, B refuses it, and
%% the call goes back to how it was, hold and music included; the owner
%% hears of no resume.
%% req: B2B-03
switch_to_direct_refused_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    next(b, 488),
    ?assertMatch({error, _}, chappe_sip_b2b:set_media(b2b(C), direct)),
    ?assertEqual([{music, b, off}, {music, b, on}], events(C)),
    ?assertMatch(
        #{media := anchor, hold := #{a := true}, music := #{b := ?MUSIC}},
        info(C)
    ),
    ok = chappe_sip_b2b:hangup(b2b(C), #{}),
    ?assertEqual([{music, b, off}], events(C)).

%% B answers A's hold, but the app's hook refuses that answer: A gets the
%% hook's status, the call is not on hold and the owner hears no hold.
%% req: B2B-03
refused_answer_rolls_back(_Config) ->
    %% B's answers to a hold (recvonly) are refused, its first one is not
    Hook = fun(Leg, Kind, Sdp) ->
        case {Leg, Kind, has(Sdp, <<"a=recvonly">>)} of
            {b, answer, true} -> {reject, 503};
            _ -> Sdp
        end
    end,
    C = call(#{hold_music => ?MUSIC, rewrite_sdp => Hook}),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual(503, ?UA:status(R)),
    ?assertEqual([], events(C)),
    ?assertMatch(#{hold := #{a := false}}, info(C)),
    ?assertEqual([], cmds(<<"play media">>)).

%% A calls on hold (a=inactive); B sends a 183 with SDP, then a 2xx with
%% another: A gets both answers inactive, as it offered (RFC 3264 6.1).
%% req: B2B-04
early_inactive_stays_inactive(_Config) ->
    _ = call(#{hold_music => ?MUSIC}, #{
        parallel => true,
        caller_sdp => dir(<<"caller">>, <<"0">>, <<"inactive">>),
        early_sdp => dir(<<"callee">>, <<"0">>, <<"recvonly">>),
        callee_sdp => dir(<<"callee">>, <<"1">>, <<"recvonly">>)
    }),
    Early = ?UA:body(got(a_18x)),
    Final = ?UA:body(got(a_2xx)),
    [
        begin
            ?assert(has(Body, <<"a=inactive">>), Body),
            ?assertNot(has(Body, <<"a=recvonly">>), Body)
        end
     || Body <- [Early, Final]
    ].

%% A holds with a=inactive and B, which hears the music, makes an offer
%% of its own; A answers it inactive. rtpengine is told A sends, so it
%% may still send B the music, and B gets sendonly.
%% req: B2B-04
holder_answer_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    next(a, {dir, <<"inactive">>}),
    R = reinvite(b, dir(<<"callee">>, <<"10">>, <<"sendrecv">>)),
    ?assertEqual(200, ?UA:status(R)),
    ?assert(has(?UA:body(R), <<"a=sendonly">>)),
    ?assertNot(has(?UA:body(R), <<"a=inactive">>)),
    [Answer] = cmds(<<"answer">>),
    ?assert(has(maps:get(<<"sdp">>, Answer), <<"a=sendonly">>)),
    ?assertEqual([], events(C)),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% rtpengine fails to stop the music at A's resume: the music stays on
%% the books (rtpengine may still play it), the owner hears music_failed
%% (the stop at the offer, then the resume once answered), and the next
%% exchange tries the stop again.
%% req: B2B-03
stop_failure_keeps_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}, #{b_tag => <<"x-fail-b">>}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ?assertMatch(
        [{music_failed, b, <<"x-fail">>}, {unhold, a} | _], events(C)
    ),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)),
    ?assertMatch([_, _ | _], cmds(<<"stop media">>)).

%% A file that ended on its own is not playing: its stop counts, at the
%% resume's offer, before the answer brings the resume.
%% req: B2B-03
stop_of_ended_file(_Config) ->
    C = call(#{hold_music => ?MUSIC}, #{b_tag => <<"x-idle-b">>}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ?assertEqual([{music, b, off}, {unhold, a}], events(C)),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% The app's file, played over the hold's music, is refused: the hold's
%% music comes back.
%% req: B2B-05
refused_app_music_brings_hold_back(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    ?assertMatch(
        {error, _}, chappe_sip_b2b:music(b2b(C), b, <<"x-fail.wav">>)
    ),
    ?assertMatch(
        [{music, b, off}, {music_failed, b, _}, {music, b, on}], events(C)
    ),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% rtpengine refuses the hold's file: it is not asked again on each later
%% exchange of that hold, only once the next hold starts.
%% req: B2B-03
refused_file_tried_once(_Config) ->
    C = call(#{hold_music => <<"x-fail.wav">>}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertMatch([{hold, a}, {music_failed, b, _}], events(C)),
    _ = drain(),
    reinvite(b, dir(<<"callee">>, <<"10">>, <<"sendrecv">>)),
    ?assertEqual([], events(C)),
    ?assertEqual([], cmds(<<"play media">>)),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    reinvite(a, dir(<<"caller">>, <<"3">>, <<"sendonly">>)),
    ?assertMatch(
        [{unhold, a}, {hold, a}, {music_failed, b, _}], events(C)
    ).

%% A holds with a=inactive and B, which hears the music, re-INVITEs; A
%% refuses it. rtpengine gets A's last SDP back as the answer, sendonly
%% as holder_answer/3 makes it, so the music still flows to B.
%% req: B2B-04
refused_reoffer_keeps_holder_answer(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"inactive">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    next(a, 488),
    R = reinvite(b, dir(<<"callee">>, <<"10">>, <<"sendrecv">>)),
    ?assertEqual(488, ?UA:status(R)),
    [Answer] = cmds(<<"answer">>),
    ?assert(has(maps:get(<<"sdp">>, Answer), <<"a=sendonly">>)),
    ?assertNot(has(maps:get(<<"sdp">>, Answer), <<"a=inactive">>)),
    ?assertEqual([], events(C)),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% The music to B cannot be stopped as B is replaced, and the fork that
%% replaces it answers under a via-branch, with a tag of its own: the
%% old tag's music is dropped and the new B gets the music.
%% req: B2B-03
retagged_party_gets_music(_Config) ->
    C = call(#{hold_music => ?MUSIC}, #{b_tag => <<"x-fail-b">>}),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    _ = drain(),
    Own = #{anchor_params => #{b => #{<<"x-leg">> => <<"two">>}}},
    ?assertMatch(
        {ok, _},
        chappe_sip_b2b:replace_b(
            b2b(C),
            {parallel, [busy_party(), {new_party(<<"newtag">>), Own}]},
            #{}
        )
    ),
    ?assertEqual(
        [<<"newtag">>],
        [maps:get(<<"from-tag">>, X) || X <- cmds(<<"play media">>)]
    ),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)).

%% A, ringing B, sends an UPDATE that holds the early session; the app's
%% hook refuses B's answer to it: A gets the hook's status, the call is
%% not on hold and the owner hears no hold.
%% req: B2B-03
early_update_refused_rolls_back(_Config) ->
    {EP, CP} = start(),
    Test = self(),
    %% the first answer to the hold is refused (the hook runs in the
    %% handler, which keeps the flag); B's dialog keeps that answer as its
    %% SDP, so its 2xx goes through with it
    Hook = fun(Leg, Kind, Sdp) ->
        case {Leg, Kind, has(Sdp, <<"a=recvonly">>), get(moh_refused)} of
            {b, answer, true, undefined} ->
                put(moh_refused, true),
                {reject, 503};
            _ ->
                Sdp
        end
    end,
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Opts = #{
            media => anchor,
            notify => Test,
            hold_music => ?MUSIC,
            rewrite_sdp => Hook
        },
        {ok, Legs} = chappe_sip:create_b2bua(Req, Res, Callee, Opts),
        Test ! {legs, Legs},
        chappe_sip_b2b:relay(Legs)
    end),
    BPid = ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        Tag = <<"btag">>,
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                183,
                <<"Session Progress">>,
                Tag,
                [contact(Sock)],
                ?UA:sdp(<<"early">>)
            )
        ),
        {U, US} = ?UA:recv_req(Sock, <<"UPDATE">>),
        ?UA:send(
            Sock,
            US,
            ?UA:resp(
                U,
                200,
                <<"OK">>,
                <<>>,
                [contact(Sock)],
                dir(<<"early">>, <<"1">>, <<"recvonly">>)
            )
        ),
        receive
            go -> ok
        after 10000 -> ok
        end,
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv, 200, <<"OK">>, Tag, [contact(Sock)], ?UA:sdp(<<"early">>)
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        timer:sleep(infinity)
    end),
    _ = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(), from_tag => <<"atag">>
        }),
        ?UA:send(Sock, EP, Inv),
        R183 = ?UA:recv_status(Sock, 183),
        D = ?UA:dialog_from_2xx(Sock, Inv, R183),
        {U, _} = ?UA:in_dialog(
            D, <<"UPDATE">>, [], dir(<<"caller">>, <<"1">>, <<"sendonly">>)
        ),
        ?UA:send(Sock, EP, U),
        Test ! {a_update, final_of(Sock, <<"UPDATE">>)},
        R200 = ?UA:recv_status(Sock, 200),
        ?UA:ack(?UA:dialog_from_2xx(Sock, Inv, R200), EP),
        timer:sleep(infinity)
    end),
    ?assertEqual(503, ?UA:status(got(a_update))),
    BPid ! go,
    #{b2b := B2b} = got(legs),
    C = #{b2b => B2b},
    ?assertEqual([], [E || E <- events(C), is_hold(E)]),
    ?assertMatch(#{hold := #{a := false}}, info(C)).

%% relay/2's hold_music => undefined turns off the music create_b2bua/4
%% was given: a hold plays nothing, and the call goes on.
%% req: B2B-03
relay_turns_music_off(_Config) ->
    C = call(#{hold_music => ?MUSIC}, #{relay => #{hold_music => undefined}}),
    R = reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual(200, ?UA:status(R)),
    ?assertEqual([{hold, a}], events(C)),
    ?assertEqual([], cmds(<<"play media">>)).

%% ---- music/3 ----

%% music/3 plays a file toward a leg and stops it, on a call with no
%% hold_music; a refused play is an error and music_failed.
%% req: B2B-05
music_on_demand(_Config) ->
    C = call(#{}),
    B2b = b2b(C),
    ok = chappe_sip_b2b:music(B2b, b, ?QUEUE),
    ok = event(C, {music, b, on}),
    ?assertMatch(#{music := #{b := ?QUEUE}}, info(C)),
    ok = chappe_sip_b2b:music(B2b, a, ?MUSIC),
    ok = event(C, {music, a, on}),
    ok = chappe_sip_b2b:music(B2b, b, stop),
    ok = event(C, {music, b, off}),
    %% nothing plays toward b any more: nothing to stop
    ok = chappe_sip_b2b:music(B2b, b, stop),
    Cmds = drain(),
    ?assertEqual(
        [
            {<<"play media">>, <<"btag">>},
            {<<"play media">>, <<"atag">>},
            {<<"stop media">>, <<"btag">>}
        ],
        [{name(X), maps:get(<<"from-tag">>, X)} || X <- Cmds]
    ),
    ?assertEqual(?QUEUE, maps:get(<<"file">>, hd(Cmds))),
    ?assertMatch(
        {error, _}, chappe_sip_b2b:music(B2b, b, <<"x-fail.wav">>)
    ),
    ok = event_match(C, fun
        ({music_failed, b, _}) -> true;
        (_) -> false
    end),
    ?assertEqual({error, badarg}, chappe_sip_b2b:music(B2b, c, ?MUSIC)),
    ?assertEqual({error, badarg}, chappe_sip_b2b:music(B2b, b, "file")),
    ?assertEqual({error, badarg}, chappe_sip_b2b:music(B2b, b, <<>>)).

%% music_to_peer/2 plays toward the party facing the leg of a dialog:
%% B's dialog plays to A, A's to B, and stop stops it. rtpengine's
%% refusal comes back to the caller; a dialog no call carries is
%% noproc.
%% req: B2B-05
music_to_peer_of_a_dialog(_Config) ->
    #{a := DA, b := DB} = C = call(#{}),
    ok = chappe_sip_b2b:music_to_peer(DB, ?QUEUE),
    ok = event(C, {music, a, on}),
    ok = chappe_sip_b2b:music_to_peer(DA, ?MUSIC),
    ok = event(C, {music, b, on}),
    ?assertMatch(#{music := #{a := ?QUEUE, b := ?MUSIC}}, info(C)),
    ok = chappe_sip_b2b:music_to_peer(DB, stop),
    ok = event(C, {music, a, off}),
    ?assertEqual(
        [
            {<<"play media">>, <<"atag">>},
            {<<"play media">>, <<"btag">>},
            {<<"stop media">>, <<"atag">>}
        ],
        [{name(X), maps:get(<<"from-tag">>, X)} || X <- drain()]
    ),
    ?assertMatch(
        {error, _}, chappe_sip_b2b:music_to_peer(DB, <<"x-fail.wav">>)
    ),
    ok = event_match(C, fun
        ({music_failed, a, _}) -> true;
        (_) -> false
    end),
    ?assertEqual({error, badarg}, chappe_sip_b2b:music_to_peer(DB, <<>>)),
    ?assertEqual({error, badarg}, chappe_sip_b2b:music_to_peer(DB, "file")),
    ok = chappe_sip_b2b:hangup(b2b(C), #{}),
    ?assertEqual({error, noproc}, chappe_sip_b2b:music_to_peer(DB, ?QUEUE)).

%% Music toward A, the party that stays, plays on while B changes: the
%% new B gets its INVITE with the music still playing, and its answer
%% stops it, as it was for the party that left, before the old B goes.
%% The process that started it with music_to_peer/2 hears it ended,
%% moved.
%% req: B2B-05
music_plays_through_move(_Config) ->
    #{b := DB} = C = call(#{}),
    ok = chappe_sip_b2b:music_to_peer(DB, ?QUEUE),
    ok = event(C, {music, a, on}),
    _ = drain(),
    ok = chappe_sip_b2b:replace_b(b2b(C), new_party(), #{}),
    {Ringing, [{invite, new} | Answered]} = lists:splitwith(
        fun(X) -> X =/= {invite, new} end, [step(X) || X <- trace()]
    ),
    ?assertEqual([], [X || <<"stop media">> = X <- Ringing]),
    ?assertEqual([<<"stop media">>], [X || <<"stop media">> = X <- Answered]),
    ?assertEqual([{music, a, off}, {replaced, b}], events(C)),
    ?assertEqual({ended, moved}, peer_music_ended()),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% A move that fails keeps the music toward A, the party that stays: no
%% stop reaches rtpengine for it, it is still listed, and its starter
%% hears nothing of it. The music toward B, the party the move would
%% have replaced, stopped as the move began, and its starter heard so.
%% req: B2B-05
music_kept_on_failed_move(_Config) ->
    #{a := DA, b := DB} = C = call(#{}),
    ok = chappe_sip_b2b:music_to_peer(DB, ?QUEUE),
    ok = chappe_sip_b2b:music_to_peer(DA, ?MUSIC),
    _ = events(C),
    _ = drain(),
    ?assertMatch(
        {error, _}, chappe_sip_b2b:replace_b(b2b(C), busy_party(), #{})
    ),
    ?assertEqual(
        [<<"btag">>],
        [maps:get(<<"from-tag">>, X) || X <- cmds(<<"stop media">>)]
    ),
    ?assertEqual([{music, b, off}], events(C)),
    ?assertEqual({ended, moved}, peer_music_ended()),
    receive
        {chappe_sip_b2b, music_to_peer, _} = M -> ct:fail({unexpected, M})
    after 200 -> ok
    end,
    ?assertEqual(#{a => ?QUEUE}, maps:get(music, info(C))).

%% what music_to_peer/2 tells the process that started a music that
%% ended other than by its own request
peer_music_ended() ->
    receive
        {chappe_sip_b2b, music_to_peer, Ev} -> Ev
    after 5000 -> ct:fail(no_music_ended)
    end.

%% The app's music replaces the hold's until the app stops it; then the
%% hold's comes back while the hold is on. A resume leaves the app's
%% music playing, and once the app stops it nothing plays.
%% req: B2B-03 B2B-05
app_music_over_hold(_Config) ->
    C = call(#{hold_music => ?MUSIC}),
    B2b = b2b(C),
    reinvite(a, dir(<<"caller">>, <<"1">>, <<"sendonly">>)),
    ?assertEqual([{hold, a}, {music, b, on}], events(C)),
    ok = chappe_sip_b2b:music(B2b, b, ?QUEUE),
    ?assertEqual([{music, b, off}, {music, b, on}], events(C)),
    ?assertMatch(#{music := #{b := ?QUEUE}}, info(C)),
    ok = chappe_sip_b2b:music(B2b, b, stop),
    ?assertEqual([{music, b, off}, {music, b, on}], events(C)),
    ?assertMatch(#{music := #{b := ?MUSIC}}, info(C)),
    ok = chappe_sip_b2b:music(B2b, b, ?QUEUE),
    _ = events(C),
    reinvite(a, dir(<<"caller">>, <<"2">>, <<"sendrecv">>)),
    ?assertEqual([{unhold, a}], events(C)),
    ?assertMatch(#{music := #{b := ?QUEUE}}, info(C)),
    ok = chappe_sip_b2b:music(B2b, b, stop),
    ?assertEqual([{music, b, off}], events(C)),
    ?assertEqual(#{}, maps:get(music, info(C))).

%% A direct call has no rtpengine to play with.
%% req: B2B-05
music_needs_anchor(_Config) ->
    #{b := DB} = C = call(#{media => direct}),
    ?assertEqual(
        {error, not_anchored}, chappe_sip_b2b:music(b2b(C), b, ?MUSIC)
    ),
    ?assertEqual(
        {error, not_anchored}, chappe_sip_b2b:music_to_peer(DB, ?MUSIC)
    ).

%% hold_music must be a file name: anything else is refused before any
%% leg is called (A gets 500), and by relay/2.
%% req: B2B-03
bad_hold_music(_Config) ->
    [
        ?assertEqual({error, {bad_option, hold_music}}, refused(Bad))
     || Bad <- [<<>>, "moh.wav", 42]
    ],
    %% relay/2 and relay_async/2 end the call they refuse: a BYE to each
    %% leg, the rtpengine session deleted
    [
        begin
            _ = call(#{}, #{Entry => #{hold_music => 42}, no_drain => true}),
            ?assertEqual({error, {bad_option, hold_music}}, got(relayed)),
            ok = ?UA:expect({bye, a}),
            ok = ?UA:expect({bye, b}),
            ?assertMatch([_ | _], cmds(<<"delete">>))
        end
     || Entry <- [relay, relay_async]
    ].

%% ---- the call ----

%% An anchored call (unless Opts says otherwise) between A and B, both
%% parties up, with the commands of its setup drained: #{b2b, a, b}, its
%% handle and the dialog of each leg.
call(Opts) ->
    call(Opts, #{}).

%% T: callee_sdp, B's SDP in its 2xx; early_sdp, the SDP of a 183 B
%% sends first; caller_sdp, A's INVITE body; b_tag, B's To tag (default
%% btag); b_focus, B's 2xx Contact with isfocus; relay or relay_async,
%% the options of relay/2 or relay_async/2
%% (the result goes to the test as {relayed, R} when they refuse them);
%% parallel, B called as a fork of one; no_drain, the setup's commands
%% left for the case.
%% A tells the test {a_18x, R} for each provisional with SDP and {a_2xx,
%% R} for its 2xx.
call(Opts, T) ->
    {EP, CP} = start(),
    Test = self(),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    BTag = maps:get(b_tag, T, <<"btag">>),
    ok = chappe_sip:invite(fun(Req, Res) ->
        Full = maps:merge(#{media => anchor, notify => Test}, Opts),
        Target =
            case T of
                #{parallel := true} -> {parallel, [Callee]};
                _ -> Callee
            end,
        {ok, Legs} = chappe_sip:create_b2bua(Req, Res, Target, Full),
        Test ! {legs, Legs},
        Test !
            {relayed,
                case T of
                    #{relay_async := RO} ->
                        chappe_sip_b2b:relay_async(Legs, RO);
                    _ ->
                        chappe_sip_b2b:relay(Legs, maps:get(relay, T, #{}))
                end},
        timer:sleep(infinity)
    end),
    BPid = ?UA:peer(CP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        _ = [
            ?UA:send(
                Sock,
                Src,
                ?UA:resp(
                    Inv, 183, <<"Session Progress">>, BTag, [contact(Sock)], E
                )
            )
         || E <- [maps:get(early_sdp, T, none)],
            E =/= none
        ],
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                200,
                <<"OK">>,
                BTag,
                [contact(Sock, maps:get(b_focus, T, false))],
                maps:get(callee_sdp, T, ?UA:sdp(<<"callee">>))
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        D = ?UA:dialog_from_invite(Sock, Inv, BTag, Src),
        party(Sock, #{who => b, marker => <<"callee">>, dialog => D, ep => Src})
    end),
    APid = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(),
            from_tag => <<"atag">>,
            body => maps:get(caller_sdp, T, ?UA:sdp(<<"caller">>))
        }),
        ?UA:send(Sock, EP, Inv),
        R = final_2xx(Sock),
        Test ! {a_2xx, R},
        D = ?UA:dialog_from_2xx(Sock, Inv, R),
        ?UA:ack(D, EP),
        Test ! {up, a},
        party(Sock, #{who => a, marker => <<"caller">>, dialog => D, ep => EP})
    end),
    #{b2b := B2b, uas := Uas, uac := Uac} = got(legs),
    up = got_up(),
    put(parties, #{a => APid, b => BPid}),
    _ = [drain() || not maps:get(no_drain, T, false)],
    %% what B's ringing told the owner
    _ = events(#{b2b => B2b}),
    #{b2b => B2b, a => Uas, b => Uac}.

%% this node and the fake, started afresh (a case may call more than
%% once)
start() ->
    _ = chappe_sip:stop(),
    _ = [unregister(b2b_moh_test) || whereis(b2b_moh_test) =/= undefined],
    _ =
        case whereis(b2b_moh_rtpe) of
            undefined ->
                ok;
            Rtpe ->
                unregister(b2b_moh_rtpe),
                chappe_sip_test_rtpe:stop(Rtpe)
        end,
    register(b2b_moh_test, self()),
    register(b2b_moh_rtpe, chappe_sip_test_rtpe:start(self())),
    EP = ?UA:pick(),
    ok = chappe_sip:start(#{
        contact => <<"sip:127.0.0.1:", (integer_to_binary(EP))/binary>>
    }),
    {EP, ?UA:pick()}.

%% create_b2bua/4 with hold_music => Bad: its result, once A got 500
refused(Bad) ->
    {EP, CP} = start(),
    Test = self(),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Opts = #{media => anchor, hold_music => Bad},
        Test ! {created, chappe_sip:create_b2bua(Req, Res, Callee, Opts)}
    end),
    _ = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(), from_tag => ?UA:tag()
        }),
        ?UA:send(Sock, EP, Inv),
        Test ! {a_final, ?UA:status(?UA:recv_any(Sock, 6000))}
    end),
    500 = got(a_final),
    got(created).

%% create_b2bua/4 with Opts refused before B is called: badarg once A
%% got 500
created(Opts) ->
    {EP, CP} = start(),
    Test = self(),
    Callee = <<"sip:callee@127.0.0.1:", (integer_to_binary(CP))/binary>>,
    ok = chappe_sip:invite(fun(Req, Res) ->
        Test !
            {created,
                chappe_sip:create_b2bua(
                    Req, Res, Callee, Opts#{media => anchor}
                )}
    end),
    _ = ?UA:peer(0, fun(Sock) ->
        Inv = ?UA:invite(Sock, EP, #{
            call_id => ?UA:callid(), from_tag => ?UA:tag()
        }),
        ?UA:send(Sock, EP, Inv),
        Test ! {a_final, ?UA:status(?UA:recv_any(Sock, 6000))}
    end),
    500 = got(a_final),
    {error, Why} = got(created),
    Why.

%% the 2xx of our INVITE; each provisional with SDP before it goes to
%% the test
final_2xx(Sock) ->
    R = ?UA:recv_any(Sock, 10000),
    case ?UA:status(R) of
        S when S >= 200 ->
            R;
        _ ->
            _ = [test() ! {a_18x, R} || ?UA:body(R) =/= <<>>],
            final_2xx(Sock)
    end.

%% the next final response to a Method request
final_of(Sock, Method) ->
    R = ?UA:recv_any(Sock, 10000),
    case maps:get(method, ?UA:cseq(R)) of
        Method -> R;
        _ -> final_of(Sock, Method)
    end.

got_up() ->
    receive
        {up, a} -> up
    after 10000 -> ct:fail(no_call)
    end.

b2b(#{b2b := B2b}) -> B2b.

info(C) -> chappe_sip_b2b:info(b2b(C)).

%% Who re-INVITEs with Sdp; its final response, once ACKed.
reinvite(Who, Sdp) ->
    maps:get(Who, get(parties)) ! {reinvite, Sdp},
    got_reinvited(Who).

%% the final response to Who's re-INVITE, once ACKed
got_reinvited(Who) ->
    receive
        {reinvited, Who, R} -> R
    after 10000 -> ct:fail({no_final, Who})
    end.

%% How Who answers the next INVITE it gets: Status (no SDP), 200 with
%% {dir, Dir}, or {slow, Ms, Spec}: as Spec, Ms later
next(Who, Spec) ->
    maps:get(Who, get(parties)) ! {next, Spec},
    ok.

%% the last re-INVITE (or INVITE) Who got
got_invite(Who) ->
    receive
        {invite, Who, Req} -> Req
    after 10000 -> ct:fail({no_invite, Who})
    end.

flush_invites() ->
    receive
        {invite, _, _} -> flush_invites()
    after 0 -> ok
    end.

%% A party of the call: it answers each INVITE it gets (telling the test),
%% as {next, Spec} said for the next one, each BYE, and re-INVITEs on
%% {reinvite, Sdp}.
party(Sock, P) ->
    party(Sock, P#{next => []}, 1).

party(Sock, #{who := Who, marker := Marker, next := Next} = P, V) ->
    receive
        {next, Spec} ->
            party(Sock, P#{next := Next ++ [Spec]}, V);
        {reinvite, Sdp} ->
            #{dialog := D, ep := EP} = P,
            {Re, D1} = ?UA:in_dialog(D, <<"INVITE">>, [], Sdp),
            ?UA:send(Sock, EP, Re),
            R = ?UA:recv_any(Sock, 10000),
            case ?UA:status(R) of
                S when S < 300 -> ?UA:ack(D1, EP);
                _ -> ?UA:send(Sock, EP, ack_failure(Re, R))
            end,
            test() ! {reinvited, Who, R},
            party(Sock, P#{dialog := D1}, V);
        {udp, Sock, _, Src, <<"INVITE ", _/binary>> = Re} ->
            test() ! {invite, Who, Re},
            {Spec, Rest} =
                case Next of
                    [] -> {ok, []};
                    [N | T] -> {N, T}
                end,
            ?UA:send(Sock, Src, response(Re, Spec, Marker, V, Sock)),
            party(Sock, P#{next := Rest}, V + 1);
        {udp, Sock, _, Src, <<"BYE ", _/binary>> = B} ->
            ?UA:send(Sock, Src, ?UA:resp(B, 200, <<"OK">>, <<>>, [], <<>>)),
            test() ! {bye, Who},
            party(Sock, P, V);
        {udp, Sock, _, _, _} ->
            party(Sock, P, V)
    end.

response(Re, {slow, Ms, Spec}, Marker, V, Sock) ->
    timer:sleep(Ms),
    response(Re, Spec, Marker, V, Sock);
response(Re, Status, _Marker, _V, _Sock) when is_integer(Status) ->
    ?UA:resp(Re, Status, <<"Refused">>, <<>>, [], <<>>);
response(Re, {dir, Dir}, Marker, V, Sock) ->
    Sdp = dir(Marker, integer_to_binary(V), Dir),
    ?UA:resp(Re, 200, <<"OK">>, <<>>, [contact(Sock)], Sdp);
response(Re, ok, Marker, V, Sock) ->
    Sdp = answer(Marker, V, ?UA:body(Re)),
    ?UA:resp(Re, 200, <<"OK">>, <<>>, [contact(Sock)], Sdp).

%% the ACK of a failed INVITE: its Via, From, Call-ID and CSeq number,
%% the To of the response
ack_failure(InvBin, RespBin) ->
    {ok, I} = chappe_sip_msg:parse(InvBin),
    {ok, R} = chappe_sip_msg:parse(RespBin),
    #{seq := N} = ?UA:cseq(InvBin),
    iolist_to_binary([
        <<"ACK ">>,
        chappe_sip_msg:uri(I),
        <<" SIP/2.0\r\nVia: ">>,
        chappe_sip_msg:get(<<"via">>, I),
        <<"\r\nMax-Forwards: 70\r\nFrom: ">>,
        chappe_sip_msg:get(<<"from">>, I),
        <<"\r\nTo: ">>,
        chappe_sip_msg:get(<<"to">>, R),
        <<"\r\nCall-ID: ">>,
        chappe_sip_msg:call_id(I),
        <<"\r\nCSeq: ">>,
        integer_to_binary(N),
        <<" ACK\r\nContent-Length: 0\r\n\r\n">>
    ]).

test() -> whereis(b2b_moh_test).

%% the answer of Marker (o= version V) to Offer: RFC 3264 6.1 directions
answer(Marker, V, Offer) ->
    Dir =
        case dirs(Offer) of
            [<<"sendonly">> | _] -> <<"recvonly">>;
            [<<"inactive">> | _] -> <<"inactive">>;
            [<<"recvonly">> | _] -> <<"sendonly">>;
            _ -> <<"sendrecv">>
        end,
    dir(Marker, integer_to_binary(V), Dir).

dirs(Sdp) ->
    [
        D
     || <<"a=", D/binary>> <- binary:split(Sdp, <<"\r\n">>, [global]),
        lists:member(D, [
            <<"sendrecv">>, <<"sendonly">>, <<"recvonly">>, <<"inactive">>
        ])
    ].

dir(Marker, Version, Dir) ->
    <<(?UA:sdp(Marker, Version))/binary, "a=", Dir/binary, "\r\n">>.

%% a new party on a port of its own that answers like the others: its
%% URI
new_party() ->
    new_party(?UA:tag()).

%% new_party/0 answering under To tag Tag
new_party(Tag) ->
    NP = ?UA:pick(),
    _ = ?UA:peer(NP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        test() ! {invite, new, Inv},
        ?UA:send(
            Sock,
            Src,
            ?UA:resp(
                Inv,
                200,
                <<"OK">>,
                Tag,
                [contact(Sock)],
                answer(<<"new">>, 0, ?UA:body(Inv))
            )
        ),
        {_, _} = ?UA:recv_req(Sock, <<"ACK">>),
        party(Sock, #{who => new, marker => <<"new">>})
    end),
    <<"sip:new@127.0.0.1:", (integer_to_binary(NP))/binary>>.

%% a party that answers 486: its URI
busy_party() ->
    NP = ?UA:pick(),
    _ = ?UA:peer(NP, fun(Sock) ->
        {Inv, Src} = ?UA:recv_req(Sock, <<"INVITE">>),
        ?UA:send(
            Sock, Src, ?UA:resp(Inv, 486, <<"Busy">>, ?UA:tag(), [], <<>>)
        ),
        timer:sleep(infinity)
    end),
    <<"sip:busy@127.0.0.1:", (integer_to_binary(NP))/binary>>.

contact(Sock) ->
    contact(Sock, false).

%% with Focus, the Contact of a conference focus (isfocus, RFC 4579 4.2)
contact(Sock, Focus) ->
    {<<"Contact">>,
        <<"<sip:peer@127.0.0.1:", (integer_to_binary(?UA:lport(Sock)))/binary,
            ">", (focus_param(Focus))/binary>>}.

focus_param(true) -> <<";isfocus">>;
focus_param(false) -> <<>>.

%% ---- what rtpengine, the parties and the owner got ----

drain() ->
    receive
        {rtpe_cmd, C} -> [C | drain()]
    after 200 -> []
    end.

%% rtpengine's commands and the INVITEs the parties got, in the order the
%% test heard of them
trace() ->
    receive
        {rtpe_cmd, C} -> [C | trace()];
        {invite, Who, _} -> [{invite, Who} | trace()]
    after 200 -> []
    end.

step({invite, _} = I) -> I;
step(C) -> name(C).

names() -> [name(C) || C <- drain()].

name(C) -> maps:get(<<"command">>, C).

%% the commands named Name since the last drain (the others are dropped)
cmds(Name) -> [C || C <- drain(), name(C) =:= Name].

is_media(C) -> lists:member(name(C), [<<"play media">>, <<"stop media">>]).

is_hold({hold, _}) -> true;
is_hold({unhold, _}) -> true;
is_hold(_Ev) -> false.

%% the call's events so far, in order, once none came for 300 ms
events(#{b2b := {_, Ref}} = C) ->
    receive
        {chappe_sip_b2b, Ref, Ev} -> [Ev | events(C)]
    after 300 -> []
    end.

event(#{b2b := {_, Ref}}, Ev) ->
    receive
        {chappe_sip_b2b, Ref, Ev} -> ok
    after 6000 -> ct:fail({no_event, Ev})
    end.

event_match(#{b2b := {_, Ref}}, Pred) ->
    receive
        {chappe_sip_b2b, Ref, Ev} ->
            case Pred(Ev) of
                true -> ok;
                false -> event_match(#{b2b => {x, Ref}}, Pred)
            end
    after 6000 -> ct:fail(no_matching_event)
    end.

no_event(#{b2b := {_, Ref}}, Ev) ->
    receive
        {chappe_sip_b2b, Ref, Ev} -> ct:fail({unexpected, Ev})
    after 300 -> ok
    end.

got(Tag) ->
    receive
        {Tag, V} -> V
    after 10000 -> ct:fail({missing, Tag})
    end.

has(Bin, Part) -> binary:match(Bin, Part) =/= nomatch.
