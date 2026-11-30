%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Music on hold of an anchored B2BUA call, on its media state
%% (chappe_sip_b2b_media).
%%
%% With hold_music, while one party holds (by its own offer) and the other
%% does not, rtpengine plays the file to the other party, looped. The
%% music follows the hold flags, not their changes: after every answer,
%% refusal and change of party, settle/1 compares what each party should
%% hear with what plays and starts or stops to match; an offer that ends
%% a hold stops the music once rtpengine took it, before it goes on
%% (offered/1). While a party changes (off/1 to on/1) nothing starts. A
%% hold sent as a=inactive goes to the other party as a=sendonly, so it
%% can receive the music, and every answer to that offer reaches the
%% holder inactive; the holder's own inactive answer to the other party's
%% offer reaches rtpengine as sendonly, so the music still flows.
%%
%% The music map is what rtpengine plays: a stop rtpengine fails keeps
%% its entry (the owner hears music_failed, and the next settle tries
%% again); a file it refuses for a hold is not asked again until that
%% hold ends or the app plays music there.
%%
%% demand/3 plays and stops music on demand (chappe_sip_b2b:music/3).
%% The app's music replaces the hold's and plays until the app stops it,
%% a resume and a hold leave it alone; once it stops, or rtpengine
%% refuses it, the hold's rule applies again. Each play blocks what the
%% other party sends the listener (block-egress), and rtpengine lifts
%% that when it stops. The notify process gets {music, Leg, on | off}
%% and {music_failed, Leg, Why}.
%%
%% No music ever goes to a leg whose party is a conference (a mixer room:
%% the conference option of create_b2bua/4 or replace_b/3,
%% set_conference/3, or a Contact with isfocus): every member would hear
%% it. A hold toward it passes as without hold_music, demand/3 refuses a
%% file there, and what still plays there (a stop rtpengine failed) is
%% stopped again at each settle; the hold's music comes back when that
%% leg gets a plain party again while the hold is still on.
%%
%% rtpengine (mr26.3) plays a play media to the party its from-tag names,
%% from that party's own stream, and only when that party's SDP receives;
%% the loop is its repeat counter.
-module(chappe_sip_b2b_music).

-export([valid/1, demand/3, conference/3, mark/3, on/1, off/1, playing/1]).
-export([offered/1, settle/1, sendable/3, kept_inactive/3, holder_answer/3]).

%% How many times rtpengine plays the music: as often as its counter goes
%% (an int; media_player.c stops at EOF once it reaches 1), which no call
%% outlasts. repeat-duration would only cut the loop shorter.
-define(LOOP, 2147483647).
%% what rtpengine answers a stop when the file already ended
-define(NOT_PLAYING, <<"Not currently playing media">>).

