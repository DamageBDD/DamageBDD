-module(erm_dm_sup).
-behaviour(supervisor).

-export([start_link/0, start_link/1, start_gtk/0, init/1]).

start_link() -> start_link(erm_dm_config:get(mode, greeter)).
start_link(Mode) -> supervisor:start_link({local, ?MODULE}, ?MODULE, [Mode]).

%% Called only after the greeter owns a validated X display. The standalone
%% login VM does not start erm.app, Damage, or the ordinary desktop supervisor.
start_gtk() ->
    Child = #{id => gtknode4_sup, start => {gtknode4_sup, start_link, []},
              restart => permanent, shutdown => 10000, type => supervisor,
              modules => [gtknode4_sup]},
    case supervisor:start_child(?MODULE, Child) of
        {ok, Pid} -> {ok, Pid};
        {error, {already_started, Pid}} -> {ok, Pid};
        {error, already_present} -> supervisor:restart_child(?MODULE, gtknode4_sup);
        Other -> Other
    end.

init([Mode]) ->
    Catalog = worker(erm_dm_sessions),
    Children = case Mode of
        greeter ->
            [Catalog, worker(erm_dm_auth), worker(erm_dm_ui),
             lifetime(erm_dm_greeter_host)];
        session_host ->
            [Catalog, lifetime(erm_dm_session_host)]
    end,
    %% Exiting a WM is logout, not a request to restart that WM. The fixed
    %% launcher monitors this supervisor and exits, returning control to greetd.
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10,
            auto_shutdown => any_significant}, Children}}.

worker(Module) ->
    #{id => Module, start => {Module, start_link, []}, restart => permanent,
      shutdown => 5000, type => worker, modules => [Module]}.

lifetime(Module) ->
    (worker(Module))#{restart => temporary, significant => true,
                      shutdown => 30000}.
