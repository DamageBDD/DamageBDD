#!/usr/bin/env escript
%%! -noshell
%% Trusted local operation. Creates a new key; never overwrites an existing one.
-mode(compile).
-include_lib("kernel/include/file.hrl").
main([Dir0]) ->
    try
        {ok,_} = application:ensure_all_started(crypto),
        Dir = filename:absname(Dir0),
        ok = filelib:ensure_dir(filename:join(Dir,"placeholder")),
        {ok,#file_info{type=directory}} = file:read_link_info(Dir),
        ok = file:change_mode(Dir,8#700),
        Key = filename:join(Dir,"master.key"),
        case file:open(Key,[write,binary,exclusive]) of
            {ok,F} ->
                ok = file:change_mode(Key,8#600),
                ok = file:write(F,crypto:strong_rand_bytes(32)),
                ok = file:sync(F),ok = file:close(F),
                io:format("Created private inventory directory and key: ~ts~n",[Dir]);
            {error,eexist} ->
                io:format(standard_error,"Key already exists; no changes to its contents.~n",[]),halt(2);
            _ -> error(key_creation_failed)
        end
    catch _:_ ->
        io:format(standard_error,"Setup failed. Check the service user's directory access; do not overwrite an existing key.~n",[]),
        halt(1)
    end;
main(_) -> io:format(standard_error,"Usage: escript scripts/inventory_setup.escript PRIVATE_DIRECTORY~n",[]),halt(2).
