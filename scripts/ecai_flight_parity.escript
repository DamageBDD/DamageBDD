#!/usr/bin/env escript
%%! -noshell
%% Export all native router cases for the separate Python verifier.
main(Args) ->
    {RequireNative,Out}=case Args of
        ["--native",Path]->{true,Path};[Path]->{false,Path};
        _->io:format("Usage: escript scripts/ecai_flight_parity.escript [--native] output.json~n"),halt(2)
    end,
    Dirs=filelib:wildcard("_build/test/lib/*/ebin")++filelib:wildcard("_build/default/lib/*/ebin"),
    code:add_paths(Dirs),
    try
        {ok,_}=application:ensure_all_started(crypto),
        Mode=ecai_flight_identity:mode(),
        case RequireNative andalso Mode=/=native_ecai of true->error(native_ecai_nif_unavailable);false->ok end,
        F=ecai_flight_fixture:get(),I=ecai_flight_router:build_index(F,Mode),
        Reports=[begin
            {ok,R}=ecai_flight_router:plan(#{<<"scenario">>=>maps:get(<<"id">>,S),
                <<"objective">>=>Obj,<<"tick">>=>Tick},F,I),R
        end || S<-maps:get(<<"scenarios">>,F),Obj<-[<<"time">>,<<"fuel">>],Tick<-lists:seq(0,3)],
        ok=file:write_file(Out,json:encode(Reports)),
        io:format("Wrote ~p native-router cases, index mode ~p, to ~s~n",[length(Reports),Mode,Out])
    catch Class:Why ->io:format("Flight parity export failed: ~p:~p~n",[Class,Why]),halt(1) end.
