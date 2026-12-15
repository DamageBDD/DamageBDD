-module(erm_dj_starter_tests).
-include_lib("eunit/include/eunit.hrl").
-export([snapshot_pin/2,snapshot_ls/3,snapshot_cat/3]).

%% Exercise the immutable traversal with in-memory links. Reading the
%% recording during metadata loading would increment the counter below.
metadata_then_audio_test() ->
    O = fixture(),
    Root = erm_dj_starter:root(),
    {ok,#{releases:=[R],audio:=Audio,pin:=unpin}} = erm_dj_starter:load(Root,O),
    ?assertEqual(undefined,get(read_audio)),
    [T] = maps:get(tracks,R),
    D = T#{release_id=>maps:get(id,R),media_kind=>full},
    Ref = maps:get(maps:get(id,T),Audio),
    ?assertEqual({error,starter_audio_too_large},erm_dj_starter:audio(D,Ref,2,O)),
    ?assertEqual({error,noncommercial_licence},erm_dj_starter:audio(D,Ref,100,O#{commercial=>true})),
    ?assertMatch({error,_},erm_dj_starter:audio(D#{title=><<"Different recording">>},Ref,100,O)),
    ?assertMatch({error,_},erm_dj_starter:audio(D#{media_kind=>preview},Ref,100,O)),
    ?assertEqual(undefined,get(read_audio)),
    ?assertEqual({ok,<<"Audio">>},erm_dj_starter:audio(D,Ref,100,O)),
    ?assertEqual(1,erase(read_audio)),
    Files = maps:get(files,O),
    ?assertEqual({error,starter_recording_corrupt},
                 erm_dj_starter:audio(D,Ref,100,O#{files=>Files#{<<"media">>=><<"Wrong">>}})),
    erase(read_audio).

malformed_snapshot_test() ->
    O = fixture(), Root=erm_dj_starter:root(),
    ?assertEqual({error,starter_disabled},erm_dj_starter:load(Root,O#{starter_root=>false})),
    ?assertMatch({error,invalid_starter_root},erm_dj_starter:load(<<"different">>,O)),
    Files=maps:get(files,O),
    Doc=jsx:decode(maps:get(<<"release">>,Files),[return_maps]),
    [Track]=maps:get(<<"tracks">>,Doc),
    assert_reject(Doc#{<<"tracks">>=>[Track,Track]},O),
    assert_reject(Doc#{<<"id">>=>digest(<<"wrong id">>)},O),
    assert_reject(Doc#{<<"tracks">>=>[Track#{<<"archive_url">>=><<"https://example.org/audio">>}]},O),
    assert_reject(Doc#{<<"tracks">>=>[maps:remove(<<"license">>,Track)]},O),
    A=jsx:decode(maps:get(<<"attrib">>,Files),[return_maps]),
    ?assertMatch({error,_},erm_dj_starter:load(Root,replace(<<"attrib">>,A#{<<"media_cid">>=><<"outside">>},O))),
    ?assertMatch({error,_},erm_dj_starter:load(Root,replace(<<"attrib">>,A#{<<"release_id">>=><<"outside">>},O))),
    ?assertEqual(undefined,get(read_audio)).

assert_reject(Doc,O) ->
    ?assertMatch({error,_},erm_dj_starter:load(erm_dj_starter:root(),replace(<<"release">>,Doc,O))).
replace(Key,Doc,O=#{files:=Files}) -> O#{files=>Files#{Key=>iolist_to_binary(jsx:encode(Doc))}}.

snapshot_pin(_,_) -> {ok,unpin}.
snapshot_ls(Cid,_Max,#{links:=Ls,files:=Files}) ->
    {ok,[#{cid=>C,name=>N,type=>T,bytes=>byte_size(maps:get(C,Files,<<>>))}
         || {C,N,T}<-maps:get(Cid,Ls)]}.
snapshot_cat(Cid,N,#{files:=F}) ->
    case Cid of <<"media">> -> put(read_audio,1); _->ok end,
    B=maps:get(Cid,F),
    if byte_size(B)=<N->{ok,B}; true->{error,oversized} end.

fixture() ->
    Source = <<"https://ektoplazm.com/free-music/snapshot-fixture">>,
    Zip = <<"https://ektoplazm.com/files/Snapshot-MP3.zip">>,
    LicenseUrl = <<"https://creativecommons.org/licenses/by-nc/4.0/">>,
    {ok,L}=erm_dj_ektoplazm:parse_license(LicenseUrl),
    E=#{kind=>catalog_release_license_paragraphs,html_sha256=>digest(<<"source">>),
        page_url=>Source,license_url=>LicenseUrl},
    Base=#{artist=><<"Artist">>,album=><<"Release">>,source=>ektoplazm,source_url=>Source,
           license=>L,license_evidence=>E,tags=>[<<"goa">>]},
    Id=digest(<<Source/binary,"#track:1">>), Rid=digest(Source),
    T=Base#{id=>Id,title=><<"Track">>,track_number=>1,media_kind=>metadata,archive_url=>Zip},
    R=Base#{id=>Rid,title=><<"Release">>,version=>1,tracks=>[T],
            downloads=>[#{url=>Zip,format=>zip,encoding=>mp3}]},
    B= <<"Audio">>,
    A=T#{release_id=>Rid,media_kind=>full,version=>1,media_cid=><<"media">>,
         bytes=>byte_size(B),sha256=>binary:encode_hex(crypto:hash(sha256,B))},
    Root=erm_dj_starter:root(),
    #{ipfs_module=>?MODULE, files=>#{<<"release">>=>iolist_to_binary(jsx:encode(R)),
            <<"attrib">>=>iolist_to_binary(jsx:encode(A)),<<"media">>=>B},
      links=>#{Root=>[{<<"cat">>,<<"catalog">>,directory},{<<"music">>,<<"audio">>,directory}],
               <<"cat">>=>[{<<"release">>,<<Rid/binary,".json">>,file}],
               <<"music">>=>[{<<"trackdir">>,Id,directory}],
               <<"trackdir">>=>[{<<"media">>,<<"media">>,file},{<<"attrib">>,<<"attribution.json">>,file}]}}.
digest(B) -> string:lowercase(binary:encode_hex(crypto:hash(sha256,B))).
