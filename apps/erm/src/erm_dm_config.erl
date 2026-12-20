%%% Shared trusted display-manager configuration (maps and proplists).
-module(erm_dm_config).

-export([get/2, options/1, session_id/0, user_unit/0, session_target/0, pinephone/0, phone_env/0]).

%% The system launcher selects the same profile for GTKGS and the PAM helper.
pinephone() -> os:getenv("ERM_LAYOUT_PROFILE") =:= "pinephone".

phone_env() ->
    case pinephone() of
        true -> ["ERM_LAYOUT_PROFILE", "ERM_VIRTUAL_KEYBOARD",
                 "GDK_SCALE", "GDK_BACKEND", "GSK_RENDERER"];
        false -> []
    end.

get(Key, Default) ->
    maps:get(Key, options(application:get_env(erm, display_manager, #{})), Default).

options(Map) when is_map(Map) -> Map;
options(List) when is_list(List) -> maps:from_list(List).

session_id() ->
    %% Only an opaque catalog ID crosses the greetd authentication boundary.
    %% The catalog validates and resolves it again in the authenticated VM.
    case os:getenv("ERM_SESSION_ID") of
        false -> get(default_session, "herbstluftwm");
        Value -> Value
    end.

user_unit() -> get(user_unit, "erm-user.service").
session_target() -> get(session_target, "erm-session.target").
