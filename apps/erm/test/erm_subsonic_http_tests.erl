-module(erm_subsonic_http_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("xmerl/include/xmerl.hrl").

range_seeking_test() ->
    Cases=[{undefined,100,{ok,200,0,100}},
           {<<"bytes=5-9">>,100,{ok,206,5,5}},
           {<<"bytes=95-">>,100,{ok,206,95,5}},
           {<<"bytes=-10">>,100,{ok,206,90,10}},
           {<<"bytes=-1000">>,100,{ok,206,0,100}},
           {<<"bytes=90-1000">>,100,{ok,206,90,10}},
           {<<"bytes=0-0">>,1,{ok,206,0,1}},
           {undefined,0,{ok,200,0,0}},
           {<<"bytes=0-9, 20-29">>,100,{ok,200,0,100}}],
    lists:foreach(fun({Header,Size,Expected})->
        ?assertEqual(Expected,erm_subsonic_http:range(Header,Size))
    end,Cases).

invalid_ranges_test() ->
    Headers=[<<"bytes=100-">>,<<"bytes=100-200">>,<<"bytes=10-3">>,
             <<"bytes=-0">>,<<"bytes=-">>,<<"bytes=">>,<<"bytes=+1-2">>,
             <<"bytes=1--2">>,<<"bytes=0-9,garbage">>,<<"bytes=1.5-2">>,
             <<"bytes=999999999999999999999999999999-">>,
             <<"bytes=0-9\r\nmalicious: header">>],
    lists:foreach(fun(Header)->
        ?assertEqual({error,range_not_satisfiable},erm_subsonic_http:range(Header,100))
    end,Headers),
    ?assertEqual({error,range_not_satisfiable},erm_subsonic_http:range(<<"bytes=0-">>,0)),
    ?assertEqual({error,range_not_satisfiable},erm_subsonic_http:range(<<"bytes=-10">>,0)).

form_repeated_and_unicode_test() ->
    ?assertEqual({ok,[{<<"id">>,<<"one">>},{<<"id">>,<<"two">>},
                      {<<"query">>,<<"Deep House & Café"/utf8>>},
                      {<<"query">>,<<>>},{<<"p">>,<<"a+b=c">>}]},
      erm_subsonic_http:decode_params(
        <<"id=one&id=two&query=Deep+House+%26+Caf%C3%A9&query=&p=a%2Bb%3Dc">>)),
    ?assertEqual({ok,[]},erm_subsonic_http:decode_params(<<>>)).

malformed_form_test() ->
    Invalid=[<<"id=%">>,<<"id=%a">>,<<"id=%gg">>,<<"id=%00">>,
             <<"id=%ff">>,<<"id=%c3">>,<<"=emptykey">>,
             binary:copy(<<"a=1&">>,513)],
    lists:foreach(fun(Bytes)->
        ?assertEqual({error,invalid_parameters},erm_subsonic_http:decode_params(Bytes))
    end,Invalid).

action_alias_test() ->
    ?assertEqual(<<"getAlbum">>,erm_subsonic_http:action_name(<<"getAlbum">>)),
    ?assertEqual(<<"getAlbum">>,erm_subsonic_http:action_name(<<"getAlbum.view">>)),
    ?assertEqual(<<"view">>,erm_subsonic_http:action_name(<<"view">>)).

json_typed_envelope_test() ->
    Body=erm_subsonic_http:encode(json,{ok,#{<<"searchResult3">> =>
        #{<<"artist">>=>[],<<"album">>=>[],<<"song">>=>[
            #{<<"id">>=><<"song-1">>,<<"isDir">>=>false,<<"duration">>=>60,
              <<"title">>=><<"Night & Day">>}]}}}),
    #{<<"subsonic-response">>:=Response}=jsx:decode(Body,[return_maps]),
    ?assertEqual(<<"ok">>,maps:get(<<"status">>,Response)),
    ?assertEqual(<<"1.16.1">>,maps:get(<<"version">>,Response)),
    ?assertEqual(true,maps:get(<<"openSubsonic">>,Response)),
    ?assertNot(maps:is_key(<<"xmlns">>,Response)),
    Search=maps:get(<<"searchResult3">>,Response),
    ?assertEqual([],maps:get(<<"artist">>,Search)),
    [Song]=maps:get(<<"song">>,Search),
    ?assertEqual(false,maps:get(<<"isDir">>,Song)),
    ?assertEqual(60,maps:get(<<"duration">>,Song)).

