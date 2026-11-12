-module(damage_jabber_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) ->
    ok = damage_jabber:validate_config(damage_jabber:config()),
    Children = [child(damage_jabber_store), child(damage_jabber_sync), child(damage_chat_worker)],
    {ok, {{rest_for_one, 3, 30}, Children}}.
child(M) -> #{id => M, start => {M, start_link, []}, restart => permanent,
              shutdown => 10000, type => worker, modules => [M]}.
