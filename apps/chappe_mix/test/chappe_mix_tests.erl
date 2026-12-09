%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% Entry point paired with chappe_mix so `rebar3 eunit --app=chappe_mix'
%% runs the standalone helper and golden test modules without skipping
%% them or running them twice under `rebar3 eunit'.
-module(chappe_mix_tests).

-include_lib("eunit/include/eunit.hrl").

band_test_() ->
    chappe_mix_band_tests:all().

gaps_test_() ->
    chappe_mix_gaps_tests:all().

golden_test_() ->
    chappe_mix_golden_tests:all().
