-module(damage_pkg_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_, _) -> damage_pkg_sup:start_link().
stop(_) -> ok.
