%% Keep the standalone GymApp shell entry point on ERM's shared GTKGS window.
-module(gymapp_gtkgs).
-export([start/0, stop/1]).

-spec start() -> {ok, pid()} | {error, term()}.
start() -> erm_gym:show().

-spec stop(pid()) -> ok | {error, term()}.
stop(Pid) when is_pid(Pid) ->
    case whereis(erm_gym) of
        %% Never stop a newer window if this one closes between calls.
        Pid ->
            try gen_server:stop(Pid)
            catch exit:noproc -> {error, noproc} end;
        _ -> {error, noproc}
    end.
