#!/usr/bin/env bash
# Build the committed source in an isolated clone. Never tag or push the caller's checkout.
set -euo pipefail
umask 077
repo=$(git rev-parse --show-toplevel)
cd "$repo"
sha=$(git rev-parse --verify HEAD)
if ! git diff --quiet || ! git diff --cached --quiet; then
    echo 'Tracked changes are pending. Check the intended commit before building.' >&2
    exit 1
fi
temp=$(mktemp -d "${TMPDIR:-/tmp}/lodgeit-179.XXXXXXXX")
printf 'Private build and test logs in %s\n' "$temp"
git clone --quiet --no-local --no-tags --single-branch "$repo" "$temp/src"
cd "$temp/src"
test "$(git rev-parse HEAD)" = "$sha"
unset REBAR_BASE_DIR REBAR_PROFILE REBAR_BUILD_DIR DAMAGE_BUILD_ENV
git -c user.name=Build -c user.email=build@localhost -c tag.gpgSign=false \
    tag -a v1.7.9 -m 'Private build check' "$sha"
python3 bin/test-build-info.py
python3 bin/test-release-version-guards.py
suites=(damage_metrics_tests damage_lodgeit_http_tests damage_l402_challenge_tests
        damage_l402_execution_quote_tests damage_nwc_registry_safety_tests
        damage_nwc_payment_policy_tests damage_nwc_l402_new_tests damage_reports_cid_tests
        damage_nwc_request_event_tests damage_nwc_readonly_tests)
modules=$(IFS=,; echo "${suites[*]}")
rebar3 eunit --verbose --module="$modules" 2>&1 | tee "$temp/eunit.log"
for suite in "${suites[@]}"; do
    grep -Fq "$suite" "$temp/eunit.log" || { echo "Missing suite $suite" >&2; exit 1; }
done
rebar3 as prod release 2>&1 | tee "$temp/build.log"
rel=_build/prod/rel/damage
ebin="$rel/lib/damage-1.7.9/ebin"
erl +S 2 -noshell -noinput -eval '
    [Sha, Rel, Ebin] = init:get_plain_arguments(),
    {ok,[{release,{Name,"1.7.9"},_,Apps}]} = file:consult(Rel),
    true = lists:member(Name, [damage,"damage"]),
    "1.7.9" = element(2, lists:keyfind(damage,1,Apps)),
    {ok,[{application,damage,Opts}]} = file:consult(filename:join(Ebin,"damage.app")),
    "1.7.9" = proplists:get_value(vsn,Opts),
    lists:foreach(fun(M) ->
        {module,M} = code:load_abs(filename:absname(filename:join(Ebin,atom_to_list(M))))
    end, [damage_build_info,damage_nwc_request_handler,damage_nwc_listener,damage_nwc_request_event]),
    true = list_to_binary(Sha) =:= damage_build_info:git_sha(),
    <<"prod">> = damage_build_info:build_env(),
    [<<"get_info">>,<<"get_balance">>,<<"lookup_invoice">>,<<"list_transactions">>] =
        damage_nwc_listener:supported_methods(),
    halt(0).' -extra "$sha" "$rel/releases/1.7.9/damage.rel" "$ebin"
test "$(git -C "$repo" rev-parse HEAD)" = "$sha"
printf 'Verified local production release 1.7.9 at %s\nRelease directory %s/%s\n' "$sha" "$PWD" "$rel"
printf 'The original checkout remains untagged by this script. No live service was tested.\n'
