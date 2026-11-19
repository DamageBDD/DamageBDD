%% Encrypted native DETS journal. A whole account (action + reserved budget) is
%% one record, synchronised before any remote financial operation.
-module(damage_inventory_store).
-license("Apache-2.0").
-include_lib("kernel/include/file.hrl").
-export([open/2,close/1,put/3,all/1,seal/3,unseal/3,setup/1]).
-import(damage_inventory_util,[need/2]).

open(Path0,KeyPath0) ->
    Path = filename:absname(Path0), KeyPath = filename:absname(KeyPath0),
    private_file(KeyPath), {ok,Key} = file:read_file(KeyPath),
    need(byte_size(Key) =:= 32,invalid_inventory_key),
    private_dir(filename:dirname(Path)),
    Lock = Path ++ ".writer-lock",
    case file:make_dir(Lock) of
        ok -> ok = file:change_mode(Lock,8#700);
        _ -> need(false,inventory_writer_lock_exists)
    end,
    try
        case file:read_link_info(Path) of
            {error,enoent} -> ok;
            {ok,_} -> private_file(Path)
        end,
        %% The private parent protects the new file until mode is set below.
        case dets:open_file(damage_inventory_store,[{file,Path},{type,set},{repair,false},{auto_save,10000}]) of
            {ok,T} ->
                ok = file:change_mode(Path,8#600),
                #{table => T,key => Key,lock => Lock};
            _ -> need(false,inventory_store_unavailable)
        end
    catch C:R:S -> _ = file:del_dir(Lock), erlang:raise(C,R,S) end.
private_file(P) ->
    case file:read_link_info(P) of
        {ok,#file_info{type=regular,mode=M}} -> need((M band 8#077) =:= 0,insecure_inventory_file_permissions);
        _ -> need(false,invalid_inventory_file)
    end.
private_dir(P) ->
    case file:read_link_info(P) of
        {ok,#file_info{type=directory,mode=M}} -> need((M band 8#077) =:= 0,insecure_inventory_directory);
        _ -> need(false,invalid_inventory_directory)
    end.
close(#{table := T,lock := L}) ->
    case dets:close(T) of ok -> file:del_dir(L); _ -> {error,close_failed} end.
put(#{table := T,key := K},Owner,A) ->
    %% A storage error must stop the controller; never resume with stale state.
    Blob = seal(K,Owner,A),
    case dets:insert(T,{Owner,Blob}) of ok -> ok; _ -> exit(inventory_journal_write_failed) end,
    case dets:sync(T) of ok -> ok; _ -> exit(inventory_journal_sync_failed) end.
all(#{table := T,key := K}) ->
    dets:foldl(fun({Owner,Blob},Acc) ->
        A = unseal(K,Owner,Blob),
        need(maps:get(owner,A) =:= Owner,inventory_owner_binding_failed), Acc#{Owner => A}
    end,#{},T).
seal(K,Owner,Account) when byte_size(K) =:= 32 ->
    IV = crypto:strong_rand_bytes(12), AAD = <<"damage:inventory:native:v1:",Owner/binary>>,
    {CT,Tag} = crypto:crypto_one_time_aead(aes_256_gcm,K,IV,term_to_binary(Account),AAD,16,true),
    <<1,IV/binary,Tag/binary,CT/binary>>.
unseal(K,Owner,<<1,IV:12/binary,Tag:16/binary,CT/binary>>) ->
    AAD = <<"damage:inventory:native:v1:",Owner/binary>>,
    case crypto:crypto_one_time_aead(aes_256_gcm,K,IV,CT,AAD,Tag,false) of
        error -> need(false,inventory_decryption_failed);
        Plain -> binary_to_term(Plain,[safe])
    end;
unseal(_,_,_) -> need(false,unsupported_inventory_journal_version).
setup(Dir0) ->
    %% Trusted node-shell operation only. Never rotates/replaces an existing key.
    Dir = filename:absname(Dir0),
    ok = filelib:ensure_dir(filename:join(Dir,"placeholder")),
    ok = file:change_mode(Dir,8#700), private_dir(Dir),
    Path = filename:join(Dir,"master.key"),
    case file:open(Path,[write,binary,exclusive]) of
        {ok,F} ->
            ok = file:change_mode(Path,8#600),
            ok = file:write(F,crypto:strong_rand_bytes(32)),
            ok = file:sync(F), ok = file:close(F), {ok,Path};
        {error,eexist} -> {error,key_already_exists};
        _ -> {error,key_creation_failed}
    end.
