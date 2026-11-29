%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The hold flags of a B2BUA call, on its media state
%% (chappe_sip_b2b_media).
%%
%% A leg holds by its own offers: one whose live streams all stop
%% receiving (RFC 3264 8.4) puts it on hold, the next one that receives
%% takes it off. An answer never does, nor does the offer of a move,
%% which is made from the staying party's last SDP (its answer to a hold,
%% maybe). The flag changes with the offer, and the notify process hears
%% {hold | unhold, Leg} then; when the offer fails (the far leg, rtpengine
%% or the app's hook refuses it or its answer), the flag goes back and the
%% notify process hears the change back.
-module(chappe_sip_b2b_hold).

-export([offered/4, undo/1, back/2]).

%% X's offer Sdp on its way: X's flag follows it, the flag it had is kept
%% to go back to (undo/1).
-spec offered(
    chappe_sip_b2b_media:leg(),
    binary(),
    chappe_sip_b2b_media:keep(),
    chappe_sip_b2b_media:state()
) -> chappe_sip_b2b_media:state().
offered(_X, _Sdp, {move, _}, M) ->
    M#{undo := undefined};
offered(_X, <<>>, _Keep, M) ->
    M#{undo := undefined};
offered(X, Sdp, _Keep, #{hold := H} = M) ->
    New = chappe_sip_sdp:on_hold(Sdp),
    case maps:get(X, H) of
        New ->
            M#{undo := undefined};
        Old ->
            chappe_sip_b2b_media:event(event(X, New), M),
            M#{hold := H#{X => New}, undo := {X, Old}}
    end.

%% The offer on its way failed: the flag it changed goes back, and the
%% notify process hears it.
-spec undo(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
undo(#{undo := {X, Old}, hold := H} = M) ->
    chappe_sip_b2b_media:event(event(X, Old), M),
    M#{hold := H#{X => Old}, undo := undefined};
undo(M) ->
    M.

%% The flags go back from M's to Old's (a set_media/2 that failed): the
%% notify process hears each one that changes back.
-spec back(chappe_sip_b2b_media:state(), chappe_sip_b2b_media:state()) -> ok.
back(#{hold := OldH}, #{hold := H} = M) ->
    _ = [
        chappe_sip_b2b_media:event(event(L, maps:get(L, OldH)), M)
     || L <- [a, b], maps:get(L, OldH) =/= maps:get(L, H)
    ],
    ok.

event(X, true) -> {hold, X};
event(X, false) -> {unhold, X}.
