-module(steps_fail2ban_zh).

-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-include_lib("damage.hrl").

-damage_roles([node_admin]).
-export([matches_step/1, step/6, step_dry/6]).

-define(EXCLUSIONS, ["我将IP排除列表设置为"]).
-define(BAN(Duration), ["该IP必须被禁止", Duration, "秒"]).
-define(STATUS(Count, Status, Window),
    ["该IP在最近", Window, "秒内发出了超过", Count, "次状态为", Status, "的请求"]).

matches_step(?EXCLUSIONS) -> true;
matches_step(?BAN(_)) -> true;
matches_step(?STATUS(_, _, _)) -> true;
matches_step([_ | _] = Parts) -> matches_step(decoded_parts(Parts));
matches_step(_) -> false.

%% The renderer tokenizes binaries into UTF-8 byte lists. Direct callers also
%% pass Unicode charlists, which the literal clauses above already recognize.
decoded_parts(Parts) ->
    try [unicode:characters_to_list(list_to_binary(P)) || P <- Parts] of
        Parts -> [];
        Decoded -> Decoded
    catch
        error:badarg -> []
    end.

step_dry(Config, Context, Keyword, N, ?EXCLUSIONS = Parts, Body) ->
    quote(Config, Context, Keyword, N, Parts, Body);
step_dry(Config, Context, <<"Then">>, N, ?BAN(_) = Parts, Body) ->
    quote(Config, Context, <<"Then">>, N, Parts, Body);
step_dry(Config, Context, Keyword, N, ?STATUS(_, _, _) = Parts, Body) ->
    quote(Config, Context, Keyword, N, Parts, Body);
step_dry(Config, Context, Keyword, N, [_ | _] = Parts, Body) ->
    step_dry(Config, Context, Keyword, N, decoded_parts(Parts), Body).

quote(Config, Context, Keyword, N, Parts, Body) ->
    steps_utils:ensure_admin(Context),
    steps_utils:step_dry(Config, Context, Keyword, N, Parts, Body).

step(Config, Context, Keyword, N, ?EXCLUSIONS, Body) ->
    steps_fail2ban:step(Config, Context, Keyword, N, ["I set the IP exclusion list to"], Body);
step(Config, Context, <<"Then">>, N, ?BAN(Duration), Body) ->
    steps_fail2ban:step(Config, Context, <<"Then">>, N,
        ["the IP must be banned for", Duration, "seconds"], Body);
step(Config, Context, Keyword, N, ?STATUS(Count, Status, Window), Body) ->
    steps_fail2ban:step(Config, Context, Keyword, N,
        ["the IP has made more than", Count, "requests with status", Status, "in the last", Window, "seconds"],
        Body);
step(Config, Context, Keyword, N, [_ | _] = Parts, Body) ->
    step(Config, Context, Keyword, N, decoded_parts(Parts), Body).
