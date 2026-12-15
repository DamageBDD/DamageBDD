-module(damage_ntfy_sup).
-license("Apache-2.0").
-behaviour(supervisor).
-export([child_spec/0,start_link/0,init/1]).
child_spec() -> #{id => ?MODULE,start => {?MODULE,start_link,[]},
    restart => permanent,shutdown => infinity,type => supervisor,modules => [?MODULE]}.
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    {ok,{{rest_for_one,5,30},[
        #{id => damage_ntfy_admin,start => {damage_ntfy_admin,start_link,[]},
          restart => permanent,shutdown => 10000,type => worker,modules => [damage_ntfy_admin]},
        #{id => damage_ntfy_runtime_sup,start => {damage_ntfy_runtime_sup,start_link,[]},
          restart => permanent,shutdown => infinity,type => supervisor,
          modules => [damage_ntfy_runtime_sup]}
    ]}}.
