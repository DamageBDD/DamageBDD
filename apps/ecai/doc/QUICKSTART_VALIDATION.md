# Quickstart validation

The updated component suite passes **167 EUnit tests in 25 modules** under
Erlang/OTP 25, ERTS 13.2.2.5. All 34 selected project source modules compile with
`-Werror` both with and without `TEST`. Actual JSX and Meck dependencies are used.
This is not a full OTP 28 DamageBDD umbrella build.

The run includes the prior 145 tests described in `AUTONOMY_VALIDATION.md` and
22 new tests:

| Area | Tests | Evidence |
| --- | ---: | --- |
| Private startup configuration | 3 | Allowlisted inert configuration, private file permissions, save/load, malformed input rejected before partial application |
| Configuration generation | 8 | Actual local Git discovery/clone, selected Erlang runtime probe, consistent keys/configs/units, unchanged developer checkout, changed inputs rejected, real accepted grant revision, recovery-to-full upgrade, repeated full preparation before/after activation |
| Recovery quickstart | 6 | Enabled-provider discovery, explicit retry-cost approval, supervised persistent startup, restart and revision reuse, identity/path conflicts and corrupt journal key rejected before mutation, recovery cannot approve build/deploy scope |
| Supervision and recovery-only operation | 5 | Idempotent child startup, missing child restart, existing work preserved, unrelated registered processes rejected, recovery-only controller does not require the review queue |
| **New tests** | **22** | |

The recovery-to-full integration uses the real policy, journal, controller and
review queue. It verifies the same keys, state directory and authority processes,
an upgrade to revision 2, persisted startup settings, paused deployment, and
authorization output tied to that revision. Repeating enable preserves the
revision and audit history. Repeating full preparation reuses its original
resolved defaults even after the live repository switches to the managed clone.
Explicit changed inputs are still rejected.

Fixtures replace Ollama discovery, runtime-repository persistence and the external
revocation transport in that integration. Generator tests use real local Git
commands and an actual Erlang probe; their `rebar3` is a fixture version command.
No test performs a real full release build, privileged host installation or live
provider request. The native ERM Resume action is routed through setup's host
checks, but the native window itself was not launched here.

The patch checks apply the incremental update to the exact prior owner-autonomy
tree and the complete patch to the original supplied source tree, then compare
every changed source byte. Application metadata consult and `git diff --check`
are also checked. Deployment still needs the target's pinned OTP 28 build/tests,
actual service permissions, dependency cache, signed initial baseline and live
health endpoint. No systemd unit was installed and no production Git push, IPFS
publication, NFT transaction or Damage restart was performed in this workspace.
