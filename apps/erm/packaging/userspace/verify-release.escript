#!/usr/bin/env escript
%%! -noshell
-mode(compile).
%% Verify the generated boot graph, not only the requested relx goals.
main([Root]) ->
    try
        {ok, Data} = file:read_file(filename:join([Root, "releases", "start_erl.data"])),
        [_Erts, Vsn] = string:lexemes(binary_to_list(Data), " \t\r\n"),
        Script = filename:join([Root, "releases", Vsn, "start.script"]),
        {ok, [{script, {_, _}, Instructions}]} = file:consult(Script),
        Started = lists:usort(lists:filtermap(fun started_app/1, Instructions)),
        %% Fail closed if a future dependency accidentally pulls a system
        %% service into the desktop boot graph. Review new local dependencies
        %% explicitly instead of accepting every app except today's services.
        %% Source reload intentionally uses the OTP compiler in the user VM.
        %% It is a local runtime dependency, not the Damage/ECAI service graph.
        Allowed = [kernel, stdlib, sasl, compiler, crypto, inets, ssl, asn1, public_key,
                   jsx, gproc, erlexec, cowboy, cowlib, ranch, trails,
                   cowboy_swagger, erm_user],
        case Started -- Allowed of
            [] -> ok;
            Unexpected -> error({unexpected_started_applications, Unexpected})
        end,
        case lists:member(erm_user, Started) of
            true -> ok;
            false -> error(erm_user_not_started)
        end,
        Launcher = filename:join([Root, "bin", "erm-user"]),
        case filelib:is_regular(Launcher) of
            true -> ok;
            false -> error({missing_userspace_launcher, Launcher})
        end,
        verify_lens_verifier(Root, Instructions),
        io:format("ERM userspace boot graph verified; Lens verifier present; started apps: ~p~n", [Started])
    catch
        Class:Reason ->
            io:format(standard_error, "ERM userspace release verification failed: ~p:~p~n", [Class, Reason]),
            halt(1)
    end;
main(_) ->
    io:format(standard_error, "usage: verify-release.escript RELEASE_DIRECTORY~n", []),
    halt(64).

started_app({apply, {application, Start, [App | _]}})
    when Start =:= start_boot; Start =:= start -> {true, App};
started_app(_) -> false.

%% Inspect the selected release, not the build VM's code path. Merely finding
%% the dependency in _build/default or on the host cannot make it usable by the
%% installed user service. No verifier code executes during packaging checks.
verify_lens_verifier(Root, Instructions) ->
    case filelib:wildcard(filename:join([Root, "lib", "*", "ebin", "nostrlib_schnorr.beam"])) of
        [Beam] ->
            case beam_lib:chunks(Beam, [exports]) of
                {ok, {nostrlib_schnorr, [{exports, Exports}]}} ->
                    case lists:member({verify, 3}, Exports) of
                        true -> ok;
                        false -> error(lens_verifier_verify3_missing)
                    end;
                _ -> error(lens_verifier_invalid_beam)
            end,
            AppDir = filename:basename(filename:dirname(filename:dirname(Beam))),
            Suffix = filename:split(filename:join(["lib", AppDir, "ebin"])),
            BootPaths = lists:append([Paths || {path, Paths} <- Instructions]),
            case lists:any(fun(P) -> lists:suffix(Suffix, filename:split(P)) end, BootPaths) of
                true -> ok;
                false -> error(lens_verifier_not_on_boot_code_path)
            end,
            Preloaded = lists:append([Modules || {primLoad, Modules} <- Instructions]),
            case lists:member(nostrlib_schnorr, Preloaded) of
                true -> ok;
                false -> error(lens_verifier_not_in_boot_modules)
            end;
        [] -> error({lens_verifier_missing,
            "Include {nostrlib, load} in this release and ensure its source/dependency is present"});
        _ -> error(lens_verifier_multiple_versions)
    end.
