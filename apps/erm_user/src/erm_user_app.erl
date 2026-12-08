-module(erm_user_app).
-behaviour(application).
-export([start/2, stop/1]).
start(_Type, _Args) ->
    try erm_user_config:prepare() of
        ok -> erm_user_sup:start_link();
        {error, Reason} = Error ->
            logger:error("ERM userspace initialization failed: ~p", [reason_category(Reason)]),
            Error
    catch
        Class:Reason ->
            %% Keep startup failures diagnosable without dumping config,
            %% credentials or exception arguments into the console log.
            logger:error("ERM userspace initialization failed (~p): ~p",
                         [Class, reason_category(Reason)]),
            {error, userspace_initialization_failed}
    end.
stop(_State) -> ok.

reason_category(Reason) when is_atom(Reason) -> Reason;
reason_category(Reason) when is_tuple(Reason), tuple_size(Reason) > 0,
                             is_atom(element(1, Reason)) -> element(1, Reason);
reason_category(_) -> initialization_failed.
