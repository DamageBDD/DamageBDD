-module(erm_games_store_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

roundtrip_preserves_unicode_paths_argv_and_preferences_test()->with_dir(fun(D)->
    Path=filename:join(D,"games.json"),
    G=#{id=><<"custom-test">>,title=><<"Racing / ",16#ce,16#94>>,launch=>#{backend=>umu,
        executable=>"~/Games/a b/game.exe",args=>["","two words","a;b"],
        env=>[{"MESA_DEBUG","silent"}],prefix=>"~/Games/prefix",store=>legendary}},
    {ok,Normalized}=erm_games_store:game(G),
    P=#{games=>#{<<"custom-test">>=>Normalized},favorites=>[<<"custom-test">>],last_played=>#{<<"custom-test">>=>123}},
    ok=erm_games_store:save(Path,P),
    ?assertEqual({ok,P},erm_games_store:load(Path)),
    {ok,#file_info{mode=Mode}}=file:read_file_info(Path),?assertEqual(8#600,Mode band 8#777),
    ?assertEqual([],filelib:wildcard(Path++".tmp-*"))
end).

corrupt_or_unknown_version_is_rejected_without_rewrite_test()->with_dir(fun(D)->
    P=filename:join(D,"games.json"),Bytes= <<"{\"version\":999,\"games\":[]}">>,
    ok=file:write_file(P,Bytes),?assertMatch({error,_},erm_games_store:load(P)),
    ?assertEqual({ok,Bytes},file:read_file(P))
end).

duplicate_ids_and_oversized_preferences_rejected_test()->with_dir(fun(D)->
    P=filename:join(D,"games.json"),
    G=#{id=><<"same">>,title=><<"Game">>,launch=>null},
    ok=file:write_file(P,jsx:encode(#{version=>1,games=>[G,G]})),
    ?assertMatch({error,_},erm_games_store:load(P)),
    ok=file:write_file(P,binary:copy(<<" ">>,2097153)),
    ?assertMatch({error,_},erm_games_store:load(P))
end).

missing_file_is_empty_test()->with_dir(fun(D)->
    ?assertEqual({ok,erm_games_store:empty()},erm_games_store:load(filename:join(D,"games.json")))
end).

final_newline_is_included_in_size_limit_test()->with_dir(fun(D)->
    G=#{id=><<"x">>,title=><<>>,launch=>undefined},
    Empty=jsx:encode(#{version=>1,games=>[G#{launch:=null}],favorites=>[],last_played=>#{}}),
    Title=binary:copy(<<"x">>,2097152-byte_size(Empty)),
    P=#{games=>#{<<"x">>=>G#{title:=Title}},favorites=>[],last_played=>#{}},
    Path=filename:join(D,"games.json"),
    ?assertMatch({error,_},erm_games_store:save(Path,P)),
    ?assertNot(filelib:is_file(Path))
end).

with_dir(F)->D=filename:join("/tmp","erm-games-store-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),try F(D) after file:del_dir_r(D) end.
