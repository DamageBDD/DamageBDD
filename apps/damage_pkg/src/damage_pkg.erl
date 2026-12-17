%% One local inventory per node. Publish the index and inventory together.
-module(damage_pkg).
-behaviour(gen_server).
-export([start_link/0, sync/0, status/0, package/1, updates/0, affected/0,
         dependents/1, relations/1, verify/1, verify/2, view/1]).
-export([init/1, handle_call/3, handle_info/2, handle_cast/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
sync() -> call(sync).
status() -> call(status).
package(Name) -> call({package, Name}).
updates() -> call(updates).
affected() -> call(affected).
dependents(Name) -> call({dependents, Name}).
relations(Name) -> call({relations, Name}).
verify(Check) -> verify(current, Check).
verify(Id, Check) -> call({verify, Id, Check}).

view(Request) -> call({view, Request}).

call(Request) ->
    try gen_server:call(?MODULE, Request, 120000)
    catch exit:_ -> {error, package_service_unavailable}
    end.

init([]) ->
    case interval() of disabled -> ok; _ -> self() ! tick end,
    {ok, {error, not_synced}}.

interval() ->
    case application:get_env(damage_pkg, sync_interval_seconds, 0) of
        N when is_integer(N), N >= 30, N =< 86400 -> N * 1000;
        _ -> disabled
    end.

handle_info(tick, Previous) ->
    State = refresh(Previous),
    case interval() of
        disabled -> ok;
        Ms -> erlang:send_after(Ms, self(), tick)
    end,
    {noreply, State};
handle_info(_, State) -> {noreply, State}.

handle_cast(_, State) -> {noreply, State}.

handle_call({view, sync}, _, Previous) ->
    State = refresh(Previous),
    {reply, damage_pkg_view:render(overview, State), State};
handle_call(sync, _, Previous) ->
    State = refresh(Previous),
    {reply, summary(State), State};
handle_call(_, _, {error, _} = Error) -> {reply, Error, Error};
handle_call({verify, Id, Check}, _, State) ->
    verified(Id, Check, result, State);
handle_call({view, {verify, Id, Check}}, _, State) ->
    verified(Id, Check, overview, State);
handle_call({view, Request}, _, State) ->
    {reply, damage_pkg_view:render(Request, State), State};
handle_call(Request, _, State) -> {reply, query(Request, State), State}.

%% Both Damage steps and interactive checks go through this serial boundary.
%% Never attach a check from another snapshot to the current package list.
verified(Id, Check, Mode, #{summary := #{snapshot := Current}} = S)
        when Id =:= Current; Id =:= current ->
    Result = check(Check, S),
    case Result of
        {error, inventory_changed} -> {reply, Result, Result};
        _ ->
            Next = remember(Check, Result, S),
            case Mode =:= overview andalso maps:is_key(Check, maps:get(checks, Next)) of
                true -> {reply, damage_pkg_view:render(overview, Next), Next};
                false -> {reply, Result, Next}
            end
    end;
verified(_, _, _, S) -> {reply, {error, snapshot_changed}, S}.

remember(database, Result, S) -> record_check(database, Result, S);
remember({files, Name} = Check, Result, #{packages := P} = S) when is_map_key(Name, P) ->
    record_check(Check, Result, S);
remember(_, _, S) -> S.

record_check(Key, Result, #{checks := Checks} = S) ->
    S#{checks := Checks#{Key => {erlang:system_time(second), Result}}}.

refresh(Previous) ->
    case damage_pkg_arch:scan() of
        {ok, Packages, Updates} ->
            try
                Graph = case Previous of
                    #{packages := Packages, graph := Existing} -> Existing;
                    _ -> ecai_pkg_index:build(Packages)
                end,
                Holds = damage_pkg_actions:holds(),
                Identity = case Holds of
                    [] -> {Packages, Updates};
                    _ -> {Packages, Updates, Holds}
                end,
                Id = binary:encode_hex(crypto:hash(sha256,
                    term_to_binary(Identity, [deterministic]))),
                Summary = #{snapshot => Id, scanned_at => erlang:system_time(second),
                            installed => map_size(Packages), updates => map_size(Updates)},
                Checks = case Previous of
                    #{summary := #{snapshot := Id}, checks := Old} -> Old;
                    _ -> #{}
                end,
                Affected = maps:from_keys(ecai_pkg_index:affected(Graph, maps:keys(Updates)), true),
                #{summary => Summary, packages => Packages, updates => Updates, graph => Graph,
                  checks => Checks, affected => Affected, holds => Holds}
            catch
                throw:invalid_holds -> {error, invalid_holds};
                error:undef -> {error, ecai_unavailable};
                error:_ -> {error, index_failed}
            end;
        Error -> Error
    end.

summary(#{summary := Summary}) -> {ok, Summary};
summary(Error) -> Error.

query(status, S) -> summary(S);
query(updates, S) -> {ok, maps:get(updates, S)};
query(affected, #{affected := A}) -> {ok, lists:sort(maps:keys(A))};
query({dependents, N}, #{graph := G}) -> {ok, ecai_pkg_index:dependents(G, N)};
query({relations, N}, #{graph := G}) -> {ok, ecai_pkg_index:relations(G, N)};
query({package, N}, #{packages := Packages}) ->
    case maps:find(N, Packages) of
        error -> {error, not_installed};
        Found -> Found
    end;
query(_, _) -> {error, invalid_request}.

check(database, S) -> damage_pkg_arch:check(database, maps:get(packages, S));
check(no_updates, #{updates := U}) when map_size(U) =:= 0 -> ok;
check(no_updates, _) -> {error, updates_available};
check({installed, N}, #{packages := P}) when is_map_key(N, P) -> ok;
check({installed, _}, _) -> {error, not_installed};
check({files, N}, S) ->
    case check({installed, N}, S) of
        ok -> damage_pkg_arch:check({files, N}, maps:get(packages, S));
        Error -> Error
    end;
check({requires, N, Cap}, #{graph := G}) ->
    case lists:any(fun(R) ->
        ecai_relation:predicate(R) =:= requires andalso
        ecai_relation:object(R) =:= {arch_capability, Cap}
    end, ecai_pkg_index:relations(G, N)) of
        true -> ok;
        false -> {error, dependency_not_declared}
    end;
check(_, _) -> {error, invalid_check}.
