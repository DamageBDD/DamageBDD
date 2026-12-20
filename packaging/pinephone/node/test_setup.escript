#!/usr/bin/env escript
%%! +S 1:1 +A 1 -noshell -start_epmd false
-mode(compile).
-include_lib("kernel/include/file.hrl").
-define(S, damage_phone_setup).

main([Temp, Kit | Release]) ->
    %% Export internal helpers only in this isolated, non-root test VM.
    Path = filename:join(Kit, "setup/damage_phone_setup.erl"),
    {ok, ?S, BEAM} = compile:file(Path, [binary, export_all, nowarn_export_all, report]),
    {module, ?S} = code:load_binary(?S, Path, BEAM),
    U = ?S:uid(), true = U > 0,
    {ok,#file_info{gid=G}} = file:read_file_info("/proc/self"),
    Dir = filename:join(Temp, "config"),
    State = filename:join(Temp, "state"),
    C = #{config => Dir, state => State, group => G, root => U, service => U,
          limits => {20000,60000}, passwd => <<"alice:x:30001:3::/home/alice:/bin/bash\n"
            "bob:x:30002:3::/home/bob:/bin/sh\ndaemon:x:30003:3::/:/usr/bin/nologin\n">>},
    Owner = {30001,<<"alice">>},
    Owner = ?S:local_owner(C,30001),
    Owner = ?S:local_owner(C,<<"alice">>),
    lists:foreach(fun(Bad) -> reject(fun() -> ?S:local_owner(C,Bad) end) end,
                  [<<"root">>,<<"nobody">>,<<"30001">>,<<"daemon">>,0,30004]),
    reject(fun() -> ?S:local_owner(C#{limits := {40000,60000}},30001) end),
    lists:foreach(fun(Line) ->
        Bad = C#{passwd := <<(maps:get(passwd,C))/binary,Line/binary>>},
        reject(fun() -> ?S:local_owner(Bad,30001) end)
    end,[<<"alice:x:30005:3::/:/bin/bash\n">>,<<"eve:x:30001:3::/:/bin/bash\n">>]),
    reject(fun() -> ?S:directory(C) end),
    ok = file:make_symlink(Temp,Dir),
    reject(fun() -> ?S:directory(C) end),
    ok = file:delete(Dir),
    ok = file:make_dir(Dir), ok = file:change_mode(Dir,8#777),
    reject(fun() -> ?S:directory(C) end),
    ok = file:change_mode(Dir,8#750), ok = ?S:directory(C),
    reject(fun() -> ?S:check(C) end),
    OwnerPath = filename:join(Dir,"owner.config"),
    ok = file:make_symlink("missing",OwnerPath),
    reject(fun() -> ?S:plan(C,Owner) end),
    reject(fun() -> ?S:publish(C,"owner.config",<<"new">>) end),
    ok = file:delete(OwnerPath),
    create = ?S:plan(C,Owner),
    ok = file:make_dir(State), ok = file:change_mode(State,8#700),
    true = ?S:prepare(C),
    Keys = filename:join(State,"keys"),
    ok = file:make_symlink(Temp,Keys),
    reject(fun() -> ?S:wallet_exists(C) end),
    ok = file:delete(Keys),
    ok = file:make_dir(Keys), ok = file:change_mode(Keys,8#700),
    Key = filename:join(Keys,"damage.key"),
    ok = file:make_symlink("missing",Key),
    reject(fun() -> ?S:wallet_exists(C) end),
    ok = file:delete(Key),
    ok = file:write_file(Key,<<"fixture">>), ok = file:change_mode(Key,8#644),
    reject(fun() -> ?S:wallet_exists(C) end),
    ok = file:change_mode(Key,8#600),
    true = ?S:wallet_exists(C),
    reject(fun() -> ?S:plan(C,Owner) end),
    reject(fun() -> ?S:bind(C,Owner,<<"ak_bad">>) end),
    %% A matching pending record permits retry. Nothing permits rebinding.
    ok = ?S:publish(C,".owner.pending",?S:marker(Owner)),
    resume = ?S:plan(C,Owner),
    reject(fun() -> ?S:plan(C,{30002,<<"bob">>}) end),
    reject(fun() -> ?S:publish(C,".owner.pending",<<"different">>) end),
    ok = file:delete(Key),
    create = ?S:plan(C,Owner),
    ok = file:delete(filename:join(Dir,".owner.pending")),
    ok = ?S:publish(C,"owner.config",<<"invalid">>),
    <<"invalid">> = ?S:protected(C,"owner.config"),
    reject(fun() -> ?S:check(C) end),
    ok = file:change_mode(OwnerPath,8#660),
    reject(fun() -> ?S:protected(C,"owner.config") end),
    ok = file:delete(OwnerPath),
    case Release of
        [] -> ok;
        [Root,_] -> staged(C,Root,OwnerPath)
    end,
    io:put_chars("Verified owner isolation, file protection, no overwrite and interrupted setup.\n").

staged(C,Root,Path) ->
    lists:foreach(fun(Name) ->
        [Ebin] = filelib:wildcard(filename:join([Root,"lib",Name ++ "-*/ebin"])),
        true = code:add_pathz(Ebin)
    end,["damage","base58","aeserialization"]),
    A = <<"ak_16qJFWMMHFy3xDdLmvUeyc2S6FrWRhJP51HsvDYdz9d1FsYG">>,
    Bad = <<"ak_16qJFWMMHFy3xDdLmvUeyc2S6FrWRhJP51HsvDYdz9d1FsYH">>,
    ok = ?S:valid_address(A),
    reject(fun() -> ?S:valid_address(Bad) end),
    reject(fun() -> ?S:valid_address(<<"ak_6oyc4rx6KXunVDBdpNtCJDXf646XGDnKVPFUBTXiyT2idvH">>) end),
    %% The build itself runs as the reserved damage account. It must
    %% never be accepted as the phone owner.
    reject(fun() -> ?S:local_owner(C#{passwd := <<"damage:x:30001:3::/:/bin/bash\n">>},30001) end),
    Owner = {30001,<<"alice">>},
    ok = ?S:publish(C,"owner.config",?S:binding(Owner,A)),
    Owner = ?S:check_local(C),
    reject(fun() -> ?S:publish(C,"owner.config",?S:binding(Owner,A)) end),
    Original = ?S:read(Path),
    ok = file:write_file(Path,<<Original/binary,"[].\n">>),
    reject(fun() -> ?S:check_local(C) end),
    ok = file:write_file(Path,Original),
    reject(fun() -> ?S:check(C#{passwd := <<>>}) end),
    io:put_chars("Checked the staged address decoder and canonical administrator binding.\n").

reject(F) ->
    Result = try F(), accepted catch throw:{setup,_} -> rejected end,
    rejected = Result.
