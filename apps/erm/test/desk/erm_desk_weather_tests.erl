-module(erm_desk_weather_tests).
-include_lib("eunit/include/eunit.hrl").
-define(W, erm_desk_weather).

encode(Map) -> iolist_to_binary(json:encode(Map)).
current(Code, Day, Temp, Wind) ->
    encode(#{current => #{weather_code => Code, is_day => Day,
                          temperature_2m => Temp, wind_speed_10m => Wind}}).

conditions_test() ->
    ?assertEqual({ok, #{temperature => -2, wind => 9, condition => <<"Clear">>,
                        icon => <<"weather-clear-night">>}},
                 ?W:decode(current(0, 0, -1.9, 8.5))),
    ?assertMatch({ok, #{icon := <<"weather-few-clouds">>}}, ?W:decode(current(2, 1, 12, 3))),
    ?assertMatch({ok, #{icon := <<"weather-storm">>}}, ?W:decode(current(99, 0, 12, 3))),
    Codes = [0,1,2,3,45,48,51,53,55,56,57,61,63,65,66,67,71,73,75,77,80,81,82,85,86,95,96,97,99],
    [?assertMatch({ok, #{icon := <<"weather-", _/binary>>}}, ?W:decode(current(C, 1, 1, 1)))
     || C <- Codes].

invalid_response_test() ->
    WrongUnits = (json:decode(current(0, 1, 77, 20)))#{current_units => #{temperature_2m => <<"°F"/utf8>>}},
    Invalid = [<<"not JSON">>, <<"{">>, <<"{}">>, encode(#{error => true}),
               current(1, 0, null, 2), current(1, 1, 60, -2), current(4, 1, 23, 9),
               current(1, 3, 23, 1), binary:copy(<<" ">>, 32769), encode(WrongUnits)],
    [?assertEqual({error, invalid_response}, ?W:decode(B)) || B <- Invalid].

coordinates_test() ->
    [?assertEqual({error, invalid_coordinates}, ?W:fetch(X,Y))
     || {X,Y} <- [{-91, 180}, {45, -181}, {<<"3">>, 0}, {0, null}, {0, 1 bsl 5000}]],
    ?assertMatch({ok, <<"https://api.open-meteo.com/v1/forecast?latitude=-90.0000&longitude=180.0000&",
                       _/binary>>}, ?W:forecast_url(-90.0, 180)).

search_input_test() ->
    [?assertEqual({error, invalid_city}, ?W:search(B))
     || B <- [<<"  ">>, <<"a">>, <<"a\nb">>, <<255>>, binary:copy(<<"b">>, 129), 22]],
    ?assertEqual({ok, <<"https://geocoding-api.open-meteo.com/v1/search?name=",
                        "Z%C3%BCrich%20%26%23%3F%3D&count=5&language=en&format=json">>},
                 ?W:search_url(<<" Zürich &#?= "/utf8>>)).

search_response_test() ->
    Good = #{name => <<"Berlin">>, admin1 => <<"Berlin">>, country_code => <<"DE">>,
             latitude => 52, longitude => 13.4},
    Rows = [Good, Good#{latitude => 95}, Good#{name => <<"\n">>}, #{}, null],
    ?assertEqual({ok, [#{name => <<"Berlin, DE">>, lat => 52.0, lon => 13.4}]},
                 ?W:decode_search(encode(#{results => Rows}))),
    {ok, Five} = ?W:decode_search(encode(#{results => lists:duplicate(12, Good)})),
    ?assertEqual(5, length(Five)),
    ?assertEqual({ok, []}, ?W:decode_search(encode(#{generationtime_ms => 0.3}))),
    ?assertEqual({error, invalid_response}, ?W:decode_search(encode(#{results => null}))),
    ?assertEqual({error, invalid_response}, ?W:decode_search(encode(#{error => true}))).
