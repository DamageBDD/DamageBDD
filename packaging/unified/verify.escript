#!/usr/bin/env escript
%%! +S 1:1 -noshell -noinput
%% Verify what ERTS will boot, including changes that never reached start.script.
-mode(compile).

main([Node, Desktop]) ->
    {Identity, N} = boot(Node, damage),
    {Identity, U} = boot(Desktop, erm_user),
    [damage, ecai] = roles(N),
    [erm_user] = roles(U),
    %% Also reject dormant service applications accidentally bundled in ERM.
    [] = [A || A <- [damage, ecai, nosternity], installed(Desktop, A)],
    false = installed(Node, erm_user),
    io:format("Verified Damage + ECAI and ERM boots for ~p~n", [Identity]).

boot(Root, Name) ->
    Releases = filename:join(Root, "releases"),
    {ok, Data} = file:read_file(filename:join(Releases, "start_erl.data")),
    [Erts, Vsn] = string:lexemes(binary_to_list(Data), " \t\r\n"),
    Dir = filename:join(Releases, Vsn),
    {ok, [Script]} = file:consult(filename:join(Dir, "start.script")),
    {ok, Binary} = file:read_file(filename:join(Dir, "start.boot")),
    Script = binary_to_term(Binary),
    {script, {Title, Vsn}, Ops} = Script,
    true = (Title =:= atom_to_list(Name) orelse Title =:= Name),
    {ok, [Config]} = file:consult(filename:join(Dir, "sys.config")),
    {ok, Args} = file:read_file(filename:join(Dir, "vm.args")),
    case Name of
        damage ->
            nomatch = re:run(Args, <<"(?m)^\\s*-setcookie\\b">>),
            %% relx's foreground launcher may prefer this alias.
            case file:read_file(filename:join(Dir, "damage.boot")) of
                {ok, Binary} -> ok;
                {error, enoent} -> ok
            end;
        erm_user ->
            [] = [K || {K,_} <- Config, lists:member(K, [damage, ecai, nosternity])],
            nomatch = re:run(Args, <<"(?m)^\\s*-(s?name|setcookie|args_file|config)\\b">>)
    end,
    {{Erts, Vsn}, Ops}.

roles(Ops) ->
    [A || {apply, {application, F, [A | _]}} <- Ops,
          F =:= start orelse F =:= start_boot,
          lists:member(A, [damage, ecai, erm, erm_user])].

installed(Root, App) ->
    filelib:wildcard(filename:join([Root, "lib", "*", "ebin", atom_to_list(App) ++ ".app"])) =/= [].
