#!/bin/sh
# Run Rebar with a complete, explicitly matched development OTP. This wrapper
# is also usable from the repository root for normal commands such as shell.
set -eu

# Resolve Rebar before changing PATH. ERM_BUILD_REBAR3 names the actual escript,
# not a shell wrapper that can select a different runtime behind our back.
erm_rebar_requested=${ERM_BUILD_REBAR3:-rebar3}
case "$erm_rebar_requested" in
    */*) erm_rebar=$erm_rebar_requested ;;
    *) erm_rebar=$(command -v "$erm_rebar_requested" 2>/dev/null) || {
        echo 'Rebar was not found; set ERM_BUILD_REBAR3 to its escript file.' >&2
        exit 69
    } ;;
esac
# Preserve the file's basename, including when it is a symlink to a versioned
# archive: escript uses that name to choose the archive's default main module.
erm_rebar_dir=$(CDPATH= cd -- "$(dirname -- "$erm_rebar")" && pwd -P) || exit 69
erm_rebar="$erm_rebar_dir/$(basename -- "$erm_rebar")"
[ -f "$erm_rebar" ] && [ -r "$erm_rebar" ] || {
    printf 'Rebar escript is not readable: %s\n' "$erm_rebar" >&2
    exit 69
}
erm_header=
IFS= read -r erm_header < "$erm_rebar" || true
case "$erm_header" in
    '#!'*escript*) ;;
    '#!'*)
        printf 'Rebar resolves to an interpreter wrapper: %s\n' "$erm_rebar" >&2
        echo 'Set ERM_BUILD_REBAR3 to the actual Rebar escript (on Arch: /usr/bin/rebar3).' >&2
        exit 69 ;;
esac

# Scope cleanup to this build process. A release's bootstrap arguments and
# code paths are not suitable defaults for a development VM. Explicit build
# tuning can be supplied through ERM_BUILD_ERL_FLAGS / ERM_BUILD_ERL_LIBS.
# Keep HOME, proxies, credentials, compiler options and Rebar config intact.
unset ROOTDIR BINDIR EMU PROGNAME ERL_ROOTDIR ESCRIPT_EMULATOR ERLC_EMULATOR
unset ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_LIBS
# erlexec also accepts version-specific flags, for example ERL_OTP29_FLAGS.
# Enumerate names only; do not print the environment or evaluate its values.
erm_version_flags=$(env | sed -n 's/^\(ERL_OTP[0-9][0-9]*_FLAGS\)=.*/\1/p')
for erm_flag in $erm_version_flags; do unset "$erm_flag"; done

erm_otp_root=
erm_probe_otp() {
    [ -x "$1" ] || return 1
    # Use small probe-only scheduler limits. The actual build retains normal
    # defaults unless ERM_BUILD_ERL_FLAGS explicitly selects different limits.
    # Like escript, do not evaluate a user's .erlang during selection.
    erm_candidate_root=$(ERL_FLAGS='+S 1:1 +A 1' "$1" -boot no_dot_erlang -noshell -noinput -eval '
        case {application:load(compiler), code:ensure_loaded(compile)} of
            {ok, {module, compile}} ->
                case erlang:function_exported(compile, noenv_forms, 2) of
                    true -> io:format("~ts", [code:root_dir()]), halt(0);
                    false -> halt(69)
                end;
            _ -> halt(69)
        end.' 2>/dev/null) || return 1
    case "$erm_candidate_root" in /*) ;; *) return 1 ;; esac
    [ -x "$erm_candidate_root/bin/erl" ] &&
    [ -x "$erm_candidate_root/bin/escript" ] &&
    [ -x "$erm_candidate_root/bin/erlc" ] || return 1
    erm_otp_root=$(readlink -f -- "$erm_candidate_root") || return 1
}

if [ -n "${ERM_BUILD_OTP_ROOT:-}" ]; then
    case "$ERM_BUILD_OTP_ROOT" in
        /*) ;;
        *) echo 'ERM_BUILD_OTP_ROOT must be an absolute OTP installation directory.' >&2; exit 64 ;;
    esac
    erm_requested_root=$(readlink -f -- "$ERM_BUILD_OTP_ROOT") || exit 69
    if ! erm_probe_otp "$erm_requested_root/bin/erl" ||
       [ "$erm_otp_root" != "$erm_requested_root" ]; then
        printf 'ERM_BUILD_OTP_ROOT is not a complete development OTP: %s\n' "$ERM_BUILD_OTP_ROOT" >&2
        echo 'It must contain matching bin/erl, bin/escript, bin/erlc and the compiler application.' >&2
        exit 69
    fi
else
    # Respect PATH order, including a working version-manager shim. Skip an
    # incomplete bundled runtime and continue looking for a development OTP.
    erm_path_rest=${PATH:-/usr/local/bin:/usr/bin:/bin}
    while :; do
        case "$erm_path_rest" in
            *:*) erm_path_dir=${erm_path_rest%%:*}; erm_path_rest=${erm_path_rest#*:}; erm_more=yes ;;
            *) erm_path_dir=$erm_path_rest; erm_more=no ;;
        esac
        [ -n "$erm_path_dir" ] || erm_path_dir=.
        if erm_probe_otp "$erm_path_dir/erl"; then break; fi
        [ "$erm_more" = yes ] || break
    done
    if [ -z "$erm_otp_root" ]; then
        for erm_system_root in /usr/lib/erlang /usr/local/lib/erlang; do
            if erm_probe_otp "$erm_system_root/bin/erl"; then break; fi
        done
    fi
    [ -n "$erm_otp_root" ] || {
        echo 'No complete Erlang development OTP was found.' >&2
        echo 'Set ERM_BUILD_OTP_ROOT to its installation directory (on Arch: /usr/lib/erlang).' >&2
        exit 69
    }
fi

# Explicitly select the emulator as well as the escript executable. Merely
# selecting escript on PATH does not establish which Erlang VM it will start.
ESCRIPT_EMULATOR="$erm_otp_root/bin/erl"
ERLC_EMULATOR=$ESCRIPT_EMULATOR
PATH="$erm_otp_root/bin:${PATH:-/usr/local/bin:/usr/bin:/bin}"
export ESCRIPT_EMULATOR ERLC_EMULATOR PATH
if [ "${ERM_BUILD_ERL_FLAGS+x}" = x ]; then
    ERL_FLAGS=$ERM_BUILD_ERL_FLAGS
    export ERL_FLAGS
fi
if [ "${ERM_BUILD_ERL_LIBS+x}" = x ]; then
    ERL_LIBS=$ERM_BUILD_ERL_LIBS
    export ERL_LIBS
fi
printf 'ERM build launcher: OTP root %s; Rebar %s\n' "$erm_otp_root" "$erm_rebar" >&2
exec "$erm_otp_root/bin/escript" "$erm_rebar" "$@"
