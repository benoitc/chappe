%% Copyright 2026 Benoit Chesneau
%% SPDX-License-Identifier: Apache-2.0

%% @doc Dynamic supervisor for per-watcher NOTIFY senders
%% (chappe_sip_notify_sender).
%%
%% Each child is temporary: a crashed sender is not restarted blindly by the
%% supervisor; its owner (chappe_sip_notifier or a chappe_sip_focus owner)
%% monitors it and starts a replacement on the next notification if the
%% dialog is still alive. Senders are started on the dialog's node so a
%% remote owner can drive notifications cleanly across distribution.
-module(chappe_sip_notify_sender_sup).
-behaviour(supervisor).

-export([start_link/0, start_sender/3]).
-export([init/1]).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec start_sender(pid(), chappe_sip_dialog:dialog(), map()) ->
    {ok, pid()} | {error, term()}.
start_sender(Owner, Dialog, Opts) when is_pid(Owner), is_map(Opts) ->
    Target = target_sup(Dialog),
    supervisor:start_child(Target, [Owner, Dialog, Opts]).

target_sup(Dialog) ->
    Node = node(chappe_sip_dialog:pid(Dialog)),
    case Node =:= node() of
        true -> ?MODULE;
        false -> {?MODULE, Node}
    end.

init([]) ->
    Child = #{
        id => chappe_sip_notify_sender,
        start => {chappe_sip_notify_sender, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [chappe_sip_notify_sender]
    },
    {ok,
        {#{strategy => simple_one_for_one, intensity => 10, period => 10}, [
            Child
        ]}}.
