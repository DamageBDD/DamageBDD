-module(damage_tls_sup).
-behaviour(supervisor).
-license("Apache-2.0").
-export([start_link/0, child_spec/0, ensure_started/0, init/1]).

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
      shutdown => infinity, type => supervisor, modules => [?MODULE]}.
start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).
init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 3, period => 10},
          [#{id => damage_tls_guard, start => {damage_tls_guard, start_link, []},
             restart => permanent, shutdown => 5000, type => worker,
             modules => [damage_tls_guard]}]}}.

%% Integrate without rewriting an unavailable/current damage_sup source file.
%% Static inclusion of child_spec() in damage_sup is also supported.
ensure_started() ->
    case whereis(?MODULE) of
        P when is_pid(P) -> ok;
        undefined ->
            case whereis(damage_sup) of
                undefined -> {error, damage_supervisor_not_running};
                _ ->
                    case supervisor:start_child(damage_sup, child_spec()) of
                        {ok, _} -> ok;
                        {ok, _, _} -> ok;
                        {error, {already_started, _}} -> ok;
                        {error, already_present} ->
                            case supervisor:restart_child(damage_sup, ?MODULE) of
                                {ok, _} -> ok;
                                {ok, _, _} -> ok;
                                {error, running} -> ok;
                                _ -> {error, tls_supervisor_start_failed}
                            end;
                        _ -> {error, tls_supervisor_start_failed}
                    end
            end
    end.
