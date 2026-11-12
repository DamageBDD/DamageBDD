%% Adapter contract for the actual ECAI knowledge/model service.
%% Implement this behaviour locally, or configure the included HTTP adapter.
-module(damage_ecai_chat_backend).
-callback capabilities(map()) -> {ok, map()} | {error, atom()}.
-callback retrieve(map(), binary(), map()) -> {ok, [map()]} | {error, atom()}.
-callback converse(map(), [map()], [map()], map()) -> {ok, map()} | {error, atom()}.
