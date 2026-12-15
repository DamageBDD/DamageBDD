%% Versioned local preferences. JSON never creates atoms or evaluates Erlang.
-module(erm_games_store).
-include_lib("kernel/include/file.hrl").
-export([empty/0, load/1, save/2, game/1]).
-define(MAX_BYTES, 2097152).
-define(MAX_GAMES, 512).

empty() -> #{games=>#{},favorites=>[],last_played=>#{}}.

load(Path) ->
    case file:read_file_info(Path) of
        {error,enoent} -> {ok,empty()};
        {ok,#file_info{type=regular,size=Size}} when Size=< ?MAX_BYTES ->
            case read_bounded(Path) of
                {ok,B} when byte_size(B)=< ?MAX_BYTES -> decode(B);
                {ok,_} -> {error,preferences_too_large};
                E -> E
            end;
        {ok,_} -> {error,invalid_preferences_file};
        E -> E
    end.

read_bounded(Path)->
    case file:open(Path,[read,raw,binary]) of
        {ok,F}->try
            case file:read(F,?MAX_BYTES+1) of eof->{ok,<<>>};R->R end
        after file:close(F) end;
        E->E
    end.

decode(B) ->
    try
        #{<<"version">>:=1}=J=jsx:decode(B,[return_maps]),
        Rows=maps:get(<<"games">>,J,[]),true=is_list(Rows),true=length(Rows)=< ?MAX_GAMES,
        Games=maps:from_list([begin
            {ok,G}=game(Row),{maps:get(id,G),G}
        end ||Row<-Rows]),
        true=map_size(Games)=:=length(Rows),
        F=maps:get(<<"favorites">>,J,[]),true=is_list(F),true=length(F)=<4096,
        true=lists:all(fun erm_games_runner:valid_id/1,F),
        Last=maps:get(<<"last_played">>,J,#{}),true=is_map(Last),true=map_size(Last)=<4096,
        true=lists:all(fun({Id,N})->erm_games_runner:valid_id(Id) andalso is_integer(N) andalso N>=0 end,
            maps:to_list(Last)),
        {ok,#{games=>Games,favorites=>lists:usort(F),last_played=>Last}}
    catch _:_ -> {error,invalid_preferences_json} end.

%% Only this finite schema can reach the launch planner. Extra JSON fields are
%% ignored at the game level, while unknown launch settings are rejected.
game(Input) when is_map(Input) ->
    try
        Id=value(id,Input,undefined),true=erm_games_runner:valid_id(Id),
        Title=unicode:characters_to_binary(value(title,Input,Id)),
        true=is_binary(Title),true=byte_size(Title)>0,true=byte_size(Title)=<512,
        true=binary:match(Title,<<0>>)=:=nomatch,
        Launch=value(launch,Input,undefined),
        Normal=case Launch of undefined->undefined;null->undefined;
            _->{ok,L}=erm_games_runner:normalize(Launch),L end,
        {ok,#{id=>Id,title=>Title,launch=>Normal}}
    catch _:_->{error,invalid_game_profile} end;
game(_)->{error,invalid_game_profile}.
value(K,M,D)->maps:get(K,M,maps:get(atom_to_binary(K,utf8),M,D)).

save(Path,Prefs) ->
    try
        Games=maps:get(games,Prefs),true=map_size(Games)=< ?MAX_GAMES,
        J=#{version=>1,games=>[encode_game(G)||{_,G}<-lists:sort(maps:to_list(Games))],
            favorites=>maps:get(favorites,Prefs),last_played=>maps:get(last_played,Prefs)},
        Json=jsx:encode(J),Bytes= <<Json/binary,"\n">>,true=byte_size(Bytes)=< ?MAX_BYTES,
        write_atomic(Path,Bytes)
    catch _:_->{error,invalid_preferences} end.

encode_game(G)->
    #{id=>maps:get(id,G),title=>maps:get(title,G),launch=>case maps:get(launch,G,undefined) of
        undefined->null;L->encode_launch(L) end}.
encode_launch(L)->maps:map(fun
    (backend,V)->atom_to_binary(V,utf8);
    (store,V)->atom_to_binary(V,utf8);
    (args,V)->[unicode:characters_to_binary(A)||A<-V];
    (env,V)->maps:from_list([{unicode:characters_to_binary(K),unicode:characters_to_binary(X)}||{K,X}<-V]);
    (_,V)->unicode:characters_to_binary(V)
end,L).

write_atomic(Path,Bytes)->
    case filelib:ensure_dir(Path) of
        ok->
            Tmp=Path++".tmp-"++integer_to_list(erlang:unique_integer([positive,monotonic])),
            case file:open(Tmp,[write,binary,raw,exclusive]) of
                {ok,F}->
                    R=try
                        ok=file:change_mode(Tmp,8#600),ok=file:write(F,Bytes),ok=file:sync(F),
                        ok=file:close(F),file:rename(Tmp,Path)
                    catch _:Why ->
                        try file:close(F) catch _:_ -> ok end,
                        {error,Why}
                    end,
                    case R of ok->ok;_->file:delete(Tmp),R end;
                E->E
            end;
        E->E
    end.
