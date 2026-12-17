-module(damage_pkg_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) ->
    {ok, {#{}, [#{id => damage_pkg, start => {damage_pkg, start_link, []}}]}}.
