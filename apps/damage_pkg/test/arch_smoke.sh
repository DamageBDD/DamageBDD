#!/bin/sh
# Standalone test using real pacman, a private DB and no network or root access.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PKG_FIXTURE="$tmp"
export ERL_CRASH_DUMP="$tmp/erl_crash.dump"
mkdir -p "$tmp/db/local" "$tmp/db/sync" "$tmp/repo" "$tmp/damage_pkg/priv" "$tmp/damage_pkg/ebin"
printf '9\n' > "$tmp/db/local/ALPM_DB_VERSION"
printf '# Managed by ERM\n' > "$tmp/holds.conf"
printf '[options]\nDBPath = %s/db\nInclude = %s/holds.conf\n[core]\nSigLevel = Never\n' "$tmp" "$tmp" > "$tmp/pacman.conf"
# Compile with a private app layout. Only the private copy of the planner
# sees test paths. Its normal sanitized subprocess environment stays intact.
python3 -I - <<'FIXTURE'
import os
from pathlib import Path
import shlex
import shutil
root = Path(os.environ["PKG_FIXTURE"])
data = Path("apps/damage_pkg/priv/erm-pkg").read_text()
for tool in ("pacman", "pacman-conf"):
    binary = shutil.which(tool)
    if not binary:
        raise SystemExit(f"Missing {tool}")
    wrapper = root / tool
    args = [str(Path(binary).absolute()), "--config", str(root / "pacman.conf")]
    libs = shlex.quote(os.environ.get("LD_LIBRARY_PATH", ""))
    wrapper.write_text(f'#!/bin/sh\nexport LD_LIBRARY_PATH={libs}\nexec {shlex.join(args)} "$@"\n')
    wrapper.chmod(0o700)
    original = f'"/usr/bin/{tool}"'
    assert data.count(original) == 1
    data = data.replace(original, repr(str(wrapper)))
assert data.count('"/etc/pacman.d/erm-holds.conf"') == 1
data = data.replace('"/etc/pacman.d/erm-holds.conf"', repr(str(root / "holds.conf")))
(root / "damage_pkg/priv/erm-pkg").write_text(data)
FIXTURE
repo_desc() {
    name_ver=$1
    mkdir "$tmp/repo/$name_ver"
    cat > "$tmp/repo/$name_ver/desc"
    printf '%%FILENAME%%\n%s-x86_64.pkg.tar.zst\n\n%%CSIZE%%\n1024\n\n' "$name_ver" >> "$tmp/repo/$name_ver/desc"
}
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
    sed "s/^1-1$/$ver/" "$dir/desc" | repo_desc "$name-$ver"
done
printf '%%NAME%%\nextrafoo\n\n%%VERSION%%\n3-1\n\n%%ARCH%%\nx86_64\n\n' | repo_desc extrafoo-3-1
tar czf "$tmp/db/sync/core.db" -C "$tmp/repo" baseunit-2-1 demo-1-1 extrafoo-3-1
repo_desc baseunit-1-1 < "$tmp/db/local/baseunit-1-1/desc"
tar czf "$tmp/current.db" -C "$tmp/repo" baseunit-1-1 demo-1-1 extrafoo-3-1
# A pacman-only IgnorePkg rule must not block an otherwise safe removal.
# The read-only diagnostic includes blockers from stdout as well as stderr.
helper="$tmp/damage_pkg/priv/erm-pkg"
cp "$tmp/pacman.conf" "$tmp/plain.conf"
sed '/^\[options\]$/a IgnorePkg = demo' "$tmp/plain.conf" > "$tmp/pacman.conf"
python3 -I "$helper" diagnose remove demo > "$tmp/ok"
grep -q '"name": "demo"' "$tmp/ok"
if grep -q 'ticket' "$tmp/ok"; then exit 1; fi
# HoldPkg is independent of IgnorePkg. Check exact and wildcard rules,
# including a protected package with a real dependency blocker.
for rule in demo 'dem*'; do
    sed "/^\[options\]$/a HoldPkg = pacman glibc bitcoin-daemon $rule baseunit" \
        "$tmp/plain.conf" > "$tmp/pacman.conf"
    sed -i '/^\[options\]$/a IgnorePkg = demo' "$tmp/pacman.conf"
    python3 -I "$helper" diagnose remove demo > "$tmp/protected"
    grep -q 'HoldPkg protects demo' "$tmp/protected"
    grep -q '"version": "1-1"' "$tmp/protected"
