%% Fixed, private startup settings written by the authenticated local setup
%% workflow. Only autonomy settings are accepted; no arbitrary application/MFA.
-module(ecai_autonomy_bootstrap).
-include_lib("kernel/include/file.hrl").
-export([load/0, save/1, read/0, path/0, validate/1, apply_config/1]).

path() ->
    case ecai_code_paths:state_root() of
        {ok,Root}->{ok,filename:join([Root,"runtime","autonomy.config"])};
        Error->Error
    end.
load() -> case read() of
    {ok,absent}->ok;
    {ok,C}->apply_config(C);
    Error->Error
end.
read() -> case path() of
    {ok,File}->case file:read_link_info(File) of
        {error,enoent}->{ok,absent};
        {ok,#file_info{type=regular,mode=M,size=N}} when M band 8#077=:=0,N=<262144 ->
            case file:consult(File) of
                {ok,[C]}->case validate(C) of ok->{ok,C};E->E end;
                _->{error,invalid_autonomy_bootstrap_file}
            end;
        _->{error,unsafe_autonomy_bootstrap_file}
    end;
    Error->Error
end.
save(C) -> case validate(C) of
    ok -> case path() of
        {ok,File}->case ecai_autonomy_store:private_file(File) of
            ok ->
                Tmp=File++"."++binary_to_list(ecai_autonomy_store:hex(crypto:strong_rand_bytes(12))),
                case file:open(Tmp,[write,binary,raw,exclusive]) of
                    {ok,Io}->
                        R=try ok=file:change_mode(Tmp,8#600),
                            ok=file:write(Io,io_lib:format("~tp.~n",[C])),file:sync(Io)
                          catch _:_->{error,bootstrap_write_failed}
                          after file:close(Io) end,
                        case R of ok->file:rename(Tmp,File);_->file:delete(Tmp),R end;
                    Error->Error
                end;
            Error->Error
        end;
        Error->Error
    end;
    Error->Error
end.
apply_config(C) -> case validate(C) of
    ok->maps:fold(fun(K,V,ok)->application:set_env(ecai,K,V) end,ok,C);
    Error->Error
end.
validate(C) when is_map(C),map_size(C)=<20 ->
    try
        true=lists:all(fun(K)->lists:member(K,allowed()) end,maps:keys(C)),
        true=safe(C,0),true=byte_size(term_to_binary(C))=<262144,
        lists:foreach(fun(K)->case maps:find(K,C) of
            {ok,V}->true=is_boolean(V);error->ok end end,[autonomy_enabled,autonomy_recovery_enabled]),
        lists:foreach(fun(K)->case maps:find(K,C) of
            {ok,P}->true=is_binary(P) orelse is_list(P),absolute=filename:pathtype(P);
            error->ok end end,[autonomy_state_root,autonomy_owner_token_file,
                autonomy_journal_signing_key_file]),
        ok
    catch _:_->{error,invalid_autonomy_bootstrap_config} end;
validate(_)->{error,invalid_autonomy_bootstrap_config}.
allowed()->[autonomy_enabled,autonomy_recovery_enabled,autonomy_state_root,
    autonomy_interval_ms,autonomy_owner_token_file,autonomy_journal_signing_key_file,
    autonomy_journal_key_id,autonomy_trusted_release_keys,autonomy_git,autonomy_delivery,
    release_nft].
safe(_,D) when D>24->false;
safe(V,_) when is_atom(V);is_integer(V);is_binary(V)->true;
safe(M,D) when is_map(M)->lists:all(fun({K,V})->is_atom(K) andalso safe(V,D+1) orelse
    is_binary(K) andalso safe(V,D+1) end,maps:to_list(M));
safe(L,D) when is_list(L)->length(L)=<10000 andalso lists:all(fun(V)->safe(V,D+1) end,L);
%% Fixed environment pairs in the owner-supplied Git environment are data.
safe({K,V},D)->safe(K,D+1) andalso safe(V,D+1);
safe(_,_) ->false.
