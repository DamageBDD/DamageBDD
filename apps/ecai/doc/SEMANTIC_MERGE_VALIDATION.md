# Validation record

Tests used Python 3.12 and local Erlang/OTP 25 and 27 runtimes on Linux. Run apps/ecai/scripts/test-semantic-merge and apps/ecai/scripts/demo-semantic-merge from the distribution root.

| Check | Observed result |
|---|---|
| Erlang unit tests | 82 passed, compiling with warnings treated as errors |
| Python adapter and workflow tests | 29 passed |
| Restoring selected DamageBDD, ECAI and ERM app archives | 3,357 retained regular files matched original contents and permission bits after exclusions |
| Parsing the three app src directories on OTP 27 | 939 of 1,027 Erlang modules split and rejoined exactly. The other 88 used unsupported conditional or macro patterns |
| Supervisor replay | Separated the Stellar and compute changes between two archived ecai_sup.erl versions. Both integration orders reconstructed the 11,771-byte newer version exactly |
| ERM replay | Independent test edits to layout and display functions in erm_panel_view.erl merged and compiled in both orders |
| Diff export | Applied the exported text patch to a disposable original tree with git apply --check and git apply. Recovered expected supervisor and panel bytes in both orders |
| Dashboard replay | Added two test tabs and a conflicting definition to the archived damage_dashboard.erl. Both accepted revisions compiled. The conflicting wallet key remained pending and all 13,281 expected final bytes matched |
| Stale verification result | Two integration processes competed for one head. The late verifier failed publication. A retry recovered its capsule from the queue after the input file was deleted |
| Behavioural conflict | A synthetic Erlang retry and billing fixture merged structurally. The explicit combined-behaviour check rejected the double charge |

The application replays used reconstructed or synthetic branches. Parsing coverage measures byte-preserving partitioning, not automatic resolution rates. No full umbrella Rebar build, live DamageBDD scenarios, OTP 29 run, payment, publication or deployment was performed.
