#!/bin/sh
set -eu
SHA=$(git rev-parse HEAD 2>/dev/null || echo unknown)
SHORT=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
# Rebar passes the active profile directory to compile hooks. Combined
# profiles use '+' (e.g. linux+prod). Never infer prod from a tag or parent.
BUILD_ENV=${DAMAGE_BUILD_ENV:-dev}
if [ -n "${REBAR_BUILD_DIR:-}" ]; then
    dir=${REBAR_BUILD_DIR%/}
    case "+${dir##*/}+" in
        *+test+*|*+dev+*) BUILD_ENV=dev ;;
        *+prod+*) BUILD_ENV=prod ;;
        *) if [ "$BUILD_ENV" = prod ]; then BUILD_ENV=dev; fi ;;
    esac
fi

rm apps/damage/src/damage_build_info.erl -f
cat > apps/damage/src/damage_build_info.erl <<EOF
%%%-------------------------------------------------------------------
%%% AUTO-GENERATED — DO NOT EDIT
%%%-------------------------------------------------------------------
-module(damage_build_info).
-export([
    git_sha/0,
    git_sha_short/0,
    build_time/0,
    build_env/0
]).
git_sha() -> <<"$SHA">>.
git_sha_short() -> <<"$SHORT">>.
build_time() -> <<"$TS">>.
build_env() -> <<"$BUILD_ENV">>.
EOF
