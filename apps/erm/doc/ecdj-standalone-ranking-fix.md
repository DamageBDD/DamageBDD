# Standalone ERM DJ ranking correction

The supplied crash is a local dependency failure. `erm_dj` called
`ecai_dj_package:default/0` from its recommendation handler, but that module was
unavailable in the separate ERM user node. Its `code:ensure_loaded/1` failure had
been ignored at startup. The handler then terminated, restarting the catalogue
worker and including the candidate music library in the crash report.

## Changes

- `erm_dj_policy` owns the portable v1 policy schema, validation, canonical
  SHA-256 digest, and JSON import/export within ERM.
- `erm_dj_ranker` supplies the existing deterministic metadata ranking baseline
  within ERM. It requires no ECAI application startup or native ECAI NIF.
- `erm_dj_engine` checks optional module exports and policy compatibility before
  using ECAI. Missing or incompatible modules, thrown exceptions, invalid results,
  and fabricated recording IDs trigger the local baseline in automatic mode.
- Core ranking, policy operations and saved-policy restoration no longer depend
  on ECAI music modules. Missing required ERM modules fail clearly at startup.
- Status exposes the requested and selected ranking backend and fallback reason.
  Recommendation explanations identify the backend used. The existing baseline
  algorithm identifier remains `ecai-music-metadata/v1` for compatibility.
- Session errors no longer tell the user to start the ECAI application for a
  missing pure module. Isolated core/service/matching runners no longer compile
  sibling ECAI sources, so they exercise standalone ERM deployment.

The original v1 policy wire schema and digest are retained. A golden package
produced by the original ECAI implementation is imported and exported byte for
byte before and after service restart. Package integrity still makes no claim
about authorship or music copyright.

## Apply

This patch is based on the uploaded `latest-erm.tar(20261213-063942).gz`:

```
SHA-256 9c22eead6f6186ff47e298347d0a2ba6008881a4ab2ca44959cf80ea83eeabbc
```

From the DamageBDD repository root:

```sh
git apply --check ~/Downloads/erm-dj-standalone-ranking-fix.patch
git apply ~/Downloads/erm-dj-standalone-ranking-fix.patch
rebar3 compile
```

Restart the ERM user application/node through your normal service workflow, or
load the rebuilt modules in the running ERM user node. For the development
checkout path shown in your log:

```erlang
true = code:add_patha("/home/steven/DamageInc/DamageBDD/_build/default/lib/erm/ebin").
[{M, code:load_file(M)} || M <-
    [erm_dj_policy, erm_dj_ranker, erm_dj_engine, erm_dj, erm_dj_session]].
erm_dj:status().
```

Every load should return `{module, Module}`. If running an installed release,
rebuild/install that release and restart it rather than loading development
beams. Retry the music request in the existing DJ window after code is updated.
No library rescan or catalogue deletion is needed to repair this missing-module
failure.

## Backend selection

The `dj` configuration accepts `ranking_backend`:

| Value | Behaviour |
| --- | --- |
| `auto` (default) | Use compatible available ECAI modules, otherwise the local ERM baseline. Backend exceptions/invalid results also use the local baseline. |
| `erm` | Use the ERM baseline directly. |
| `ecai` | Require compatible ECAI modules; return a typed error if unavailable or faulty, keeping the service alive. |

For example, merge this field into the existing `erm.dj` options rather than
replacing unrelated configuration:

```erlang
{dj, #{enabled => false, commercial => false, ranking_backend => auto}}
```

Options are captured when the catalogue process starts. Applying a changed
backend configuration requires restarting that process. In automatic mode,
module availability is checked again on each recommendation, so loading the
missing optional modules later does not require changing the configuration.

With ECAI music modules absent, after a recommendation, status includes:

```erlang
#{ranking_backend => #{requested => auto, backend => erm,
                       reason => {missing_module, ecai_dj_package, nofile}}}
```

The exact reason may differ if an optional module exists but has incompatible
exports, rejects the portable policy, throws, or returns invalid recordings.
The reported status describes the most recent ranking attempt. It does not
start the ECAI application or perform network requests.

## Verification

Verified on local OTP 27 and real JSX 3.1.0. New/changed DJ production modules
compile with warnings treated as errors. The following suites pass:

| Suite | Tests passed |
| --- | ---: |
| Core, local policy and ranker | 35 |
| HTTP protocol boundaries | 11 |
| Catalogue service integration | 4 |
| Standalone dependency regressions | 18 |
| Local matching and scan integration | 18 |
| DJ session lifecycle | 25 |
| Total | 111 |

Run with built umbrella dependencies on the Erlang code path:

```sh
ERL_LIBS=_build/default/lib apps/erm/test/dj_core/run.sh
ERL_LIBS=_build/default/lib apps/erm/test/dj_matching_isolated/run.sh
apps/erm/test/dj_session_isolated/run.sh
```

The standalone regression runner removes optional ECAI beam paths and loads
faulty backend fixtures only in its private test VM. Tests assert the same
catalogue PID survives ranking errors. Original ECAI package compatibility and
hard artist/genre/tempo matching remain covered.

Native GTK/audio hardware and the full umbrella/native build were not exercised
in this environment. Optional backend calls remain synchronous; this correction
handles unavailable and failing modules, and does not add a timeout sandbox for
a plugin that never returns. It does not change scanning budgets, local rating
coverage, copyright handling or playback permissions.
