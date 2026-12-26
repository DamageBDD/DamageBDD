#!/usr/bin/env bash
# Real offline Rebar/relx smoke test. Tiny applications substitute for network
# dependencies. Both adapters, ERM's app resource script and ERTS are real.
set -euo pipefail
top=$(cd "$(dirname "$0")/../../.." && pwd -P)
rebar=$(command -v "${REBAR3:-${ERM_BUILD_REBAR3:-rebar3}}") || { echo 'rebar3 required' >&2; exit 77; }
rebar=$(realpath -s "$rebar")
tmp=$(realpath "$(mktemp -d)")
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
export HOME="$tmp/home" REBAR_CACHE_DIR="$tmp/cache" REBAR_OFFLINE=1
export ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1'
unset ERL_LIBS ERL_AFLAGS ERL_ZFLAGS REBAR_BASE_DIR REBAR_PROFILE
mkdir -p "$HOME" apps/erm/src packaging/unified
pkg=apps/erm/packaging/userspace
mkdir -p "$pkg"
cp "$top/$pkg/build.config.script" "$top/$pkg/erm-user" "$pkg/"
cp "$top/apps/erm/src/erm.app.src.script" apps/erm/src/
cp "$top/packaging/unified/damage.vm.args" packaging/unified/
app() {
    local name=$1 path=${2:-apps/$1} deps=${3:-}
    mkdir -p "$path/src"
    cat > "$path/src/$name.app.src" <<EOF
{application,$name,[{description,"fixture"},{vsn,"1.0.0"},{registered,[]},
                    {applications,[kernel,stdlib$deps]},{modules,[]}]}.
EOF
}
app damage
app ecai apps/ecai ,damage
app erm apps/erm ,damage
app erm_user
app damage_pkg
app erm_pkg_graph "$pkg/erm_pkg_graph"
app nostrlib "$pkg/nostrlib"
cat > apps/ecai/src/ecai_locate.erl <<'EOF'
-module(ecai_locate).
-export([owner/0]).
owner() -> application:get_application(?MODULE).
EOF
cp "$top/$pkg/erm_pkg_graph/src/ecai_locate.erl" "$pkg/erm_pkg_graph/src/"
cat > "$pkg/nostrlib/src/nostrlib_schnorr.erl" <<'EOF'
-module(nostrlib_schnorr).
-export([verify/3]).
verify(_,_,_) -> error(test_fixture).
EOF
echo '[{damage,[{role,node}]}].' > node.config
echo '[{erm_user,[{role,desktop}]}].' > desktop.config
cp "$top/config/erm-user.vm.args" desktop.args
cat > rebar.config <<'EOF'
{project_app_dirs,["apps/*"]}.
{pre_hooks,[{compile,"echo pass >> compile-count"}]}.
{relx,[{release,{damage,"1.0.0"},[kernel,stdlib,sasl,damage,{erm,load},ecai]},
       {mode,prod},{dev_mode,false},{include_erts,true},{extended_start_script,true},
       {sys_config,"node.config"},
       {overlay,[{copy,"node.config","node-only.config"}]}]}.
{profiles,[{prod,[{erl_opts,[debug_info]}]},{erm_user,[
    {relx,[{release,{erm_user,"1.0.0"},[kernel,stdlib,sasl,{erm,load},erm_user],
            [{dev_mode,false},{include_erts,true},{sys_config,"desktop.config"},
             {vm_args,"desktop.args"},
             {overlay,[{copy,"apps/erm/packaging/userspace/erm-user","bin/erm-user"}]}]}]}]
}]}.
EOF
ERM_USERSPACE_BUILD=1 ERM_USERSPACE_RELEASE=erm_user \
    REBAR_CONFIG="$top/packaging/unified/build.config.script" \
    "$rebar" as prod release --all --output-dir "$tmp/out"
node="$tmp/out/damage"
desktop="$tmp/out/erm_user"
[[ $(cat compile-count) == pass ]]
[[ -f "$node/node-only.config" && ! -e "$desktop/node-only.config" ]]
[[ -x "$desktop/bin/erm-user" && ! -e "$node/bin/erm-user" ]]
cmp packaging/unified/damage.vm.args "$node/releases/1.0.0/vm.args"
cmp desktop.args "$desktop/releases/1.0.0/vm.args"
escript "$top/$pkg/verify-release.escript" "$desktop"
verify() { escript "$top/packaging/unified/verify.escript" "$node" "$desktop"; }
verify

# Run both embedded boot files without distribution, an init system or a GUI.
boot() (
    export ROOTDIR=$1 EMU=beam PROGNAME=erl
    read -r erts version < "$1/releases/start_erl.data" || :
    export BINDIR="$1/erts-$erts/bin"
    local rel="$1/releases/$version"
    timeout 30s "$BINDIR/erlexec" -noshell -noinput -start_epmd false -mode embedded \
        -boot "$rel/start" -config "$rel/sys.config" \
        -boot_var ERTS_LIB_DIR "$1/lib" -boot_var SYSTEM_LIB_DIR "$1/lib" \
        -eval '
          Apps = [App || {App,_,_} <- application:which_applications()],
          Running = fun(A) -> lists:member(A, Apps) end,
          false = Running(erm),
          case init:get_plain_arguments() of
            ["node"] ->
              {ok,node} = application:get_env(damage,role),
              {ok,ecai} = ecai_locate:owner(),
              true = Running(damage), true = Running(ecai), false = Running(erm_user);
            ["desktop"] ->
              {ok,desktop} = application:get_env(erm_user,role),
              {ok,erm_pkg_graph} = ecai_locate:owner(),
              true = Running(erm_user), false = Running(damage), false = Running(ecai)
          end, halt().' -extra "$2"
)
boot "$node" node
boot "$desktop" desktop

# The text start.script still looks correct. ERTS would run the wrong boot.
cp "$node/releases/1.0.0/start.boot" "$desktop/releases/1.0.0/start.boot"
if verify >/dev/null 2>&1; then
    echo 'Accepted a swapped desktop boot' >&2
    exit 1
fi
echo 'Both boots, isolated configurations and swapped-boot rejection passed.'
