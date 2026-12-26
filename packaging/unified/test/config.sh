#!/bin/sh
# Evaluate the actual adapters inside Rebar, without fetching dependencies,
# compiling native code, running project hooks or touching the project build.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd -P)
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
cd "$stage"
u=apps/erm/packaging/userspace
mkdir -p apps/erm_user "$u" home
cp "$root/rebar.config" .
cp "$root/$u/build.config.script" "$u/"
cp "$root/packaging/unified/build.config.script" .
cat >verify.config.script <<'ERLANG'
Parent = rebar_config:consult_file("rebar.config"),
Build = rebar_config:consult_file("build.config.script"),
[{release, {damage, _}, Machine, MOpts},
 {release, {erm_user, _}, User, UOpts}] = proplists:get_value(relx, Build),
true = lists:member(damage, Machine) andalso lists:member(ecai, Machine),
false = proplists:is_defined(erm_user, Machine),
true = lists:member(erm_user, User),
false = proplists:is_defined(damage, User) orelse proplists:is_defined(ecai, User),
true = lists:all(fun(App) -> lists:member({App, load}, User) end,
                 [erm, yamerl, nostrlib, damage_pkg, erm_pkg_graph]),
true = lists:member({erm, load}, Machine),
"config/sys.config.sample" = proplists:get_value(sys_config, MOpts),
["packaging/unified/damage.vm.args"] = proplists:get_all_values(vm_args, MOpts),
"config/erm-user.sys.config" = proplists:get_value(sys_config, UOpts),
"config/erm-user.vm.args" = proplists:get_value(vm_args, UOpts),
true = proplists:get_value(extended_start_script, MOpts),
lists:foreach(fun(Opts) ->
    true = proplists:get_value(include_erts, Opts),
    [_] = proplists:get_all_values(sys_config, Opts),
    [_] = proplists:get_all_values(overlay, Opts)
end, [MOpts, UOpts]),
StripVM = fun(L) -> proplists:delete(vm_args_src, proplists:delete(vm_args, L)) end,
Original = lists:keydelete(release, 1, proplists:get_value(relx, Parent)),
true = StripVM(MOpts) =:= StripVM(Original),
true = lists:member({mkdir, "share/erm-user"}, proplists:get_value(overlay, UOpts)),
false = lists:member({mkdir, "share/damage"}, proplists:get_value(overlay, UOpts)),
true = lists:all(fun(K) -> proplists:get_value(K, Parent) =:= proplists:get_value(K, Build) end,
                 [deps, pre_hooks, post_hooks, provider_hooks, port_specs]),
ok = file:write_file("validated", <<"ok">>),
[].
ERLANG
export HOME="$PWD/home" REBAR_CONFIG="$PWD/verify.config.script"
export ERM_USERSPACE_BUILD=1 ERM_USERSPACE_RELEASE=erm_user
sh "$root/$u/rebar3.sh" compile
test -f validated
echo 'Verified system and userspace release configuration.'
