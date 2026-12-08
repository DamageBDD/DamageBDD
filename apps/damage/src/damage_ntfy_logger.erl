%% OTP logger adapter: supervisor report metadata only, never report bodies/reasons.
-module(damage_ntfy_logger).
-license("Apache-2.0").
-export([adding_handler/1,removing_handler/1,changing_config/3,log/2]).
adding_handler(C) -> {ok,C}.
removing_handler(_) -> ok.
changing_config(_,_,New) -> {ok,New}.
log(#{msg := {report,#{label := {supervisor,_},report := R}}},_) when is_list(R) ->
    try
        Sup = case proplists:get_value(supervisor,R) of {_,Name} when is_atom(Name) -> Name; _ -> undefined end,
        NameBin = atom_to_binary(Sup,utf8),
        Relevant = case NameBin of <<"damage_ntfy",_/binary>> -> false;
            <<"damage_",_/binary>> -> true; <<"ecai_",_/binary>> -> true; _ -> false end,
        Reason = proplists:get_value(reason,R),
        Graceful = case Reason of normal -> true; shutdown -> true; {shutdown,_} -> true; _ -> false end,
        case Relevant andalso not Graceful of
            true ->
                Offender = proplists:get_value(offender,R,[]),
                ID = proplists:get_value(id,Offender,worker),
                _ = damage_ntfy_events:system(supervisor_child_terminated,#{component => ID});
            false -> ok
        end
    catch _:_ -> ok end,
    ok;
log(_,_) -> ok.
