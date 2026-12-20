-module(erm_workout).
-author("Steven Joseph <steven@damagebdd.com>").

%% Keep existing shell commands pointed at the same GTKGS Gym session.
-export([start/1, show/0, close/0, show_legacy/0, close_legacy/0]).

start(_Config) -> show().
show() -> erm_gym:show().
close() -> erm_gym:close().
show_legacy() -> show().
close_legacy() -> close().
