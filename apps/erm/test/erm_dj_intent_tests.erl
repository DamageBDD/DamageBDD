-module(erm_dj_intent_tests).
-include_lib("eunit/include/eunit.hrl").

genre_artist_tempo_test() ->
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"ambient">>],
        artist => <<"Brian Eno">>, tempo => 90}}},
        erm_dj_intent:parse(<<"Play ambient by Brian Eno at 90 BPM.">>)),
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"techno">>],
        tempo => #{min => 120, max => 130}}}},
        erm_dj_intent:parse(<<"play techno between 120 and 130 bpm">>)),
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"drum and bass">>]}}},
        erm_dj_intent:parse(<<"play drum and bass">>)),
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"ambient">>, <<"dub">>]}}},
        erm_dj_intent:parse(<<"play ambient and dub">>)),
    ?assertEqual({ok, #{action => select, context => #{tempo => 120}}},
        erm_dj_intent:parse(<<"play at 120 bpm">>)),
    ?assertEqual({ok, #{action => select, context => #{tempo => 120}}},
        erm_dj_intent:parse(<<"120 bpm">>)).

ektoplazm_source_test() ->
    Source = #{source => ektoplazm},
    lists:foreach(fun(Text) ->
        ?assertEqual({ok, #{action => select, context => Source}},
                     erm_dj_intent:plan(Text, #{llm_enabled => false}))
    end, [<<"play ektoplasm tracks">>, <<"Play Ektoplazm!">>, <<"play music from Ektoplazm">>]),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"ambient">>], tempo => 90,
                                                            artist => <<"Artist Songs">>}}},
                 erm_dj_intent:parse(<<"play Ektoplazm ambient tracks by Artist Songs at 90 BPM">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"darkpsy">>]}}},
                 erm_dj_intent:parse(<<"play darkpsy tracks from ektoplazm.com">>)),
    ?assertEqual({ok, #{action => select, context => #{artist => <<"Ektoplazm">>}}},
                 erm_dj_intent:parse(<<"play music by Ektoplazm">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tempo => 100}}},
                 erm_dj_intent:plan(<<"faster">>, #{context => Source#{tempo => 90}})),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play ektoplazmania">>)),
    ?assertEqual({error, unsupported_exclusion}, erm_dj_intent:parse(<<"play tracks except Ektoplazm">>)).

ektoplazm_style_combinations_test() ->
    Source = #{source => ektoplazm},
    Both = Source#{tags => [<<"morning">>, <<"progressive">>]},
    lists:foreach(fun(Text) ->
        ?assertEqual({ok, #{action => select, context => Both}},
                     erm_dj_intent:plan(Text, #{llm_enabled => false}))
    end, [<<"play progressive morning from ektoplasm">>,
          <<"play Ektoplazm morning and progressive tracks">>,
          <<"play genres progressive morning from Ektoplazm">>,
          <<"progressive, Morning music from Ektoplazm">>]),
    ?assertEqual({ok, #{action => select, context => Both#{artist => <<"Morning Star">>,
                                                          tempo => #{min => 132, max => 138}}}},
        erm_dj_intent:parse(<<"Play progressive morning by Morning Star from Ektoplazm between 132 and 138 BPM">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"deep trance">>, <<"morning">>]}}},
        erm_dj_intent:parse(<<"play deep trance morning on ektoplazm">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"bass music">>, <<"psy dub">>]}}},
        erm_dj_intent:parse(<<"play psy dub and bass music from ektoplazm">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"drum 'n bass">>]}}},
        erm_dj_intent:parse(<<"play drum and bass from Ektoplazm">>)),
    ?assertEqual({ok, #{action => select, context => Source#{tags => [<<"progressive house">>]}}},
        erm_dj_intent:parse(<<"play progressive house from ektoplazm">>)).

ektoplazm_chill_styles_test() ->
    Tags = [<<"downtempo">>, <<"progressive">>],
    Selection = {ok, #{action => select, context => #{source => ektoplazm, tags => Tags}}},
    lists:foreach(fun(Text) ->
        ?assertEqual(Selection, erm_dj_intent:plan(Text, #{llm_enabled => false}))
    end, [<<"progressive chill from ektoplazm">>, <<"play chillout and progressive on Ektoplasm">>]),
    lists:foreach(fun(ModelTags) ->
        Raw = model(<<"select">>, <<>>, ModelTags, 0, 0, 0),
        ?assertEqual(Selection, erm_dj_intent:validate(Raw#{<<"source">> => <<"ektoplazm">>}))
    end, [[<<"CHILL">>, <<"progressive">>, <<"downtempo">>], [<<"progressive chillout">>]]),
    ?assertMatch({ok, #{context := #{artist := <<"Chill">>, tags := [<<"downtempo">>]}}},
                 erm_dj_intent:parse(<<"play chill by Chill from Ektoplazm">>)),
    ?assertMatch({ok, #{context := #{tags := [<<"chillout">>]}}},
                 erm_dj_intent:parse(<<"play chillout">>)),
    Raw = model(<<"select">>, <<>>, [<<"chillwave">>], 0, 0, 0),
    ?assertMatch({ok, #{context := #{tags := [<<"chillwave">>]}}},
                 erm_dj_intent:validate(Raw#{<<"source">> => <<"ektoplazm">>})),
    TooMany = Raw#{<<"tags">> => [<<"techno chill">>, <<"morning goa">>, <<"ambient">>,
                                   <<"psy dub">>, <<"idm">>, <<"classic">>, <<"glitch">>]},
    ?assertEqual({error, invalid_dj_intent},
                 erm_dj_intent:validate(TooMany#{<<"source">> => <<"ektoplazm">>})).

ektoplazm_progressive_spelling_test() ->
    C = #{source => ektoplazm, tags => [<<"progressive">>]},
    ?assertEqual({ok, #{action => select, context => C}},
        erm_dj_intent:plan(<<"play progessive from ektoplasm">>, #{llm_enabled => false})),
    ?assertEqual({ok, #{action => select, context => C#{tags => [<<"morning">>, <<"progressive">>],
                                                       artist => <<"Progessive One">>, tempo => 130}}},
        erm_dj_intent:parse(<<"Play PROGESSIVE, morning by Progessive One from Ektoplazm at 130 BPM">>)),
    Raw = model(<<"select">>, <<>>, [<<"Progessive">>, <<"progressive">>], 0, 0, 0),
    ?assertEqual({ok, #{action => select, context => C}},
        erm_dj_intent:validate(Raw#{<<"source">> => <<"ektoplazm">>})),
    ?assertMatch({ok, #{context := #{tags := [<<"progessive">>, <<"progressive">>]}}},
        erm_dj_intent:validate(Raw)),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play xprogessive from ektoplazm">>)).

ektoplazm_style_boundaries_test() ->
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play progressive morning from Ektoplazmania">>)),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play progressive mourning from Ektoplazm">>)),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play progressive morning or ambient from Ektoplazm">>)),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play morning and from Ektoplazm">>)),
    ?assertEqual(unknown, erm_dj_intent:parse(<<"play progressive morning">>)),
    ?assertEqual({error, unsupported_exclusion},
        erm_dj_intent:parse(<<"play progressive without morning from ektoplazm">>)).

model_source_test() ->
    Request = (model(<<"select">>, <<>>, [], 0, 0, 0))#{<<"source">> => <<"ektoplazm">>},
    ?assertEqual({ok, #{action => select, context => #{source => ektoplazm}}},
                 erm_dj_intent:validate(Request)),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Request#{<<"source">> => <<"other">>})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Request#{<<"action">> => <<"next">>})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Request#{<<"url">> => <<"x">>})).

unicode_artist_test() ->
    Artist = unicode:characters_to_binary("Björk"),
    ?assertEqual({ok, #{action => select, context => #{artist => Artist}}},
        erm_dj_intent:parse(<<"play songs by ", Artist/binary>>)),
    ?assertEqual({ok, #{action => select, context => #{artist => <<"AC/DC">>}}},
        erm_dj_intent:parse(<<"play by AC/DC">>)),
    ?assertEqual({ok, #{action => select, context => #{artist => <<"Not Waving">>}}},
        erm_dj_intent:parse(<<"play by Not Waving">>)).

explicit_genre_test() ->
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"forest psytrance">>]}}},
        erm_dj_intent:parse(<<"play genre forest psytrance">>)).

control_test() ->
    ?assertEqual({ok, #{action => pause}}, erm_dj_intent:parse(<<"PAUSE!">>)),
    ?assertEqual({ok, #{action => pause}}, erm_dj_intent:parse(<<"  pause   music  ">>)),
    ?assertEqual({ok, #{action => next}}, erm_dj_intent:parse(<<"next track">>)),
    ?assertEqual({ok, #{action => previous}}, erm_dj_intent:parse(<<"previous track">>)),
    ?assertEqual({ok, #{action => volume, value => 42}}, erm_dj_intent:parse(<<"set volume to 42 percent">>)),
    ?assertEqual({error, invalid_volume}, erm_dj_intent:parse(<<"volume -5">>)),
    ?assertEqual({error, invalid_volume}, erm_dj_intent:parse(<<"volume 3.5">>)),
    ?assertEqual({error, volume_out_of_range}, erm_dj_intent:parse(<<"volume 101">>)).

relative_tempo_test() ->
    C = #{artist => <<"Globular">>, tags => [<<"psydub">>], tempo => 80},
    ?assertEqual({ok, #{action => select, context => C#{tempo => 100}}},
        erm_dj_intent:plan(<<"something faster">>, #{context => C, current_bpm => 90})),
    ?assertEqual({ok, #{action => select, context => C#{tempo => 70}}},
        erm_dj_intent:plan(<<"a little slower">>, #{context => C})),
    ?assertEqual({error, needs_tempo_reference}, erm_dj_intent:plan(<<"faster">>, #{})).

offline_mood_preferences_test() ->
    O = #{llm_enabled=>false},
    {ok,#{context:=C}} = erm_dj_intent:plan(<<"Play calm jazz by A at 95 BPM">>,O),
    ?assertMatch(#{artist:=<<"A">>,tags:=[<<"jazz">>],tempo:=95,mood:=<<"calm">>},C),
    ?assert(lists:member(<<"downtempo">>,maps:get(preferred_tags,C))),
    {ok,#{context:=F}} = erm_dj_intent:plan(<<"Play music for focus from Ektoplazm">>,O),
    ?assertMatch(#{source:=ektoplazm,mood:=<<"focus">>},F),
    ?assert(lists:member(<<"ambient">>,maps:get(preferred_tags,F))),
    ?assertNot(maps:is_key(tempo,F)),
    ?assertNot(maps:is_key(tags,F)),
    ?assertMatch({ok,#{context:=#{tags:=[<<"uplifting">>]}}},
                 erm_dj_intent:plan(<<"Play uplifting from Ektoplazm">>,O)),
    ?assertMatch({ok,#{context:=#{artist:=<<"No Doubt">>}}},
                 erm_dj_intent:plan(<<"play by No Doubt">>,O)).

cached_only_and_relative_music_test() ->
    ?assertEqual({ok,#{action=>select,context=>#{cached_only=>true}}},
                 erm_dj_intent:parse(<<"play cached only">>)),
    {ok,#{context:=Base}} = erm_dj_intent:parse(<<"play ambient from Ektoplazm at 90 BPM, cached only">>),
    ?assertEqual(#{source=>ektoplazm,tags=>[<<"ambient">>],tempo=>90,cached_only=>true},Base),
    O = #{context=>Base,current_track=>#{artist=><<"A">>,tags=>[<<"Dub">>,<<"Ambient">>],
                                        path=><<"/private/path">>},llm_enabled=>false},
    ?assertEqual({ok,#{action=>select,context=>Base#{preferred_tags=>[<<"ambient">>,<<"dub">>]}}},
                 erm_dj_intent:plan(<<"more like this">>,O)),
    ?assertEqual({ok,#{action=>select,context=>Base#{artist=><<"A">>}}},
                 erm_dj_intent:plan(<<"same artist">>,O)),
    {ok,#{context:=Mood}} = erm_dj_intent:plan(<<"make it more energetic">>,O),
    ?assertEqual(Base,maps:without([mood,preferred_tags],Mood)),
    ?assertEqual(<<"energetic">>,maps:get(mood,Mood)),
    ?assertEqual({ok,#{action=>select,context=>Mood#{tempo=>100}}},
                 erm_dj_intent:plan(<<"faster">>,O#{context=>Mood})),
    ?assertEqual({error,needs_track_reference},erm_dj_intent:parse(<<"same artist">>)),
    ?assertEqual({error,needs_track_reference},
                 erm_dj_intent:plan(<<"more like this">>,O#{current_track=>#{artist=><<"Unknown artist">>}})).

named_selection_and_model_test() ->
    ?assertMatch({ok,#{context:=#{title:=<<"Stand By">>,artist:=<<"A">>}}},
                 erm_dj_intent:parse(<<"play \"Stand By\" by A">>)),
    ?assertMatch({ok,#{context:=#{album:=<<"Midsummer">>,source:=ektoplazm}}},
                 erm_dj_intent:parse(<<"play album Midsummer from Ektoplazm">>)),
    ?assertMatch({error,_},erm_dj_intent:parse(<<"play title /private/file">>)),
    M = (model(<<"select">>,<<>>,[],0,0,0))#{<<"mood">>=><<"focus">>,<<"title">>=><<"Piece">>,
                                            <<"album">>=><<"Archive">>,<<"source">>=><<>>},
    ?assertMatch({ok,#{context:=#{mood:=<<"focus">>,title:=<<"Piece">>,album:=<<"Archive">>}}},
                 erm_dj_intent:validate(M)),
    lists:foreach(fun(Bad) ->
        ?assertEqual({error,invalid_dj_intent},erm_dj_intent:validate(maps:merge(M,Bad)))
    end,[#{<<"action">>=><<"pause">>},#{<<"mood">>=><<"run_shell">>},
         #{<<"title">>=><<"https://example.invalid">>},#{<<"album">>=>123},
         #{<<"cached_only">>=>true}]).

malformed_tempo_test() ->
    [?assertMatch({error, _}, erm_dj_intent:parse(T)) || T <-
        [<<"play at -120 bpm">>, <<"play at - 120 bpm">>, <<"play at 120.5 bpm">>,
         <<"play 301 bpm">>, <<"play 19 bpm">>, <<"play 150-120 bpm">>,
         <<"play 90 bpm and 120 bpm">>, <<"play jazz at nonsense bpm">>]].

request_boundaries_test() ->
    ?assertMatch({error, _}, erm_dj_intent:parse(<<255>>)),
    ?assertMatch({error, _}, erm_dj_intent:parse(binary:copy(<<"a">>, 2049))),
    ?assertMatch({error, _}, erm_dj_intent:parse(<<"play", 0, "jazz">>)),
    ?assertEqual({error, unsupported_exclusion}, erm_dj_intent:parse(<<"do not play jazz">>)),
    ?assertEqual({error, unsupported_exclusion}, erm_dj_intent:parse(<<"play jazz but not pop">>)),
    ?assertEqual({error, unsupported_request}, erm_dj_intent:plan(<<"erase all files">>, #{llm_enabled => false})),
    ?assertEqual({error, invalid_artist}, erm_dj_intent:parse(<<"play by">>)).

model_schema_test() ->
    Good = model(<<"select">>, <<"Globular">>, [<<"psydub">>], 80, 90, 0),
    ?assertEqual({ok, #{action => select, context => #{artist => <<"Globular">>,
        tags => [<<"psydub">>], tempo => #{min => 80, max => 90}}}}, erm_dj_intent:validate(Good)),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Good#{<<"url">> => <<"https://bad.test">>})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Good#{<<"action">> => <<"shell">>})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Good#{<<"tempo_min">> => 150})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Good#{<<"tags">> => [42]})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(Good#{<<"artist">> => <<"/tmp/a">>})),
    ?assertEqual({error, invalid_dj_intent}, erm_dj_intent:validate(model(<<"pause">>, <<"Globular">>, [], 0, 0, 0))),
    ?assertEqual({error, unsupported_request}, erm_dj_intent:validate(model(<<"select">>, <<>>, [], 0, 0, 0))),
    ?assertEqual({ok, #{action => volume, value => 10}},
        erm_dj_intent:validate(model(<<"volume">>, <<>>, [], 0, 0, 10))).

model(Action, Artist, Tags, Lo, Hi, Value) ->
    #{<<"action">> => Action, <<"artist">> => Artist, <<"tags">> => Tags,
      <<"tempo_min">> => Lo, <<"tempo_max">> => Hi, <<"value">> => Value}.
