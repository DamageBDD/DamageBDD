-module(ecai_music_index_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-export([budget_limits/0]).

tracks() ->
    [#{id=><<"local:2">>, title=><<"Deep Forest">>, artist=><<"Artist One">>,
       album=><<"Night Walk">>,tags=>[<<"ambient">>],bpm=>83.5,
       source=>playlist,playlist_id=>2,path=><<"/owner/music/deep.flac">>},
     #{id=><<"release:1">>,title=><<"Bright Dawn">>,artist=><<"Artist Two">>,
       tags=>[<<"trance">>],source=>ektoplazm,
       license=>#{url=><<"https://creativecommons.org/licenses/by-nc-sa/3.0/">>}}].

roundtrip_test() -> with_dir(fun(D) ->
    %% Other EUnit suites can already have loaded the NIF module. The index
    %% must leave its state unchanged, including in the standalone cold VM.
    InitialEcai = code:is_loaded(ecai),
    {ok,Info}=ecai_music_index:build(tracks(),D),
    ?assertEqual(2,maps:get(docs,Info)),
    ?assertEqual(<<"ecai-terms/v1">>,maps:get(pipeline,Info)),
    ?assertEqual(false,maps:get(audio_included,maps:get(provenance,Info))),
    {ok,C}=ecai_music_index:load(D),
    try
        {ok,[#{doc_id:=<<"local:2">>,record:=T}],#{truncated:=false}}=
            ecai_music_index:search(C,<<"forest ambient">>,10),
        ?assertEqual(hd(tracks()),T),
        {ok,[],_}=ecai_music_index:search(C,<<"forest trance">>,10),
        {ok,[_],_}=ecai_music_index:search(C,<<"night walk">>,10),
        ?assertEqual(InitialEcai,code:is_loaded(ecai))
    after ok=ecai_music_index:close(C) end,
    %% Closing and reopening must preserve integrity and retrieval.
    {ok,C2}=ecai_music_index:load(D),
    try {ok,[_],_}=ecai_music_index:search(C2,<<"dawn">>,10)
    after ok=ecai_music_index:close(C2) end
end).

native_formats_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),
    {ok,<<"ECS1",_/binary>>}=file:read_file(filename:join(D,"music.ecs")),
    {Hits,#{truncated:=false}}=ecai_disk_search:text_search(D,<<"forest ambient">>,10,exact),
    ?assertMatch([#{record:=#{bpm:=83.5}}],Hits)
end).

prefix_and_artist_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),{ok,C}=ecai_music_index:load(D),
    try
        {ok,[_],_}=ecai_music_index:search(C,<<"artist one for">>,10),
        {ok,[],_}=ecai_music_index:search(C,#{text=><<"for">>,matching=>exact},10),
        ?assertEqual({error,invalid_request},ecai_music_index:search(C,<<"forest">>,0)),
        ?assertEqual({error,invalid_query},ecai_music_index:search(C,<<>>,10))
    after ok=ecai_music_index:close(C) end
end).

multiword_genre_test() -> with_dir(fun(D) ->
    T=(hd(tracks()))#{tags=>[<<"Deep Ambient">>]},
    {ok,_}=ecai_music_index:build([T],D),{ok,C}=ecai_music_index:load(D),
    try
        {ok,[#{record:=T}],#{truncated:=false}}=
            ecai_music_index:search(C,<<"forest ambient">>,10)
    after ok=ecai_music_index:close(C) end
end).

relocation_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),
    Moved=D++"-moved",ok=file:rename(D,Moved),
    try
        {ok,C}=ecai_music_index:load(Moved),
        try {ok,[_],_}=ecai_music_index:search(C,<<"forest">>,5)
        after ok=ecai_music_index:close(C) end
    after remove(Moved) end
end).

duplicate_and_invalid_records_test() -> with_dir(fun(D) ->
    T=hd(tracks()),
    ?assertEqual({error,duplicate_track_id},ecai_music_index:build([T,T],D)),
    ?assertMatch({error,_},ecai_music_index:build([T#{title=><<255>>}],D)),
    ?assertMatch({error,_},ecai_music_index:build([T#{callback=>fun()->ok end}],D)),
    ?assertEqual({error,private_record_requires_private_api},ecai_music_index:build([T#{private=>true}],D)),
    ?assertEqual({error,enoent},file:read_file_info(D))
end).

destination_preserved_test() -> with_dir(fun(D) ->
    ok=file:make_dir(D),P=filename:join(D,"owner-file"),ok=file:write_file(P,<<"keep">>),
    ?assertEqual({error,destination_exists},ecai_music_index:build(tracks(),D)),
    ?assertEqual({ok,<<"keep">>},file:read_file(P))
end).

corruption_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),
    P=filename:join(D,"music.ecs"),{ok,B}=file:read_file(P),ok=file:write_file(P,<<B/binary,0>>),
    ?assertEqual({error,index_integrity_failed},ecai_music_index:load(D))
end).

symlink_rejected_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),P=filename:join(D,"music.ecs"),
    Other=D++"-segment",ok=file:rename(P,Other),
    try
        ok=file:make_symlink(Other,P),
        ?assertEqual({error,invalid_index_file},ecai_music_index:load(D))
    after file:delete(Other) end
end).

invalid_manifest_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),P=filename:join(D,"music-index.term"),
    {ok,B}=file:read_file(P),M=binary_to_term(B,[safe]),
    ok=file:write_file(P,term_to_binary(M#{schema=><<"future">>})),
    ?assertEqual({error,invalid_manifest},ecai_music_index:load(D))
end).

private_permissions_test() -> with_dir(fun(D) ->
    {ok,_}=ecai_music_index:build(tracks(),D),
    {ok,#file_info{mode=Mode}}=file:read_file_info(D),?assertEqual(0,Mode band 8#077),
    lists:foreach(fun(N)->{ok,#file_info{mode=M}}=file:read_file_info(filename:join(D,N)),
        ?assertEqual(0,M band 8#077)
    end,["music-index.term","music.ecs","manifest.term","docstore/ecai_docstore.dets"])
end).

empty_artifact_test() -> with_dir(fun(D) ->
    {ok,#{docs:=0}}=ecai_music_index:build([],D),{ok,C}=ecai_music_index:load(D),
    try {ok,[],_}=ecai_music_index:search(C,<<"ambient">>,5)
    after ok=ecai_music_index:close(C) end
end).

reserved_private_destination_test() -> with_dir(fun(D) ->
    Old=application:get_env(ecai,private_corpora),
    application:set_env(ecai,private_corpora,#{<<"owner">>=>#{base_dir=>D}}),
    try
        ?assertEqual({error,private_index_requires_authorized_api},ecai_music_index:build(tracks(),D)),
        ?assertEqual({error,enoent},file:read_file_info(D))
    after
        case Old of {ok,V}->application:set_env(ecai,private_corpora,V);undefined->application:unset_env(ecai,private_corpora) end
    end
end).

%% Called by the runner after recompiling the real builder with small budgets;
%% this exercises actual canonical term expansion and owned-stage cleanup.
budget_limits() ->
    with_dir(fun(D) ->
        Tags=[<<"genre-",(integer_to_binary(N))/binary>> || N<-lists:seq(1,64)],
        ?assertEqual({error,index_term_limit},
            ecai_music_index:build([#{id=><<"terms">>,tags=>Tags}],D)),
        ?assertEqual({error,enoent},file:read_file_info(D)),
        ?assertEqual({ok,[]},file:list_dir(filename:dirname(D)))
    end),
    with_dir(fun(D) ->
        Ts=[#{id=>integer_to_binary(N)} || N<-lists:seq(1,101)],
        ?assertEqual({error,index_postings_limit},ecai_music_index:build(Ts,D)),
        ?assertEqual({error,enoent},file:read_file_info(D)),
        ?assertEqual({ok,[]},file:list_dir(filename:dirname(D)))
    end).

with_dir(F) ->
    Root=filename:join(os:getenv("TMPDIR","/tmp"),"ecai-music-test-"++integer_to_list(erlang:unique_integer([positive]))),
    D=filename:join(Root,"index"),ok=file:make_dir(Root),
    try F(D) after remove(Root) end.
remove(P) ->
    case file:read_link_info(P) of
        {ok,#file_info{type=directory}}->{ok,Ns}=file:list_dir(P),lists:foreach(fun(N)->remove(filename:join(P,N)) end,Ns),file:del_dir(P);
        {ok,_}->file:delete(P);
        _->ok
    end.
