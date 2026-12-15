-module(damage_reports_cid_tests).
-include_lib("eunit/include/eunit.hrl").

report_binding_validation_test() ->
    Malformed = <<"QmdF9f4SMWgyXIi5ZUxKfouCGHfC5SJvZ52AqbRdXmFd2">>,
    Valid = <<"QmdF4hVR9nmJjxkqfr3YpD3Bre2xw9yg1ApnLDk1GLxfQf">>,
    lists:foreach(
        fun({Bindings, IsMalformed}) ->
            Req = #{bindings => Bindings},
            ?assertEqual({IsMalformed, Req, #{}}, damage_reports:malformed_request(Req, #{}))
        end,
        [
            {#{hash => Malformed}, true},
            {#{hash => Malformed, path => <<"report.html">>}, true},
            {#{hash => Valid}, false},
            {#{hash => Valid, path => <<"report.html">>}, false},
            {#{}, false}
        ]
    ).
