%% Test-only stylesheet acknowledgements. The shared deterministic backend
%% exercises widget ownership/events; it never claims to render CSS or pixels.
-module(erm_games_ui_fake).
-behaviour(gtknode4_backend).
-export([games/2, init/1, handle_command/2, handle_cast/2, terminate/2]).
init(O) -> gtknode4_fake:init(O).
handle_command({set_stylesheet, _, _}, S) -> {reply, ok, S};
handle_command({remove_stylesheet, _}, S) -> {reply, ok, S};
handle_command(C, S) -> gtknode4_fake:handle_command(C, S).
handle_cast(C, S) -> gtknode4_fake:handle_cast(C, S).
terminate(R, S) -> gtknode4_fake:terminate(R, S).

%% Registered after the real service has stopped. The production public
%% launch functions still run, but the test owns their replies and snapshots.
games(Owner, Games) ->
    receive
        {'$gen_call', From, snapshot} ->
            gen_server:reply(From, #{games => Games}),
            games(Owner, Games);
        {'$gen_call', From, {set_games, Next}} ->
            gen_server:reply(From, ok),
            games(Owner, Next);
        {'$gen_call', From, {launch, Id}} ->
            Owner ! {launch_request, From, Id, normal},
            games(Owner, Games);
        {'$gen_call', From, {launch, Id, Mode}} ->
            Owner ! {launch_request, From, Id, Mode},
            games(Owner, Games);
        {'$gen_call', From, {log, Id}} ->
            Owner ! {log_request, Id},
            gen_server:reply(From, <<"ECAI test launch failed">>),
            games(Owner, Games)
    end.
