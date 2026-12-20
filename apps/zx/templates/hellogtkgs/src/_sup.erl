-module(〘*PREFIX*〙_sup).
-behaviour(supervisor).
〘*AUTHOR*〙
〘*COPYRIGHT*〙
〘*LICENSE*〙

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link(?MODULE, []).

init([]) ->
    %% Reuse an existing session. Only own the renderer when running standalone.
    Renderer = case {whereis(erm_sup), whereis(gtkgs)} of
        {undefined, undefined} ->
            [#{id => gtknode4_sup, type => supervisor,
               start => {gtknode4_sup, start_link, []}}];
        _ -> []
    end,
    Window = #{id => window, start => {〘*PREFIX*〙_window, start_link, []},
               restart => transient, significant => true},
    {ok, {#{strategy => rest_for_one, auto_shutdown => any_significant},
          Renderer ++ [Window]}}.