%% Whether Opts' hold_music, if any, names a file (a binary, not empty)
%% or none (undefined).
-spec valid(map()) -> boolean().
valid(#{hold_music := undefined}) -> true;
valid(#{hold_music := File}) -> is_binary(File) andalso File =/= <<>>;
valid(_Opts) -> true.

%% Play File toward Leg on demand (chappe_sip_b2b:music/3), looped until
%% it is stopped, in place of what plays there; stop stops what plays
%% there. Once the app's music is stopped, or refused, the hold's comes
%% back if the hold calls for it. {error, busy} while a party changes,
%% {error, not_anchored} without an rtpengine session, {error,
%% conference} for a file toward a conference.
-spec demand(
    chappe_sip_b2b_media:leg(), binary() | stop, chappe_sip_b2b_media:state()
) ->
    {ok | {error, term()}, chappe_sip_b2b_media:state()}.
demand(_Leg, _What, #{moving := true} = M) ->
    {{error, busy}, M};
demand(_Leg, _What, #{session := undefined} = M) ->
    {{error, not_anchored}, M};
demand(_Leg, _What, #{mode := direct} = M) ->
    {{error, not_anchored}, M};
demand(Leg, File, #{conference := Conf} = M) when
    is_binary(File), map_get(Leg, Conf)
->
    {{error, conference}, M};
demand(Leg, What, #{refused := Refused} = M) ->
    demanded(Leg, What, M#{refused := maps:remove(Leg, Refused)}).

%% Leg's party is a conference (Is) or a plain party
%% (chappe_sip_b2b:set_conference/3): the music follows at once. {error,
%% busy} while a party changes, whose move sets the mark itself.
-spec conference(
    chappe_sip_b2b_media:leg(), boolean(), chappe_sip_b2b_media:state()
) ->
    {ok | {error, busy}, chappe_sip_b2b_media:state()}.
conference(_Leg, _Is, #{moving := true} = M) ->
    {{error, busy}, M};
conference(Leg, Is, M) ->
    {ok, settle(mark(Leg, Is, M))}.

%% Leg's party is a conference (Is), or no more. The music follows on the
%% next settle.
-spec mark(chappe_sip_b2b_media:leg(), boolean(), chappe_sip_b2b_media:state()) ->
    chappe_sip_b2b_media:state().
mark(Leg, Is, #{conference := Conf} = M) ->
    M#{conference := Conf#{Leg := Is}}.

demanded(Leg, stop, #{music := Music} = M) when is_map_key(Leg, Music) ->
    case stop(Leg, M) of
        {ok, M1} -> {ok, settle(M1)};
        Failed -> Failed
    end;
demanded(_Leg, stop, M) ->
    {ok, M};
demanded(Leg, File, #{music := Music} = M) when is_map_key(Leg, Music) ->
    case stop(Leg, M) of
        {ok, M1} -> demanded(Leg, File, M1);
        Failed -> Failed
    end;
demanded(Leg, File, M) ->
    case play(Leg, app, File, M) of
        {ok, M1} -> {ok, M1};
        {Err, M1} -> {Err, settle(M1)}
    end.

%% A party changed (or stayed): the music follows the call as it is now.
-spec on(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
on(M) ->
    settle(M#{moving := false}).

%% Stop every music: a party is about to change, and nothing starts until
%% on/1.
-spec off(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
off(#{music := Music} = M) ->
    (lists:foldl(fun(Leg, MA) -> element(2, stop(Leg, MA)) end, M, [
        L
     || L <- [a, b], is_map_key(L, Music)
    ]))#{
        moving := true
    }.

%% The file playing toward each party, for info/1.
-spec playing(chappe_sip_b2b_media:state()) ->
    #{chappe_sip_b2b_media:leg() => binary()}.
playing(#{music := Music}) ->
    maps:map(fun(_Leg, {_Origin, File, _Tag}) -> File end, Music).

%% rtpengine took an offer, which is about to go on: the hold music its
%% hold flags no longer call for stops now. What they call for starts once
%% the offer is answered (settle/1).
-spec offered(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
offered(#{moving := true} = M) ->
    M;
offered(M) ->
    lists:foldl(
        fun(Leg, MA) ->
            case {origin(Leg, MA), wanted(Leg, MA)} of
                {hold, undefined} -> element(2, stop(Leg, MA));
                _ -> MA
            end
        end,
        M,
        [a, b]
    ).

%% What each party hears matches the hold flags: the hold's music where
%% they call for it and nothing plays (but a file rtpengine refused for
%% this hold), none where they do not. The app's music stays, but toward
%% a conference, where nothing may play. Music that plays to a tag the
%% leg no longer has (its party changed under a new one) is stopped as
%% well as rtpengine can and dropped: that party left.
-spec settle(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
settle(#{moving := true} = M) ->
    M;
settle(M) ->
    lists:foldl(fun settle/2, M, [a, b]).

settle(Leg, #{tags := Tags, music := Music} = M) ->
    case Music of
        #{Leg := {_, _, Tag}} when Tag =/= map_get(Leg, Tags) ->
            settle(Leg, left(Leg, Tag, M));
        #{} ->
            follow(Leg, M)
    end.

follow(Leg, M) ->
    case hears(Leg, M) of
        true -> follow_hold(Leg, M);
        false -> silence(Leg, M)
    end.

%% a conference: what still plays there is stopped, whoever started it
%% (the app's music when the leg became one, a stop rtpengine failed)
silence(Leg, #{music := Music} = M) when is_map_key(Leg, Music) ->
    element(2, stop(Leg, M));
silence(_Leg, M) ->
    M.

follow_hold(Leg, #{refused := Refused} = M) ->
    case {origin(Leg, M), wanted(Leg, M), maps:get(Leg, Refused, none)} of
        {hold, undefined, _} ->
            element(2, stop(Leg, M));
        {_, undefined, _} ->
            %% the hold ended: its file may be asked again next time
            M#{refused := maps:remove(Leg, Refused)};
        {none, File, File} ->
            M;
        {none, File, _} ->
            case play(Leg, hold, File, M) of
                {ok, M1} -> M1;
                {_, M1} -> M1#{refused := Refused#{Leg => File}}
            end;
        _ ->
            M
    end.

%% Out, rtpengine's SDP of X's offer for the other party: with hold_music,
%% while X holds, the live audio m-lines rtpengine wrote inactive go
%% sendonly, so that party answers recvonly and rtpengine may send it the
%% music. Without hold_music, or toward a conference, Out as it is.
-spec sendable(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> {binary(), chappe_sip_b2b_media:state()}.
sendable(X, Out, #{hold_music := File, hold := H} = M) when is_binary(File) ->
    case
        maps:get(X, H) andalso hears(other(X), M) andalso
            chappe_sip_sdp:inactive_audio(Out)
    of
        [_ | _] = Ns ->
            {chappe_sip_sdp:set_directions(Out, Ns, <<"sendonly">>), M#{
                inactive := {X, Ns}
            }};
        _ ->
            {Out, M}
    end;
sendable(_X, Out, M) ->
    {Out, M}.

%% Out, rtpengine's SDP of Y's answer for the other party, whose offer
%% sendable/3 rewrote: those m-lines stay inactive, as that party offered
%% them (RFC 3264 6.1), in every answer to that offer (a 183's, the
%% 2xx's, a fork's final one).
-spec kept_inactive(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> binary().
kept_inactive(Y, Out, #{inactive := {X, Ns}}) when X =/= Y ->
    chappe_sip_sdp:set_directions(Out, Ns, <<"inactive">>);
kept_inactive(_Y, Out, _M) ->
    Out.

%% Answer, Y's answer to the other party's offer, on its way to
%% rtpengine. When Y holds and the other party, which hears the music,
%% does not, an inactive answer (a phone that holds with a=inactive
%% answers so) would tell rtpengine to send that party nothing, and it
%% would drop the music: those audio m-lines go sendonly, so the music
%% still flows and that party is answered sendonly. Not when that party
%% is a conference, which gets no music.
-spec holder_answer(
    chappe_sip_b2b_media:leg(), binary(), chappe_sip_b2b_media:state()
) -> binary().
holder_answer(
    Y, Answer, #{hold_music := File, hold := H, mode := anchor} = M
) when
    is_binary(File)
->
    case
        maps:get(Y, H) andalso not maps:get(other(Y), H) andalso
            hears(other(Y), M) andalso chappe_sip_sdp:inactive_audio(Answer)
    of
        [_ | _] = Ns ->
            chappe_sip_sdp:set_directions(Answer, Ns, <<"sendonly">>);
        _ ->
            Answer
    end;
holder_answer(_Y, Answer, _M) ->
    Answer.

%% ---- internal ----

%% The music Leg should hear from a hold: the call's hold_music while the
%% other party holds and Leg does not, unless Leg is a conference.
wanted(
    Leg, #{hold_music := File, hold := H, mode := anchor, session := S} = M
) when
    is_binary(File), S =/= undefined
->
    case
        maps:get(other(Leg), H) andalso not maps:get(Leg, H) andalso
            hears(Leg, M)
    of
        true -> File;
        false -> undefined
    end;
wanted(_Leg, _M) ->
    undefined.

%% whether music may go to Leg's party: not to a conference
hears(Leg, #{conference := Conf}) ->
    not maps:get(Leg, Conf).

%% who started what plays toward Leg: hold, app or none
origin(Leg, #{music := Music}) ->
    case Music of
        #{Leg := {Origin, _, _}} -> Origin;
        #{} -> none
    end.

%% rtpengine plays File to Leg's party (its tag now), looped, with what
%% the other party sends it blocked meanwhile (block-egress)
play(Leg, Origin, File, #{tags := Tags, music := Music} = M) ->
    Tag = maps:get(Leg, Tags),
    case cmd(play, Tag, File, M) of
        ok ->
            chappe_sip_b2b_media:event({music, Leg, on}, M),
            {ok, M#{music := Music#{Leg => {Origin, File, Tag}}}};
        {error, Why} = Err ->
            failed(Leg, Why, M),
            {Err, M}
    end.

%% rtpengine stops what plays toward Leg (to the tag it plays to); a
%% file that ended on its own counts as stopped. Any other failure keeps
%% the music on the books, as rtpengine may still play it (and block what
%% the other party sends).
stop(Leg, #{music := Music} = M) ->
    #{Leg := {_, _, Tag}} = Music,
    case cmd(stop, Tag, undefined, M) of
        ok ->
            {ok, stopped(Leg, M)};
        {error, ?NOT_PLAYING} ->
            {ok, stopped(Leg, M)};
        {error, Why} = Err ->
            failed(Leg, Why, M),
            {Err, M}
    end.

stopped(Leg, #{music := Music} = M) ->
    chappe_sip_b2b_media:event({music, Leg, off}, M),
    M#{music := maps:remove(Leg, Music)}.

%% Leg's party changed under a new tag while music played to the old one,
%% Tag: rtpengine is asked to stop it, and the music leaves the books
%% whatever it answers (the old party is gone from the call).
left(Leg, Tag, M) ->
    case cmd(stop, Tag, undefined, M) of
        ok -> ok;
        {error, Why} -> failed(Leg, Why, M)
    end,
    stopped(Leg, M).

failed(Leg, Why, M) ->
    logger:warning("chappe_sip_b2b: music toward ~p failed: ~p", [Leg, Why]),
    chappe_sip_b2b_media:event({music_failed, Leg, Why}, M).

cmd(_Cmd, undefined, _File, _M) ->
    {error, no_party};
cmd(play, Tag, File, #{session := S}) ->
    media(fun() ->
        chappe_sip_media:play(S, #{
            from_tag => Tag,
            file => File,
            repeat_times => ?LOOP,
            flags => [block_egress]
        })
    end);
cmd(stop, Tag, _File, #{session := S}) ->
    media(fun() -> chappe_sip_media:stop_play(S, #{from_tag => Tag}) end).

%% the session's process may be gone with the call
media(F) ->
    try
        F()
    catch
        exit:Why -> {error, Why}
    end.

other(a) -> b;
other(b) -> a.
