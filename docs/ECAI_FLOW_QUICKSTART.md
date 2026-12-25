# ECAI Flow v0.1 — sandbox contribution feed

A native Flutter client, a responsive web companion, and additive ECAI/Damage
integration source for a bounded verification workflow.

**This is a sandbox MVP, not a production approval system.** The packaged patches
illustrate fixed evaluator changes. They are not imported pull requests. Practice
reviews cannot merge, deploy, publish, pay, release a shipment or control devices.

## Try the working reference demo

Requires Node.js 20 or newer; no npm packages or installation step.

```sh
cd ecai-flow-v0.1.0
node tools/ecai-flow/serve.mjs
```

Open `http://127.0.0.1:8787/flow` in a browser. The reference service intentionally
binds to loopback. It is not the production ECAI/Damage runtime.

Choose one contribution, inspect Agent Payment Guard, run the fixed checks,
inspect the illustrative patch and limitations, then record a practice review
with an explicit acknowledgement. Open and export the resulting receipt.

Alternatively, propose a Given/When/Then scenario draft or challenge missing
information. Neither action executes submitted text or changes the specification.

## Install into an existing DamageBDD umbrella repository

The bundle's existing-file edits are based on the ECAI source snapshot uploaded
October 27, 2026; the Damage step interface was inspected in the October 14,
2026 snapshot. No November source archive was available for rebasing.

Prefer the guarded installer over copying the three bundled existing files. It
preserves unrelated newer changes, validates every addition, refuses divergent
existing files and ambiguous integration anchors, and defaults to a dry run.

From your existing repository, with the bundle extracted elsewhere:

```sh
BUNDLE="$HOME/Downloads/ecai-flow-v0.1.0"
python3 "$BUNDLE/tools/ecai-flow/install.py" --repo "$PWD" --check
python3 "$BUNDLE/tools/ecai-flow/install.py" --repo "$PWD" --apply

git diff --stat
git diff -- apps/ecai/src/ecai_app.erl apps/ecai/src/ecai_sup.erl \
  apps/ecai/priv/templates/ui/dashboard/ecai_console.mustache
rebar3 compile
rebar3 eunit --module=ecai_flow_tests
```

Restart the ECAI application through your normal release process after successful
compilation/tests. A router reload alone does not add the supervised Flow server.
The dashboard gains an **ECAI Flow · Sandbox** link. The public entry is `/flow`.

An alternative unified patch is provided separately. Use `git apply --check`
before applying it; it is snapshot-based and may not apply to newer dashboard
markup. Do not force a rejected patch.

## Run the native client

Install a Flutter SDK and the toolchain for your target, then:

```sh
cd clients/ecai_flow
python3 tool/bootstrap.py --platforms=android,ios,linux,macos,windows
flutter analyze
flutter test
flutter run -d linux \
  --dart-define=FLOW_API_URL=http://127.0.0.1:8787/ecai/flow/v1
```

Keep the reference server running in another terminal for this local example.
Use `-d macos` or `-d windows` on the corresponding host. For your real ECAI
sandbox service, replace the URL with its HTTPS endpoint.

```sh
flutter run \
  --dart-define=FLOW_API_URL=https://YOUR_HOST/ecai/flow/v1
```

The bootstrap script generates host projects in a temporary directory and copies
only missing host folders; it does not overwrite the supplied Dart code. Native
host projects, app icons, identifiers and signing still need release review.
Native platform folders and a pub lockfile were not generated in this environment.

Android emulator development can use `http://10.0.2.2:8787/ecai/flow/v1` where the
emulator can reach its host's loopback service. Cleartext permission is added only
to the generated Android debug manifest. Release builds reject HTTP endpoints.
Use HTTPS for physical devices and for iOS; do not add a global ATS exception.

## What is included

- Four bounded missions: payment retries, food recall filtering, energy opt-out,
  and sensor-reading freshness, containing 14 fixed examples in total.
- Flow, Missions, Inbox and Impact in both clients. Inbox represents your own
  practice activity, not fabricated maintainer replies.
- Before/after explanations, Given/When/Then summaries, illustrative diffs,
  fixture data, limitations and byte-pinned bundle identifiers.
- Real evaluation of the fixed examples, not canned “passed” labels. Eight
  baseline examples fail and all 14 candidate examples pass for the packaged data.
- Scenario drafts, challenges and deliberate **practice** reviews. Sessions
  offer a budget of 1, 3 or 5 contributions and an explicit stopping point.
- Unsigned receipts with SHA-256 byte-integrity checks, downloadable in the web
  companion and copyable as JSON in the native client.
- ECAI supervision/routing additions and a Damage `step/6` adapter plus `.feature`
  scenarios using the same fixed Erlang evaluator.

The replay button calls a bounded fixture evaluator directly. It does **not**
invoke the Damage Gherkin runner and says so in its evidence. The packaged Damage
feature is the separate runner integration path and has not been executed here.

## Validation status

Executed here: 35 Node reference-service/HTTP/client contract tests; 7 guarded
installer tests; 7 Chromium
local-DOM workflow tests with an explicit loopback API bridge. Those UI tests load
the actual web sources without browser URL navigation, because the environment's
managed Chromium policy blocks navigation. Fetch, WebCrypto and sessionStorage
are bridged/stubbed in that test mode. They do not validate browser networking,
CSP enforcement or real browser storage behavior. The Node tests separately
exercise the HTTP service and real WebCrypto hashing.

**Not executed:** Erlang compilation/EUnit, Damage feature execution, Flutter
analysis/tests/builds, physical-device testing and signed native packaging.
The Erlang and Flutter runtimes were unavailable. Their test source is included,
not represented as passing. No APK, IPA or desktop binary is included.

See `docs/ecai/ECAI_FLOW.md` for the API contract, limits, integration boundaries,
operations and follow-on work. A separate validation report accompanies the bundle.
