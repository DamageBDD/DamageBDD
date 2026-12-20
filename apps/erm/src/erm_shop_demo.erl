%% Use the GTKGS sample catalogue even when the desktop has a live merchant.
-module(erm_shop_demo).
-export([start/0, start_link/0, stop/1]).

start() -> open(start).
start_link() -> open(start_link).

open(Start) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:Start({local, erm_shop}, erm_shop, preview, []);
        Error -> Error
    end.

stop(Pid) when is_pid(Pid) ->
    case whereis(erm_shop) of
        Pid -> gen_server:call(Pid, stop_preview);
        _ -> {error, not_preview}
    end.
