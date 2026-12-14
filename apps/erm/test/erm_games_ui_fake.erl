%% Test-only stylesheet acknowledgements. The shared deterministic backend
%% exercises widget ownership/events; it never claims to render CSS or pixels.
-module(erm_games_ui_fake).
-behaviour(gtknode4_backend).
-export([init/1, handle_command/2, handle_cast/2, terminate/2]).
init(O) -> gtknode4_fake:init(O).
handle_command({set_stylesheet, _, _}, S) -> {reply, ok, S};
handle_command({remove_stylesheet, _}, S) -> {reply, ok, S};
handle_command(C, S) -> gtknode4_fake:handle_command(C, S).
handle_cast(C, S) -> gtknode4_fake:handle_cast(C, S).
terminate(R, S) -> gtknode4_fake:terminate(R, S).
