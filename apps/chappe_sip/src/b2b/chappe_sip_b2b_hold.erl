%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc The hold flags of a B2BUA call, on its media state
%% (chappe_sip_b2b_media).
%%
%% A leg holds by its own offers: one whose live streams all stop
%% receiving (RFC 3264 8.4) puts it on hold, the next one that receives
%% takes it off. An answer never does, nor does the offer of a move,
%% which is made from the staying party's last SDP (its answer to a hold,
%% maybe). The flag changes with the offer, so the music
%% (chappe_sip_b2b_music) follows it at once; when the offer fails (the
%% far leg, rtpengine or the app's hook refuses it or its answer), the
%% flag goes back. The notify process hears {hold | unhold, Leg} once the
%% far side accepted the offer, with the answer that completes it
%% (answered/1): a refused hold or resume is never announced.
-module(chappe_sip_b2b_hold).

-export([offered/4, answered/1, undo/1]).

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
    case chappe_sip_sdp:is_t38(Sdp) of
        true ->
            M#{undo := undefined};
        false ->
            New = chappe_sip_sdp:on_hold(Sdp),
            case maps:get(X, H) of
                New -> M#{undo := undefined};
                Old -> M#{hold := H#{X => New}, undo := {X, Old}}
            end
    end.

%% The offer on its way was answered and the call took the answer: the
%% flag it changed stays, and the notify process hears of it.
-spec answered(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
answered(#{undo := {X, _Old}, hold := H} = M) ->
    chappe_sip_b2b_media:event(event(X, maps:get(X, H)), M),
    M#{undo := undefined};
answered(M) ->
    M.

%% The offer on its way failed: the flag it changed goes back, and the
%% notify process, which never heard of the change, hears nothing.
-spec undo(chappe_sip_b2b_media:state()) -> chappe_sip_b2b_media:state().
undo(#{undo := {X, Old}, hold := H} = M) ->
    M#{hold := H#{X => Old}, undo := undefined};
undo(M) ->
    M.

event(X, true) -> {hold, X};
event(X, false) -> {unhold, X}.
