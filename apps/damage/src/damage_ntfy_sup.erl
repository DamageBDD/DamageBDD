-module(damage_ntfy_sup).
-license("Apache-2.0").
-behaviour(supervisor).
-export([child_spec/0,start_link/0,init/1]).
child_spec() -> #{id => ?MODULE,start => {?MODULE,start_link,[]},
    restart => permanent,shutdown => infinity,type => supervisor,modules => [?MODULE]}.
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    C = damage_ntfy_config:get(),
    case damage_ntfy_config:validate(C) of
        ok ->
            Children = case maps:get(enabled,C) of
                false -> [];
                true -> [#{id => M,start => {M,start_link,[]},restart => permanent,
                    shutdown => 10000,type => worker,modules => [M]}
                    || M <- [damage_ntfy,damage_ntfy_monitor]]
            end,
            {ok,{{rest_for_one,5,30},Children}};
        {error,R} -> exit(R)
    end.