xml_attributes_arrays_escaping_test() ->
    XML=erm_subsonic_http:encode(xml,{ok,#{<<"searchResult3">> =>
        #{<<"song">>=>[#{<<"id">>=><<"s1">>,<<"isDir">>=>false,
                          <<"title">>=><<"Café <夜> \" '&\n"/utf8>>}],
          <<"album">>=>[#{<<"id">>=><<"b1">>,<<"name">>=><<"Album">>}],
          <<"artist">>=>[#{<<"id">>=><<"a1">>,<<"name">>=><<"Artist">>}]}}}),
    Doc=xml(XML),
    ?assertEqual("ok",attr(Doc,status)),
    [Search]=elements(Doc),
    [Artist,Album,Song]=elements(Search),
    ?assertEqual([artist,album,song],[Artist#xmlElement.name,Album#xmlElement.name,Song#xmlElement.name]),
    ?assertEqual("false",attr(Song,isDir)),
    ?assertEqual(unicode:characters_to_list(<<"Café <夜> \" '&\n"/utf8>>),attr(Song,title)).

xml_text_content_and_scalar_arrays_test() ->
    Genres=xml(erm_subsonic_http:encode(xml,{ok,#{<<"genres">>=>#{<<"genre">>=>[
        #{<<"value">>=><<"Dub & Psy">>,<<"songCount">>=>3,<<"albumCount">>=>2}]}}})),
    [Container]=elements(Genres),[Genre]=elements(Container),
    ?assertEqual("3",attr(Genre,songCount)),
    ?assertEqual("Dub & Psy",text(Genre)),
    UserDoc=xml(erm_subsonic_http:encode(xml,{ok,#{<<"user">>=>
        #{<<"username">>=><<"steven">>,<<"folder">>=>[1,2]}}})),
    [User]=elements(UserDoc),
    ?assertEqual(["1","2"],[text(Folder)||Folder<-elements(User)]).

xml_empty_and_error_test() ->
    Empty=xml(erm_subsonic_http:encode(xml,{ok,#{<<"playlists">>=>#{<<"playlist">>=>[]}}})),
    [Lists]=elements(Empty),?assertEqual([],elements(Lists)),
    Error=xml(erm_subsonic_http:encode(xml,{error,40,<<"Wrong username or password">>})),
    ?assertEqual("failed",attr(Error,status)),
    [ErrorNode]=elements(Error),?assertEqual("40",attr(ErrorNode,code)).

xml_invalid_control_is_sanitized_test() ->
    Doc=xml(erm_subsonic_http:encode(xml,{ok,#{<<"song">>=>
        #{<<"id">>=><<"s1">>,<<"title">>=><<"a",0,"b">>}}})),
    [Song]=elements(Doc),?assertEqual([$a,16#FFFD,$b],attr(Song,title)).

xml_info_scalar_elements_test() ->
    Doc=xml(erm_subsonic_http:encode(xml,{ok,#{<<"artistInfo2">>=>
        #{<<"biography">>=><<"A & B">>,<<"musicBrainzId">>=><<"an-id">>}}})),
    [Info]=elements(Doc),[Biography,MusicBrainzId]=elements(Info),
    ?assertEqual(biography,Biography#xmlElement.name),
    ?assertEqual("A & B",text(Biography)),
    ?assertEqual(musicBrainzId,MusicBrainzId#xmlElement.name).

xml(Bytes) ->
    {Doc,[]}=xmerl_scan:string(binary_to_list(Bytes),[{quiet,true}]),Doc.
elements(#xmlElement{content=Content}) -> [E||E<-Content,is_record(E,xmlElement)].
attr(#xmlElement{attributes=Attrs},Name) ->
    [Value]=[V||#xmlAttribute{name=N,value=V}<-Attrs,N=:=Name],Value.
text(#xmlElement{content=Content}) -> lists:append([V||#xmlText{value=V}<-Content]).
