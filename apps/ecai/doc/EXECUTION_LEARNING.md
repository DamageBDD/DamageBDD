# Advisory execution learning for code repair

This change integrates the persistent Track 34 state machine into ECAI. It adds a trusted local API for tests with stateful traces and an automatic feedback path from saved verifier outcomes. These channels stay separate. A compiler diagnostic cannot substitute for an observed state transition.

## Enable on one node

Set `{code_experience_enabled, true}` in the existing `ecai` application settings and restart the code-security service as part of a normal deployment. The default is off. Keep `code_security_enabled`, `code_learning_enabled` and full verification enabled. Check `ecai_codebase_learning:execution_status().` The owner opens its checkpoint lazily on first use. To disable, remove the opt-in setting and restart. Existing evidence remains on disk.

The configured repository must be a clean, non-detached local `main` checkout at the exact commit being studied. Run the verification work elsewhere. This restriction also applies if other code learning settings allow more branches or local changes. The learner uses Git objects from the configured tree and checks the head again before committing. It does not fetch or advance Git.

## What the patch worker does automatically

After its existing repair-store write succeeds, the worker submits a reduced observation from that attempt. Only a matching single candidate, base, source digest, patch digest, attempt state and verifier report qualify. Queued, proposed, stale, unverified and stacked patches supply no feedback. Baseline warnings, validation without EUnit, EUnit validation and each class of failure are counted separately. Repeating the same base, target, candidate and outcome within the retained window contributes once.

The compact repair context may contain `execution_advice` with bounded outcome counts and aggregate trace statistics for this exact application, module, base and source. The node's configured inference provider can see these counts when handling a repair. This feature sends no raw trace, patch bytes or verifier text in that hint. The existing source, finding, diagnostics and provider policy remain unchanged. Busy nodes, missing evidence or a lookup timeout omit the hint. No change to patch validation, role policy, human review, publication or deployment is authorized by these counts.

Inspect a pin with `ecai_code_repair:execution_advice(App, Module, Commit, SourceSha).` An undefined response means no current hint. Counts describe prior attempts. They do not establish that a new patch is correct.

## Connecting an existing CI trace producer

Use the same Erlang process for the whole session. Each test supplies an ID, its reference endpoint and a planned word of integer inputs. A trace row is `[Input, ActionBinary, Effects, Endpoint]`. Intermediate endpoints are -1 and the final endpoint is a nonnegative integer. Effects include the Track 34 write, raise and catch events. Keep IDs and action names opaque and free of credentials. The adapter must provide a stable SHA-256 profile covering all build options, loaded code, dependencies outside Git, reference semantics and tracer configuration. List every relevant tracked dependency, including test and helper files. The target module's source is included automatically. Commit and source SHA values are full lowercase hex binaries.

The following example shows one eligible test. Replace its trace with the actual completed observation on your runner. The repository, module, commit, adapter digest and paths must describe that execution.

```erlang
Spec = #{application => erm, module => erm_tmux,
         base_commit => Commit, source_sha256 => SourceSha,
         protocol => <<"workspace-v1">>, profile_sha256 => ProfileSha,
         dependencies => [TestPath, HelperPath],
         request => #{id => <<"run-1">>, traces => CalibrationTraces,
                      tests => [[<<"case-01">>, 0, [3,1]]]},
         profiles => [[<<"case-01">>, <<"workspace-retry-01">>]],
         bins => []}.
{ok, #{session := Ref}} = ecai_codebase_learning:execution_open(Spec).
{ok, #{id := Test, receipt := Receipt}, _Phases} =
    ecai_codebase_learning:execution_next(Ref, [<<"case-01">>]).
%% Execute Test with the ordinary runner. Always preserve the runner's verdict.
{ok, _Digest} = ecai_codebase_learning:execution_observe(Ref, Receipt, ActualTrace).
done = ecai_codebase_learning:execution_next(Ref, []).
{ok, Summary} = ecai_codebase_learning:execution_finish(Ref).
```

Supply tests sorted by unique ID, one distinct profile per test. The request has exactly three fields. Use only prior calibration traces. For multiple tests, repeat next and observe, giving the current eligible IDs. Receipts bind the pending choice to its eligible set. Predictions use the nine-point wrong-endpoint penalty. Empty initial bins mean conservative abstention. The diagnostic raw endpoint is never an authorization or an instruction to skip work.

On any failure run the remaining tests normally. Call `ecai_codebase_learning:execution_abort(Ref)` when abandoning an open batch. An incomplete batch cannot publish. Caller exit or 15 minutes of inactivity cancels unfinished work. A changed source or dependency invalidates the affected protocol on its next open. A matching protocol reuses prior observations across commits. The host is responsible for declaring indirect dependencies and supplying genuine observations. The bridge does not instrument arbitrary EUnit programs automatically.

## Bounds and recovery

One local writer and one open run per node. The owner stores up to 64 protocol entries, 128 total traces per entry including calibration, 64 steps per trace, and 256 prefix states per machine. Previously observed prefixes overlapping a proposed holdout, conflicting traces and over-capacity batches are rejected. Exclude repeats from the holdout and still execute them under full CI. Deliberately rotate calibration when changing an adapter or study population.

The local state root contains `dets/code-experience-v1.db`, a private plaintext, checksummed checkpoint. Only complete jobs publish it. It is not signed or hardened against physical power loss. Protect it like the learning store. The DETS checkpoint keeps up to 128 latest target summaries and 128 unique verifier observations. A model save can succeed before its aggregate is published. A summary marked unavailable must not trigger replay of the committed batch. A damaged model file requires operator inspection. Stop the service before restoring a known-good checkpoint.

No CI scheduler, merge policy, approval state or remote is changed. Keep the feature advisory. Fresh CI regressions and a wall-clock advantage over full execution remain unproven.
