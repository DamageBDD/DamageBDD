%% Shared desktop and dashboard read model. Keep large ECAI maps inside
%% damage_pkg and materialize only the selected package's neighbourhood.
-module(damage_pkg_view).
-export([overview/0, sync/0, detail/2, verify/2, render/2]).

overview() -> damage_pkg:view(overview).
sync() -> damage_pkg:view(sync).
detail(Id, Name) when is_binary(Id), is_binary(Name) -> damage_pkg:view({detail, Id, Name});
detail(_, _) -> {error, invalid_request}.
verify(Id, database) when is_binary(Id) -> damage_pkg:view({verify, Id, database});
verify(Id, {files, Name} = Check) when is_binary(Id), is_binary(Name) ->
    damage_pkg:view({verify, Id, Check});
verify(_, _) -> {error, invalid_request}.

render(_, {error, _} = Error) -> Error;
render(overview, #{summary := Summary, packages := P, updates := U,
                   affected := A, checks := Checks}) ->
    Rows = [row(N, maps:get(N, P), maps:get(N, U, #{}), A, Checks)
            || N <- lists:sort(maps:keys(P))],
    {ok, Summary#{affected => map_size(A), packages => Rows, database => status(database, Checks)}};
render({detail, Id, Name}, #{summary := #{snapshot := Id}, graph := G, packages := P}) ->
    case maps:find(Name, P) of
        error -> {error, not_installed};
        {ok, #{version := Version, provides := Provides}} ->
            Requires = [#{name => Cap, spec => Spec, providers => ecai_pkg_index:providers(G, Cap)}
                || #{predicate := requires, object := {arch_capability, Cap},
                     meta := #{spec := Spec}} <- ecai_pkg_index:relations(G, Name)],
            {ok, #{snapshot => Id, name => Name, version => Version, requires => Requires,
                   provides => Provides, dependents => ecai_pkg_index:dependents(G, Name)}}
    end;
render({detail, _, _}, _) -> {error, snapshot_changed};
render(_, _) -> {error, invalid_request}.

row(N, #{version := V}, U, A, Checks) ->
    #{name => N, version => V, upgrade => maps:get(to, U, <<>>),
      upgrade_flags => maps:get(flags, U, []), affected => maps:is_key(N, A),
      files => status({files, N}, Checks)}.

status(Key, Checks) ->
    case maps:get(Key, Checks, undefined) of
        undefined -> #{status => unchecked, checked_at => 0, reason => <<>>};
        {T, ok} -> #{status => passed, checked_at => T, reason => <<>>};
        {T, {error, E}} -> #{status => failed, checked_at => T, reason => reason(E)}
    end.

%% Never expose stderr, paths, stack traces or user-supplied text.
reason({pacman_check_failed, Code}) ->
    iolist_to_binary(io_lib:format("pacman exited with status ~B", [Code]));
reason(database_locked) -> <<"Pacman database is locked">>;
reason(timeout) -> <<"Pacman timed out">>;
reason(pacman_missing) -> <<"Pacman is unavailable">>;
reason(output_limit) -> <<"Pacman output limit exceeded">>;
reason(_) -> <<"Could not complete the check">>.
