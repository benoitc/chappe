%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc OTP application callback for chappe_dsp.
-module(chappe_dsp_app).
-behaviour(application).

-export([start/2, stop/1]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_StartType, _StartArgs) ->
    chappe_dsp_sup:start_link().

-spec stop(term()) -> ok.
stop(_State) ->
    ok.
