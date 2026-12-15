%% Restarting this subtree never restarts DamageBDD's listener or workers.
-module(damage_ntfy_runtime_sup).
-license("Apache-2.0").
-behaviour(supervisor).
-export([start_link/0,init/1]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    C = damage_ntfy_config:get(), ok = damage_ntfy_config:validate(C),
    Children = case maps:get(enabled,C) of
        false -> [];
        true -> [#{id => M,start => {M,start_link,[]},restart => permanent,
            shutdown => 10000,type => worker,modules => [M]}
            || M <- [damage_ntfy,damage_ntfy_monitor]]
    end,
    {ok,{{rest_for_one,5,30},Children}}.
