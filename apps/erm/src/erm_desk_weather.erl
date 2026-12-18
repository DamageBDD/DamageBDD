%% Optional desktop weather. Call from a worker only after the user selects
%% a location. The public Open-Meteo API is for non-commercial use.
%% https://open-meteo.com/en/docs and /en/docs/geocoding-api
-module(erm_desk_weather).
-export([fetch/2, search/1, decode/1]).
-ifdef(TEST).
-export([decode_search/1, search_url/1, forecast_url/2]).
-endif.

-define(MAX_BYTES, 32768).
-define(MAX_RESULTS, 5).

fetch(Lat, Lon) -> request(forecast_url(Lat, Lon), fun decode/1).
search(City) -> request(search_url(City), fun decode_search/1).

request({error, _} = Error, _) -> Error;
request({ok, Url}, Decode) ->
    %% --disable must be first to ignore .curlrc. Do not follow redirects.
    %% The port applies a second size limit even on older curl versions.
    Args = ["--disable", "--silent", "--fail", "--proto", "=https", "--globoff",
            "--connect-timeout", "8", "--max-time", "12", "--max-filesize",
            integer_to_list(?MAX_BYTES), "--user-agent", "ERM-Desk/1.0",
            "--url", binary_to_list(Url)],
    case erm_menu_exec:run("curl", Args, 13000, ?MAX_BYTES) of
        {ok, Body} -> Decode(Body);
        {error, not_found} -> {error, curl_missing};
        {error, {exit_status, 28}} -> {error, timeout};
        {error, timeout} -> {error, timeout};
        {error, _} -> {error, unavailable}
    end.

coordinates(Lat, Lon) ->
    is_number(Lat) andalso abs(Lat) =< 90 andalso
    is_number(Lon) andalso abs(Lon) =< 180.

forecast_url(Lat, Lon) ->
    case coordinates(Lat, Lon) of
        true ->
            X = float_to_binary(float(Lat), [{decimals, 4}]),
            Y = float_to_binary(float(Lon), [{decimals, 4}]),
            {ok, <<"https://api.open-meteo.com/v1/forecast?latitude=", X/binary,
                   "&longitude=", Y/binary, "&temperature_unit=celsius&wind_speed_unit=kmh",
                   "&current=temperature_2m,weather_code,wind_speed_10m,is_day">>};
        false -> {error, invalid_coordinates}
    end.

search_url(City) ->
    case text(City) of
        [_, _ | _] = Name ->
            Query = uri_string:quote(unicode:characters_to_binary(Name)),
            {ok, <<"https://geocoding-api.open-meteo.com/v1/search?name=", Query/binary,
                   "&count=", (integer_to_binary(?MAX_RESULTS))/binary,
                   "&language=en&format=json">>};
        _ -> {error, invalid_city}
    end.

%% Reject controls and invalid UTF-8 both at the UI boundary and in labels
%% supplied by the geocoder. Never create an atom from a response.
text(B) when is_binary(B), byte_size(B) =< 128 ->
    case unicode:characters_to_list(B) of
        L when is_list(L) ->
            case lists:all(fun(C) -> (C >= 32 andalso C < 127) orelse C >= 160 end, L) of
                true -> string:trim(L);
                false -> []
            end;
        _ -> []
    end;
text(_) -> [].

decode_search(Body) -> parse(Body, fun locations/1).
decode(Body) -> parse(Body, fun weather/1).

parse(Body, Extract) when is_binary(Body), byte_size(Body) =< ?MAX_BYTES ->
    try {ok, Extract(json:decode(Body))}
    catch error:_ -> {error, invalid_response}
    end;
parse(_, _) -> {error, invalid_response}.

locations(#{<<"error">> := true}) -> error(api_error);
locations(#{<<"results">> := Rows}) when is_list(Rows) ->
    [#{name => label(City, Row), lat => float(Lat), lon => float(Lon)}
     || #{<<"name">> := City, <<"latitude">> := Lat, <<"longitude">> := Lon} = Row
            <- lists:sublist(Rows, ?MAX_RESULTS),
        coordinates(Lat, Lon), text(City) =/= []];
%% No matches: Open-Meteo omits the empty results array.
locations(#{<<"generationtime_ms">> := T} = R) when is_number(T), not is_map_key(<<"results">>, R) ->
    [].

label(City, Row) ->
    Country = maps:get(<<"country_code">>, Row, <<>>),
    Fields = [City, maps:get(<<"admin1">>, Row, <<>>), Country],
    Parts = lists:uniq([T || F <- Fields, T <- [text(F)], T =/= []]),
    case unicode:characters_to_binary(lists:join(", ", Parts)) of
        Label when byte_size(Label) =< 128 -> Label;
        _ -> unicode:characters_to_binary(text(City))
    end.

weather(#{<<"current">> := #{<<"temperature_2m">> := Temp, <<"wind_speed_10m">> := Wind,
                              <<"weather_code">> := Code, <<"is_day">> := Day}} = Reply)
  when is_number(Temp), abs(Temp) =< 110, is_number(Wind), Wind >= 0, Wind =< 500,
       is_integer(Code), (Day =:= 0 orelse Day =:= 1) ->
    Units = maps:get(<<"current_units">>, Reply, #{}),
    <<"°C"/utf8>> = maps:get(<<"temperature_2m">>, Units, <<"°C"/utf8>>),
    <<"km/h">> = maps:get(<<"wind_speed_10m">>, Units, <<"km/h">>),
    {Description, Icon} = condition(Code),
    Suffix = case Day =:= 0 andalso Code =< 2 of
        true -> <<"-night">>;
        false -> <<>>
    end,
    #{temperature => round(Temp), wind => round(Wind), condition => Description,
      icon => <<"weather-", Icon/binary, Suffix/binary>>}.

%% Open-Meteo WMO codes, grouped into short labels and themed icons.
condition(0) -> {<<"Clear">>, <<"clear">>};
condition(1) -> {<<"Mostly clear">>, <<"few-clouds">>};
condition(2) -> {<<"Partly cloudy">>, <<"few-clouds">>};
condition(3) -> {<<"Overcast">>, <<"overcast">>};
condition(C) when C =:= 45; C =:= 48 -> {<<"Fog">>, <<"fog">>};
condition(C) when C =:= 51; C =:= 53; C =:= 55 -> {<<"Drizzle">>, <<"showers-scattered">>};
condition(C) when C =:= 56; C =:= 57 -> {<<"Freezing drizzle">>, <<"showers-scattered">>};
condition(61) -> {<<"Light rain">>, <<"showers-scattered">>};
condition(63) -> {<<"Rain">>, <<"showers">>};
condition(65) -> {<<"Heavy rain">>, <<"showers">>};
condition(C) when C =:= 66; C =:= 67 -> {<<"Freezing rain">>, <<"showers">>};
condition(C) when C =:= 71; C =:= 73; C =:= 75; C =:= 77 -> {<<"Snow">>, <<"snow">>};
condition(C) when C =:= 80; C =:= 81; C =:= 82 -> {<<"Showers">>, <<"showers">>};
condition(C) when C =:= 85; C =:= 86 -> {<<"Snow showers">>, <<"snow">>};
condition(C) when C =:= 95; C =:= 97 -> {<<"Thunderstorm">>, <<"storm">>};
condition(C) when C =:= 96; C =:= 99 -> {<<"Storm with hail">>, <<"storm">>}.
