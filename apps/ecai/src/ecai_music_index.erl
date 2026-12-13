%% Local, loadable music metadata artifacts using ECAI's existing ECS1 postings,
%% DETS docstore, canonical terms and bounded text query engine. No NIF is used.
%% An artifact contains original metadata INCLUDING LOCAL PATHS. It is for the
%% owner's trusted local use, is not encrypted, and is never published here.
%% Explicit ECAI private-corpus records require the separate private API.
-module(ecai_music_index).
-include_lib("kernel/include/file.hrl").
-export([build/2, load/1, search/3, close/1]).

-define(SCHEMA, <<"ecai-music-index/v1">>).
-define(MANIFEST, "music-index.term").
-define(SEGMENT, "music.ecs").
-define(DOCSTORE, "docstore/ecai_docstore.dets").
-define(MAX_DOCS, 100000).
-define(MAX_FILE, 536870912).
%% The small compile-time variant exercises real build failures in the isolated
%% test runner. Release builds always use the explicit production budgets.
-ifdef(MUSIC_INDEX_LIMIT_TESTS).
-define(MAX_TERMS, 64).
-define(MAX_POSTINGS, 100).
-else.
-define(MAX_TERMS, 1000000).
-define(MAX_POSTINGS, 5000000).
-endif.

%% Destination must not already exist. Build into an owned private staging
%% directory and publish the complete artifact with one directory rename.
build(Tracks, Dir0) ->
    guard(fun() ->
        Records = validate_tracks(Tracks),
        Dir = path(Dir0),
        absent(Dir),
        ok = ecai_private_store:assert_public(Dir),
        ok = require_ok(filelib:ensure_dir(filename:join(filename:dirname(Dir), "x"))),
        Stage = Dir ++ ".pending-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
        ok = require_ok(file:make_dir(Stage)),
        try
            ok = require_ok(file:change_mode(Stage, 8#700)),
            Info = build_files(Records, Stage, Dir),
            absent(Dir),
            ok = require_ok(file:rename(Stage, Dir)),
            {ok, Info#{directory => unicode:characters_to_binary(Dir)}}
        after
            remove_stage(Stage)
        end
    end).

build_files(Records, Stage, Dir) ->
    {ok, Tab} = ecai_disk_docstore:open(Stage),
    {Postings, PostingCount} = try
        lists:foldl(fun(T, {Acc, Count}) ->
            {ok, Int} = ecai_disk_docstore:next_id(Tab),
            ok = ecai_disk_docstore:put(Tab, Int, T),
            Terms = ecai_terms:terms_from_record(project(T)),
            %% Canonical terms are unique per document. Check expansion before
            %% allocating the next accumulated postings map, not after writing
            %% an arbitrarily large export to disk.
            NewTerms = length([Term || Term <- Terms, not maps:is_key(Term,Acc)]),
            case map_size(Acc)+NewTerms =< ?MAX_TERMS of
                true -> ok; false -> fail(index_term_limit)
            end,
            NextCount = Count+length(Terms),
            case NextCount =< ?MAX_POSTINGS of
                true -> ok; false -> fail(index_postings_limit)
            end,
            Next = lists:foldl(fun(Term, A) ->
                maps:update_with(Term, fun(Ids) -> [Int|Ids] end, [Int], A)
            end, Acc, Terms),
            {Next, NextCount}
        end, {#{},0}, Records)
    after
        ok = ecai_disk_docstore:sync(Tab),
        ok = ecai_disk_docstore:close(Tab)
    end,
    ok = ecai_disk_segment:write(Stage, ?SEGMENT, Postings),
    %% This native manifest supports existing disk consumers at the build path.
    %% Our loader resolves its own fixed relative names, so moving a complete
    %% artifact is supported without rewriting or trusting absolute pointers.
    ok = ecai_disk_manifest:append_segment(Stage, filename:join(Dir, ?SEGMENT)),
    Files = [file_entry(Stage, N) || N <- [?SEGMENT, ?DOCSTORE, "manifest.term"]],
    Info = #{schema => ?SCHEMA, pipeline => ecai_terms:version(),
             format => <<"ECS1+DETS">>, docs => length(Records),
             terms => map_size(Postings),
             postings => PostingCount,
             limits => #{max_terms => ?MAX_TERMS, max_postings => ?MAX_POSTINGS},
             provenance => #{producer => <<"ecai_music_index">>, local_only => true,
                             contains_local_paths => true, audio_included => false,
                             encrypted => false, permissions_granted => false},
             files => Files},
    ok = require_ok(file:write_file(filename:join(Stage, ?MANIFEST), term_to_binary(Info))),
    lists:foreach(fun(N) ->
        ok = require_ok(file:change_mode(filename:join(Stage,N), 8#600))
    end, [?MANIFEST, ?SEGMENT, ?DOCSTORE, "manifest.term"]),
    ok = require_ok(file:change_mode(filename:join(Stage,"docstore"), 8#700)),
    Info.

%% Load only trusted locally generated artifacts. Checksums detect corruption,
%% not authorship; this is not an authenticated remote artifact import API.
%% Context owns a raw segment handle: load/search/close in the same process.
load(Dir0) ->
    guard(fun() ->
        Dir = path(Dir0),
        regular_directory(Dir),
        regular_directory(filename:join(Dir,"docstore")),
        Info = read_manifest(Dir),
        lists:foreach(fun(E) -> verify_file(Dir, E) end, maps:get(files,Info)),
        {ok, Seg} = ecai_disk_segment:open(filename:join(Dir, ?SEGMENT)),
        %% The ordinary ECAI writer's open/1 uses read_write access. DETS can
        %% update its header on open/close even without logical writes, which
        %% would invalidate an immutable artifact's checksum. Open the SAME
        %% native docstore read-only and reuse its get/2 and close/1 APIs.
        DocPath = filename:join(Dir, ?DOCSTORE),
        try dets:open_file({?MODULE,DocPath},
                          [{file,DocPath},{type,set},{access,read},{repair,false}]) of
            {ok, Tab} ->
                {ok, #{schema => ?SCHEMA, segment => Seg, docstore => Tab,
                       owner => self(), info => Info}};
            Error -> _ = ecai_disk_segment:close(Seg), fail({docstore_open_failed,Error})
        catch Class:Reason ->
            _ = ecai_disk_segment:close(Seg), erlang:raise(Class,Reason,[])
        end
    end).

%% Binary queries use final-token prefix matching; completed terms are ANDed
%% across title, artist, album and tags. A map may request matching => exact.
%% Text relevance is not ERM's artist/genre/BPM hard-filter policy.
search(#{schema := ?SCHEMA, owner := Owner, segment := Seg, docstore := Tab}, Query, Limit)
  when Owner =:= self(), is_integer(Limit), Limit >= 1, Limit =< 1000 ->
    guard(fun() ->
        {Text, Mode} = query(Query),
        case ecai_text_query:plan(Text,Mode) of
            {ok, Plan} ->
                {Scores, Meta} = ecai_text_query:run(Plan,
                    fun(T,Cap) -> ecai_disk_segment:get_postings(Seg,T,Cap) end,
                    fun(P,Cap) -> ecai_disk_segment:prefix_terms(Seg,P,Cap) end),
                Hits = [hit(Tab,Int,Score) || {Int,Score} <- ecai_text_query:top(Scores,Limit)],
                {ok, Hits, Meta#{schema => ?SCHEMA}};
            {error, Reason} -> {error,Reason}
        end
    end);
search(_,_,_) -> {error, invalid_request}.

close(#{schema := ?SCHEMA, owner := Owner, segment := Seg, docstore := Tab})
  when Owner =:= self() ->
    guard(fun() ->
        SegmentResult = ecai_disk_segment:close(Seg),
        DocResult = ecai_disk_docstore:close(Tab),
        case {SegmentResult,DocResult} of {ok,ok} -> ok; _ -> {error,close_failed} end
    end);
close(_) -> {error, invalid_context}.

hit(Tab, Int, Score) ->
    case ecai_disk_docstore:get(Tab,Int) of
        {ok, #{id := Id} = T} -> #{doc_id => Id, score => Score, record => T};
        _ -> fail(invalid_docstore)
    end.

query(B) when is_binary(B) -> {B,bool_prefix};
query(#{text := B, matching := M}) when is_binary(B), (M =:= exact orelse M =:= bool_prefix) -> {B,M};
query(_) -> fail(invalid_query).

project(T) ->
    %% Canonical ECAI tags are scalar values: "deep ambient" is one tag. Also
    %% project genre text into the ordinary text field so a text query for
    %% "ambient" can discover it without changing ECAI's shared term pipeline.
    Text = iolist_to_binary(lists:join(<<" ">>,
            [maps:get(album,T,<<>>)|maps:get(tags,T,[])])),
    #{title => maps:get(title,T,<<>>), name => maps:get(artist,T,<<>>),
      text => Text, tags => maps:get(tags,T,[]), type => <<"music">>}.

validate_tracks(Ts) when is_list(Ts), length(Ts) =< ?MAX_DOCS ->
    {ById, _Bytes} = lists:foldl(fun(T,{Acc,Bytes}) ->
        true = is_map(T),
        ok = ecai_private_policy:assert_public_record(T),
        Id = maps:get(id,T), true = is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<512,
        case maps:is_key(Id,Acc) of true -> fail(duplicate_track_id); false -> ok end,
        true = safe_data(T,0),
        N = byte_size(term_to_binary(T)), true = N =< 16384,
        true = Bytes+N =< 134217728,
        lists:foreach(fun(K) -> validate_text(maps:get(K,T,<<>>),1024) end,[title,artist,album]),
        Tags = maps:get(tags,T,[]), true = is_list(Tags) andalso length(Tags)=<64,
        lists:foreach(fun(V) -> validate_text(V,128) end,Tags),
        {Acc#{Id=>T},Bytes+N}
    end,{#{},0},Ts),
    [T || {_Id,T} <- lists:sort(maps:to_list(ById))];
validate_tracks(_) -> fail(invalid_tracks).

validate_text(B, Max) when is_binary(B), byte_size(B)=<Max ->
    true = is_list(unicode:characters_to_list(B)), ok;
validate_text(_,_) -> fail(invalid_metadata).

safe_data(_,D) when D>8 -> false;
safe_data(B,_) when is_binary(B) -> byte_size(B)=<16384;
safe_data(A,_) when is_atom(A); is_integer(A); is_float(A) -> true;
safe_data(L,D) when is_list(L), length(L)=<1024 -> lists:all(fun(V)->safe_data(V,D+1) end,L);
safe_data(M,D) when is_map(M), map_size(M)=<128 ->
    lists:all(fun({K,V})->safe_data(K,D+1) andalso safe_data(V,D+1) end,maps:to_list(M));
safe_data(_,_) -> false.

read_manifest(Dir) ->
    P = filename:join(Dir,?MANIFEST), regular_file(P,65536),
    {ok,B} = file:read_file(P),
    %% Refuse compressed ETF manifests to keep the decode allocation bounded.
    case B of <<131,80,_/binary>> -> fail(invalid_manifest); _ -> ok end,
    M = binary_to_term(B,[safe]),
    case M of
        #{schema := ?SCHEMA, pipeline := Pipeline, docs := Docs, files := Files}
          when is_integer(Docs), Docs>=0, Docs=< ?MAX_DOCS, is_list(Files), length(Files)=:=3 ->
            true = Pipeline =:= ecai_terms:version(),
            true = lists:sort([maps:get(name,E) || E<-Files]) =:=
                   lists:sort([list_to_binary(N) || N<-[?SEGMENT,?DOCSTORE,"manifest.term"]]),
            M;
        _ -> fail(invalid_manifest)
    end.

file_entry(Dir, Name) ->
    P=filename:join(Dir,Name),
    regular_file(P,?MAX_FILE),
    {ok,#file_info{size=N}}=file:read_file_info(P),
    #{name=>list_to_binary(Name),bytes=>N,sha256=>hash_file(P)}.

verify_file(Dir,#{name := Name, bytes := N, sha256 := Hash})
  when is_binary(Name), is_integer(N), N>=0, N=< ?MAX_FILE, is_binary(Hash), byte_size(Hash)=:=32 ->
    E=file_entry(Dir,binary_to_list(Name)),
    case E of #{bytes := N, sha256 := Hash} -> ok; _ -> fail(index_integrity_failed) end;
verify_file(_,_) -> fail(invalid_manifest).

hash_file(P) ->
    {ok,F}=file:open(P,[read,raw,binary]),
    try hash_chunks(F,crypto:hash_init(sha256)) after file:close(F) end.
hash_chunks(F,H) ->
    case file:read(F,65536) of
        {ok,B}->hash_chunks(F,crypto:hash_update(H,B));
        eof->crypto:hash_final(H);
        {error,R}->fail({read_failed,R})
    end.

regular_file(P,Max) ->
    case file:read_link_info(P) of
        {ok,#file_info{type=regular,size=N}} when N=<Max -> ok;
        _->fail(invalid_index_file)
    end.
regular_directory(P) ->
    case file:read_link_info(P) of {ok,#file_info{type=directory}}->ok; _->fail(invalid_index_directory) end.
absent(P) ->
    case file:read_link_info(P) of {error,enoent}->ok; _->fail(destination_exists) end.
path(B) when is_binary(B); is_list(B) ->
    L=unicode:characters_to_list(B),
    true=is_list(L) andalso L=/=[] andalso not lists:member(0,L), filename:absname(L);
path(_)->fail(invalid_path).
require_ok(ok)->ok;
require_ok({error,R})->fail({io_error,R}).
fail(R)->throw({music_index_error,R}).
guard(F)->
    try F() catch
        throw:{music_index_error,R}->{error,R};
        error:private_record_requires_private_api->{error,private_record_requires_private_api};
        error:private_index_requires_authorized_api->{error,private_index_requires_authorized_api};
        _:_->{error,invalid_or_unavailable_index}
    end.
remove_stage(P) ->
    case file:read_link_info(P) of
        {ok,#file_info{type=directory}} ->
            case file:list_dir(P) of {ok,Ns}->lists:foreach(fun(N)->remove_stage(filename:join(P,N)) end,Ns); _->ok end,
            file:del_dir(P);
        {ok,_}->file:delete(P);
        _->ok
    end.
