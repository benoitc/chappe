%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% chappe_sip_siprec_tap:wideband/1: which party the SIPREC client offers
%% L16 for, from the codecs its leg was answered with.
-module(chappe_sip_siprec_tap_tests).

-include_lib("eunit/include/eunit.hrl").

-define(W, chappe_sip_siprec_tap:wideband).

%% req: SIPREC-01
wideband_test() ->
    %% G.722 (an 8000 clock for 16 kHz audio), Opus, L16 at 16 kHz
    ?assert(?W([<<"G722">>, <<"PCMU">>])),
    ?assert(?W([<<"G722/8000">>])),
    ?assert(?W([<<"opus/48000/2">>, <<"telephone-event/48000">>])),
    ?assert(?W([<<"L16/16000">>])),
    %% telephone-event and comfort noise are no audio codec
    ?assert(?W([<<"telephone-event/8000">>, <<"CN">>, <<"G722">>])),
    %% the first codec rules: a G.711 party listing G.722 second is not
    ?assertNot(?W([<<"PCMU">>, <<"G722">>])),
    ?assertNot(?W([<<"PCMA/8000">>])),
    ?assertNot(?W([<<"L16/8000">>])),
    ?assertNot(?W([<<"telephone-event/8000">>])),
    ?assertNot(?W([])).
