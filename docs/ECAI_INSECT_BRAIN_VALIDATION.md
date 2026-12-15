# Insect Lab validation

Date: 9 December 2026.

Integration baseline: DamageBDD commit
`cfdb61e2d6fd971fabfd7d0da5a5d9df685229a2`.

## Executed checks

| Check | Result and scope |
| --- | --- |
| Model tests | 8 passed: subgroup order/inverses, input-driven behavior, scenario bounds, independent replay, tampering, terminal inputs, bounded history, and invalid inputs. |
| Production data-loader tests | 5 passed: pinned-file integrity, corruption/path rejection, invalid references/coordinates, bounded chunked downloads, and same-origin-only data loading. |
| Dataset verification | SHA-256, byte length, immutable object names, annotation mapping, graph and morphology invariants passed. |
| Failed refresh preservation | Bad mapping and an injected manifest-publication failure left the previous manifest and its payload usable. |
| Integrated browser suite | Passed in real Chromium with WebGL 2, using software graphics in this environment. Actual dashboard templates and assets are served by the fixture; unrelated account APIs are mocked. |
| Browser interactions | Autoload, playback, reset, all scenarios, odor/heading/landmark controls, layers, neuron selection, quality, export, replay, and altered-evidence rejection passed. |
| Lifecycle and recovery | Hidden-panel pause/resume, no redundant data reload, corrupt-data retry, and failed-module retry passed. |
| Mobile and accessibility preferences | 390 × 844 viewport had no horizontal overflow; reduced motion starts paused. Keyboard camera controls and labeled controls are present. This was not a full accessibility audit. |
| Graphics fallback | With WebGL disabled, the Canvas 2D projection, controller, and replay remain functional; unsupported layers and controls are disabled. |
| Single-file preview | Loaded directly from a local HTML file, initialized WebGL 2, ran and verified replay, and made zero external requests with zero JavaScript page errors. |
| Source checks | JavaScript syntax checks, Python compilation, and `git diff --check` passed. |

## What these checks establish

The browser demo initializes, renders real sampled anatomy, responds to inputs,
records bounded traces, and verifies its declared model and finite-field
heading transitions. Dataset integrity and safe publication are checked.
The source snapshots and dataset license/attribution are retained alongside
the shipped files.

## Limits

This does not establish biological fidelity, neuron-level dynamics, consciousness,
or a performance advantage over ordinary modular heading arithmetic. Activity
and behavior are illustrative. No native ECAI retrieval or distributed
DamageBDD job is executed. A SHA-256 digest is not an operator signature.

The integration was not deployed to the user's live ECAI node. No live account,
production API, Erlang server, hardware-GPU benchmark, or cross-browser engine
comparison was exercised. The modified production paths are static browser
assets and a Mustache template; no Erlang modules were changed.

## Reproduce

```sh
node --test apps/ecai/test/insect_brain/model.test.mjs apps/ecai/test/insect_brain/data.test.mjs
python3 apps/ecai/scripts/fetch_insect_brain_data.py --verify-only
CHROMIUM=/path/to/chromium python3 apps/ecai/test/insect_brain/test_browser.py
```

The Python browser suite requires Playwright. Its screenshots are optional
temporary test outputs, configured by `ECAI_SCREENSHOTS`.