done
if python3 -I "$helper" diagnose remove baseunit > "$tmp/fail" 2>&1; then exit 1; fi
grep -q 'pacman -Rp exit=1' "$tmp/fail"
grep -q 'required by demo' "$tmp/fail"
mv "$tmp/plain.conf" "$tmp/pacman.conf"
ebin="$tmp/damage_pkg/ebin"
cp apps/damage_pkg/src/damage_pkg.app.src "$ebin/damage_pkg.app"
erlc -Werror +debug_info -I apps/damage/include -o "$ebin" \
    -DPACMAN='"'"$tmp"'/pacman"' -DERM_HOLDS='"'"$tmp"'/holds.conf"' \
    apps/damage_pkg/src/*.erl apps/ecai/src/ecai_relation.erl apps/ecai/src/ecai_pkg_index.erl \
    apps/damage/src/steps_utils.erl apps/damage/src/steps_damage_pkg.erl \
    apps/damage_pkg/test/damage_pkg_tests.erl
erl -noshell -pa "$ebin" -eval '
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
    {ok, #{results := [#{repo := <<"core">>, name := <<"extrafoo">>, version := <<"3-1">>}],
           truncated := false}} = damage_pkg_view:search(Id, <<"EXtra">>),
    {error, invalid_request} = damage_pkg_view:search(Id, <<".*">>),
    {error, snapshot_changed} = damage_pkg_view:search(<<"old">>, <<"demo">>),
    {error, snapshot_changed} = damage_pkg_view:plan(<<"old">>, install, <<"extrafoo">>),
    {error, invalid_request} = damage_pkg_view:plan(Id, install, <<"--config">>),
    {error, invalid_request} = damage_pkg_view:plan(Id, exec, <<"demo">>),
    {error, invalid_request} = damage_pkg_view:plan(Id, upgrade, <<"demo">>),
    {error, not_available} = damage_pkg_view:plan(Id, install, <<"unknown">>),
    {error, already_installed} = damage_pkg_view:plan(Id, install, <<"demo">>),
    {error, not_installed} = damage_pkg_view:plan(Id, hold, <<"extrafoo">>),
    {ok, #{action := install, candidate := <<"3-1">>, snapshot := Id, ticket := Ticket,
           targets := [#{name := <<"extrafoo">>, version := <<"3-1">>}]}} =
        damage_pkg_view:plan(Id, install, <<"extrafoo">>),
    true = byte_size(Ticket) >= 32,
    {ok, #{targets := [#{name := <<"demo">>}]}} = damage_pkg_view:plan(Id, reinstall, <<"demo">>),
    {error, version_changed} = damage_pkg_view:plan(Id, reinstall, <<"baseunit">>),
    {ok, #{targets := [#{name := <<"demo">>}]}} = damage_pkg_view:plan(Id, remove, <<"demo">>),
    {error, plan_failed} = damage_pkg_view:plan(Id, remove, <<"baseunit">>),
    {ok, #{targets := [#{name := <<"baseunit">>, version := <<"2-1">>}]}} =
        damage_pkg_view:plan(Id, upgrade, <<>>),
    {ok, #{held := false}} = damage_pkg_view:plan(Id, hold, <<"baseunit">>),
    {error, not_held} = damage_pkg_view:plan(Id, unhold, <<"baseunit">>),
    Holds = os:getenv("PKG_FIXTURE") ++ "/holds.conf",
    {ok, <<"# Managed by ERM\n">>} = file:read_file(Holds),
    ok = file:write_file(Holds, <<"# Managed by ERM\nIgnorePkg = baseunit\n">>),
    {error, inventory_changed} = damage_pkg_view:plan(Id, upgrade, <<>>),
    {ok, #{snapshot := HeldId, managed_holds := [<<"baseunit">>],
           packages := [#{name := <<"baseunit">>, held := true, excluded := true}, _]}} =
        damage_pkg_view:sync(),
    true = HeldId =/= Id,
    {error, held_package} = damage_pkg_view:plan(HeldId, remove, <<"baseunit">>),
    {ok, #{targets := []}} = damage_pkg_view:plan(HeldId, upgrade, <<>>),
    {ok, #{held := true}} = damage_pkg_view:plan(HeldId, unhold, <<"baseunit">>),
    ok = file:write_file(Holds, <<"# Managed by ERM\n">>),
    {ok, #{snapshot := Id, managed_holds := []}} = damage_pkg_view:sync(),
    io:format("Arch package action previews passed~n"),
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
