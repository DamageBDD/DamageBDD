#!/bin/sh
# Standalone test using real pacman, a private DB and no network or root access.
set -eu
cd "$(dirname "$0")/../../.."
pacman=$(command -v pacman)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PKG_FIXTURE="$tmp"
mkdir -p "$tmp/db/local" "$tmp/db/sync" "$tmp/repo"
printf '9\n' > "$tmp/db/local/ALPM_DB_VERSION"
printf '[options]\n[core]\nSigLevel = Never\n' > "$tmp/pacman.conf"
printf '#!/bin/sh\nexec "%s" --config "%s/pacman.conf" "$@"\n' "$pacman" "$tmp" > "$tmp/pacman"
chmod +x "$tmp/pacman"
for name in baseunit demo; do
    dir="$tmp/db/local/$name-1-1"
    mkdir "$dir"
    printf '%%NAME%%\n%s\n\n%%VERSION%%\n1-1\n\n%%ARCH%%\nx86_64\n\n' "$name" > "$dir/desc"
    if [ "$name" = demo ]; then
        printf '%%DEPENDS%%\nbaseunit>=1\n\n' >> "$dir/desc"
        file=env
        ver=1-1
    else
        file=ls
        ver=2-1
    fi
    printf '%%FILES%%\nusr/bin/%s\n\n' "$file" > "$dir/files"
    mkdir "$tmp/repo/$name-$ver"
    sed "s/^1-1$/$ver/" "$dir/desc" > "$tmp/repo/$name-$ver/desc"
done
tar czf "$tmp/db/sync/core.db" -C "$tmp/repo" baseunit-2-1 demo-1-1
cp -R "$tmp/repo/baseunit-2-1" "$tmp/repo/baseunit-1-1"
cp "$tmp/db/local/baseunit-1-1/desc" "$tmp/repo/baseunit-1-1/desc"
tar czf "$tmp/current.db" -C "$tmp/repo" baseunit-1-1 demo-1-1
cp apps/damage_pkg/src/damage_pkg.app.src "$tmp/damage_pkg.app"
erlc -Werror +debug_info -I apps/damage/include -o "$tmp" -DPACMAN='"'"$tmp"'/pacman"' \
    apps/damage_pkg/src/*.erl apps/ecai/src/ecai_relation.erl apps/ecai/src/ecai_pkg_index.erl \
    apps/damage/src/steps_utils.erl apps/damage/src/steps_damage_pkg.erl \
    apps/damage_pkg/test/damage_pkg_tests.erl
erl -noshell -pa "$tmp" -eval '
    ok = eunit:test(damage_pkg_tests, [verbose]),
    Root = os:getenv("PKG_FIXTURE") ++ "/db",
    ok = application:load(damage_pkg),
    ok = application:set_env(damage_pkg, dbpath, Root),
    ok = application:set_env(damage, node_admins, [<<"test">>]),
    {ok, _} = application:ensure_all_started(damage_pkg),
    C = #{public_key => <<"test">>},
    true = steps_utils:step_module_allowed(steps_damage_pkg, C),
    Refresh = ["I refresh the Arch package inventory"],
    #{step_spend := _} = steps_damage_pkg:step_dry([], C, <<"Given">>, 1, Refresh, []),
    {error, not_synced} = damage_pkg:status(),
    Run = fun(Context, Parts) -> steps_damage_pkg:step([], Context, <<"Then">>, 1, Parts, []) end,
    #{fail := _} = Run(C, ["the Arch package database is consistent"]),
    C1 = Run(C, Refresh),
    #{arch_inventory := #{updates := 1, installed := 2}} = C1,
    #{arch_inventory := #{snapshot := Id}} = C1,
    {ok, #{affected := 2, database := #{status := unchecked}, packages := [
        #{name := <<"baseunit">>, upgrade := <<"2-1">>, affected := true},
        #{name := <<"demo">>, upgrade := <<>>, affected := true}
    ]}} = damage_pkg_view:overview(),
    {ok, #{requires := [#{name := <<"baseunit">>, spec := <<"baseunit>=1">>,
                            providers := [<<"baseunit">>]}]}} = damage_pkg_view:detail(Id, <<"demo">>),
    {ok, #{dependents := [<<"demo">>]}} = damage_pkg_view:detail(Id, <<"baseunit">>),
    {error, not_installed} = damage_pkg_view:detail(Id, <<"missing">>),
    {error, snapshot_changed} = damage_pkg_view:detail(<<"old">>, <<"demo">>),
    {error, snapshot_changed} = damage_pkg_view:verify(<<"old">>, database),
    {error, invalid_request} = damage_pkg_view:verify(Id, {install, <<"demo">>}),
    {error, not_installed} = damage_pkg_view:verify(Id, {files, <<"--help">>}),
    C1 = Run(C1, ["the Arch package", "demo", "is installed"]),
    C1 = Run(C1, ["the Arch package", "demo", "requires", "baseunit"]),
    C1 = Run(C1, ["the Arch package", "demo", "has no missing files"]),
    C1 = Run(C1, ["the Arch package database is consistent"]),
    {ok, #{database := #{status := passed}, packages := [
        #{files := #{status := unchecked}}, #{files := #{status := passed, checked_at := At}}
    ]}} = damage_pkg_view:sync(),
    true = At > 0,
    {ok, #{database := #{status := passed}}} = damage_pkg_view:verify(Id, database),
    #{fail := _} = Run(C1, ["there are no pending Arch upgrades"]),
    #{fail := _} = Run(C1, ["the Arch package", "missing", "is installed"]),
    {ok, [<<"baseunit">>, <<"demo">>]} = damage_pkg:affected(),
    {error, snapshot_changed} = damage_pkg:verify(<<"old">>, database),
    ok = file:write_file(Root ++ "/local/demo-1-1/files", <<"%FILES%\nusr/bin/damage-missing-fixture\n\n">>),
    #{fail := _} = Run(C1, ["the Arch package", "demo", "has no missing files"]),
    {ok, #{packages := [_, #{files := #{status := failed}}]}} = damage_pkg_view:overview(),
    {ok, #{packages := [_, #{files := #{status := failed}}]}} =
        damage_pkg_view:verify(Id, {files, <<"demo">>}),
    ok = file:rename(Root ++ "/../current.db", Root ++ "/sync/core.db"),
    C2 = Run(C, Refresh),
    C2 = Run(C2, ["there are no pending Arch upgrades"]),
    #{fail := _} = Run(C1, ["the Arch package", "demo", "is installed"]),
    {ok, []} = damage_pkg:affected(),
    {ok, #{database := #{status := unchecked}, packages := [
        _, #{files := #{status := unchecked}}]}} = damage_pkg_view:overview(),
    ok = file:rename(Root ++ "/local/demo-1-1", Root ++ "/../removed"),
    {error, inventory_changed} = damage_pkg:verify(database),
    {error, inventory_changed} = damage_pkg_view:overview(),
    ok = file:rename(Root ++ "/../removed", Root ++ "/local/demo-1-1"),
    {ok, _} = damage_pkg_view:sync(),
    ok = file:write_file(Root ++ "/db.lck", <<>>),
    {error, database_locked} = damage_pkg:sync(),
    {error, database_locked} = damage_pkg:updates(),
    ok = file:delete(Root ++ "/db.lck"),
    ok = file:delete(Root ++ "/sync/core.db"),
    {error, _} = damage_pkg:sync(),
    io:format("Arch integration passed~n"), halt(0).'
