%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% The borrower's side of an attended join (chappe_sip_b2b_join:lend/1)
%% against a lender that speaks the reply of earlier releases.
-module(chappe_sip_b2b_join_tests).

-include_lib("eunit/include/eunit.hrl").

%% A lender of an earlier release knows only {detach, D} and answers {ok,
%% Leg}; anything else is badarg. The leg is still lent, as no conference.
old_lender_still_lends_test() ->
    Ref = make_ref(),
    Lender = spawn_link(fun() -> old_lender(Ref) end),
    ?assertEqual(
        {ok, {Lender, Ref}, lent_leg, false},
        chappe_sip_b2b_join:lend(#{dialog2 => named, b2b2 => {Lender, Ref}})
    ),
    unlink(Lender),
    exit(Lender, kill).

old_lender(Ref) ->
    receive
        {chappe_sip_b2b, Ref, {call, {Pid, Tag}, {detach, named}}} ->
            Pid ! {Tag, {ok, lent_leg}};
        {chappe_sip_b2b, Ref, {call, {Pid, Tag}, _Req}} ->
            Pid ! {Tag, {error, badarg}}
    end,
    old_lender(Ref).
