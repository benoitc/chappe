%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc Supervisory call-progress tone descriptors for libspandsp super_tone_rx.
%%
%% Provides built-in European (French ARCEP `fr', ETSI ES 201 970 `etsi',
%% UK `uk') and North American (`us') profiles alongside custom tone specs.
-module(chappe_dsp_tones).

-export([profile/1, resolve/1, profiles/0]).

-export_type([profile_name/0, tone_elem/0, tone_spec/0]).

-type profile_name() :: fr | etsi | uk | us.
%% `{F1, F2, MinMs, MaxMs}' where `-1' denotes silence or single-frequency.
-type tone_elem() :: {
    integer(), integer(), non_neg_integer(), non_neg_integer()
}.
-type tone_spec() :: #{name := binary(), elements := [tone_elem()]}.

%% Built-in regional tone profile names.
-spec profiles() -> [profile_name()].
profiles() ->
    [fr, etsi, uk, us].

%% Built-in regional tone descriptor list.
%% Note: libspandsp super_tone_rx uses 0 for silence / single-frequency f2.
-spec profile(profile_name()) -> [tone_spec()].
profile(fr) -> fr();
profile(etsi) -> etsi();
profile(uk) -> uk();
profile(us) -> us().

fr() ->
    %% France (ARCEP / ETSI 440 Hz plan):
    %% dial 440 Hz steady (> 2.2 s so 1.5 s ring and 0.5 s busy never clash),
    %% ring 1.5 s on / 3.5 s off, busy 0.5 s / 0.5 s,
    %% congestion 0.25 s / 0.25 s, SIT 950 / 1400 / 1800 Hz.
    [
        #{name => <<"dial">>, elements => [{440, 0, 2200, 0}]},
        #{
            name => <<"ring">>,
            elements => [{440, 0, 1200, 1800}, {0, 0, 3000, 4000}]
        },
        #{
            name => <<"busy">>,
            elements => [{440, 0, 350, 650}, {0, 0, 350, 650}]
        },
        #{
            name => <<"congestion">>,
            elements => [{440, 0, 160, 340}, {0, 0, 160, 340}]
        },
        sit_etsi()
    ].

etsi() ->
    %% ETSI ES 201 970 / ITU-T E.180 European 425 Hz plan.
    [
        #{name => <<"dial">>, elements => [{425, 0, 2200, 0}]},
        #{
            name => <<"ring">>,
            elements => [{425, 0, 750, 1250}, {0, 0, 3500, 4500}]
        },
        #{
            name => <<"busy">>,
            elements => [{425, 0, 350, 650}, {0, 0, 350, 650}]
        },
        #{
            name => <<"congestion">>,
            elements => [{425, 0, 160, 340}, {0, 0, 160, 340}]
        },
        sit_etsi()
    ].

uk() ->
    %% UK BT SIN 350 plan.
    [
        #{name => <<"dial">>, elements => [{350, 440, 1200, 0}]},
        #{
            name => <<"ring">>,
            elements => [
                {400, 450, 300, 500},
                {0, 0, 120, 300},
                {400, 450, 300, 500},
                {0, 0, 1700, 2300}
            ]
        },
        #{
            name => <<"busy">>,
            elements => [{400, 0, 280, 470}, {0, 0, 280, 470}]
        },
        #{name => <<"nu">>, elements => [{400, 0, 1500, 0}]}
    ].

us() ->
    %% North American NANP plan.
    [
        #{name => <<"dial">>, elements => [{350, 440, 1200, 0}]},
        #{
            name => <<"ring">>,
            elements => [{440, 480, 1700, 2300}, {0, 0, 3500, 4500}]
        },
        #{
            name => <<"busy">>,
            elements => [{480, 620, 350, 650}, {0, 0, 350, 650}]
        },
        #{
            name => <<"reorder">>,
            elements => [{480, 620, 160, 340}, {0, 0, 160, 340}]
        },
        #{
            name => <<"sit">>,
            elements => [
                {950, 0, 220, 430},
                {1400, 0, 220, 430},
                {1800, 0, 220, 430}
            ]
        }
    ].

%% Resolve a profile atom, binary/string name, or explicit list of tone specs.
-spec resolve(profile_name() | iodata() | [tone_spec()]) ->
    {ok, [tone_spec()]} | {error, term()}.
resolve(fr) ->
    {ok, profile(fr)};
resolve(etsi) ->
    {ok, profile(etsi)};
resolve(uk) ->
    {ok, profile(uk)};
resolve(us) ->
    {ok, profile(us)};
resolve(default) ->
    {ok, profile(etsi)};
resolve(Specs) when is_list(Specs) ->
    case is_charlist(Specs) of
        true -> resolve_name(list_to_binary(Specs));
        false -> validate_specs(Specs)
    end;
resolve(Name) when is_binary(Name) ->
    resolve_name(Name);
resolve(_) ->
    {error, bad_tone_profile}.

sit_etsi() ->
    #{
        name => <<"sit">>,
        elements => [
            {950, 0, 250, 420},
            {1400, 0, 250, 420},
            {1800, 0, 250, 420}
        ]
    }.

resolve_name(Bin) ->
    case string:lowercase(Bin) of
        <<"fr">> -> {ok, profile(fr)};
        <<"france">> -> {ok, profile(fr)};
        <<"etsi">> -> {ok, profile(etsi)};
        <<"eu">> -> {ok, profile(etsi)};
        <<"default">> -> {ok, profile(etsi)};
        <<"uk">> -> {ok, profile(uk)};
        <<"gb">> -> {ok, profile(uk)};
        <<"us">> -> {ok, profile(us)};
        <<"north_america">> -> {ok, profile(us)};
        _ -> {error, {unknown_tone_profile, Bin}}
    end.

is_charlist([]) -> false;
is_charlist([H | _]) -> is_integer(H) andalso H >= 32 andalso H =< 126.

validate_specs([]) ->
    {error, empty_tones};
validate_specs(Specs) when length(Specs) > 32 ->
    {error, too_many_tones};
validate_specs(Specs) ->
    validate_each(Specs, []).

validate_each([], Acc) ->
    {ok, lists:reverse(Acc)};
validate_each([#{name := Name, elements := Elems} | Rest], Acc) ->
    case {normalize_name(Name), validate_elems(Elems)} of
        {{ok, Bin}, ok} ->
            validate_each(Rest, [#{name => Bin, elements => Elems} | Acc]);
        {{error, _} = Err, _} ->
            Err;
        {_, {error, _} = Err} ->
            Err
    end;
validate_each(_, _Acc) ->
    {error, bad_tone_spec}.

normalize_name(Bin) when
    is_binary(Bin), byte_size(Bin) > 0, byte_size(Bin) < 64
->
    {ok, Bin};
normalize_name(Atom) when is_atom(Atom) ->
    normalize_name(atom_to_binary(Atom, utf8));
normalize_name(_) ->
    {error, bad_tone_name}.

validate_elems([]) ->
    {error, empty_tone_elements};
validate_elems(Elems) when length(Elems) > 16 ->
    {error, too_many_tone_elements};
validate_elems(Elems) ->
    case lists:all(fun valid_elem/1, Elems) of
        true -> ok;
        false -> {error, bad_tone_element}
    end.

valid_elem({F1, F2, Min, Max}) when
    is_integer(F1),
    F1 >= -1,
    F1 =< 3800,
    is_integer(F2),
    F2 >= -1,
    F2 =< 3800,
    is_integer(Min),
    Min >= 0,
    Min =< 65535,
    is_integer(Max),
    Max >= 0,
    Max =< 65535
->
    true;
valid_elem(_) ->
    false.
