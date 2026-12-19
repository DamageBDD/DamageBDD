%% Only a terminal response is supported. Body reads must never occur.
-module(cowboy_req).
-export([reply/4]).
reply(Code, _Headers, _Body, req) -> {response, Code}.
