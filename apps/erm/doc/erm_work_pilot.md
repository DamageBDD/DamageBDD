# ECAI Workbench prompt queue

Open a trusted checkout and choose **Prompt queue**. The draft uses its own scope, initially `apps/erm`. Set one application, enter one task and choose **Queue prompt**. The editor clears once saved. Select **Refresh plan** to see the proposed actions. A mode change during submission preserves the draft. The panel can accept more prompts while another operation holds the ledger.

## Start in observer mode

New queues start in **observer**. Add tasks from the window or the CLI. These examples assume an updated CLI in a trusted checkout. Run the examples only if the current mode is observer.

```sh
erm work pilot --json | jq '{mode,main,jobs,observed_only}'
```

```sh
FIRST=$(erm work pilot-add 'Document the keyboard shortcuts' --scope apps/erm --request-id shortcuts-1 --json | jq -er .id) &&
erm work pilot-add 'Add a usage example for those shortcuts' --scope apps/erm --after "$FIRST" --request-id shortcuts-2
erm work pilot-detail "$FIRST" --json
```

A job ID belongs to the prompt queue. An item ID belongs to ERM and first appears when a session is created. Use the complete job ID from `pilot --json` with pilot commands. A stable request ID deduplicates repeated submissions across restarts. Reusing that ID for another request is rejected. Identical pending prompts in the same scope with the same dependency share a job. Up to 256 unfinished attached jobs can be stored. The limit is 32,768 UTF-8 bytes per prompt. CRLF becomes LF. Queue history has a 32 MiB file limit. Keep prompts and filtered scopes free of secrets.

## Select a mode deliberately

| Mode | New permissions |
| --- | --- |
| observer | Store prompts and display proposed steps. No pilot session, turn, verification, approval or merge. |
| assisted | Create a branch, worktree and filtered export using a stable request ID. No pilot provider call. |
| automatic | Also send to native Codex, use ERM verification, repair and propose conflict edits. Review and merge manually. |
| autonomous | Also accept, queue and merge eligible low-risk branches locally, one integration at a time. |

Policies apply to all attached jobs in this checkout, including the backlog and future prompts. Existing ERM items appear in `observed_only`. They can never be adopted by title, filename, request ID alone or patch similarity. The original worker, manual actions and the original auto-fix feature for ordinary items are independent. A mode change never reenables a stopped worker. A normal worker can continue checking older items under its existing policy.

The desktop node must have the same installed modules as the CLI. Check `erm work worker status --json` for a running, enabled worker with profile `eunit`. If deliberately enabling a stopped repository after rollout, use `erm work worker start --profile eunit`. That also enables regular Downloads intake and verification for that repository. The pilot itself never changes the worker profile, strategy or capacity. For multiple trusted linked checkouts use the primary main checkout served by the worker.

**Enabling automatic or autonomous mode can send task text and filtered source to the configured provider, consume account quota and create local Git changes.** Verify the native sign-in, configured model defaults, scope, backlog and full requests first. A saved thread retains its provider and account. The background worker does not inherit an unsent window's provider selection.

Review a fresh plan. The confirmation pin binds the checkout identity, main, queue and target mode. Copy the reviewed value from `confirm` only after checking the requests. For a first trial choose assisted. Replace the quoted placeholder in the following example. A changed plan invalidates the old pin.

```sh
erm work pilot --json | jq '{main,mode,jobs,confirm}'
erm work pilot-mode assisted --confirm 'REVIEWED_ASSISTED_PIN'
```

For automatic or autonomous use the corresponding mode and its own newly reviewed pin. To withdraw pilot permission immediately, run the following command. It needs no pin.

```sh
erm work pilot-mode observer
```

A sent request cannot be withdrawn. The native verifier can finish already queued checks. The final Git publication and receipt complete together once past the last cancellation checkpoint. Check history after any interruption.

## Scheduling, verification and recovery

The EUnit repository supervisor owns planning and up to four concurrent tasks. A dependency waits for the prerequisite's integration to be reachable on local main. Declare dependent work with `--after`. Independent work can finish out of order. The scheduler gives ready integrations priority and drains its own active turns before advancing main. The existing verifier pool retains CPU, memory and thermal controls, scoped EUnit, preview construction and stale-main rechecks.

Each send is reserved before contacting Codex. A changed native patch returns to the standard verification queue. Only recognised diagnostics can trigger a repair, up to three attempts on distinct inputs. Feedback uses bounded categories and applicable ECAI hints. Existing desktop timers skip pilot items. An unresolved merge can request up to two guarded proposals on the original thread. Only bounded, exact diff3 blocks are eligible. Missing blocks, one-sided copies, sensitive conflicts, ambiguous deletions, changed inputs or unexpected workspace edits stop automatic resolution. The verified proposal is marked as automatic so merge memory cannot learn it as a human example. A provider attempt has a 15 minute deadline.

Automatic acceptance needs the original native submission, matching latest thread result, clean refs and worktrees, an exact current scoped EUnit pass and matching tested tree. The path policy permits small documentation changes and selected application-prefixed presentation modules. The limit is eight files and 400 added plus removed lines. Sensitive names, test and build changes, binary files, mode changes and deletions require review. This is a path-based filter. It cannot establish semantic safety. Keep automatic mode for work requiring human review. Local integration checks the exact combined result again. An unsuccessful final integration stays available for review. Full regression, release, push, signing, installation and deployment remain explicit.

```sh
erm work pilot --json | jq '.jobs[] | select(.action=="hold")'
erm work pilot-detail "$JOB" --json
erm work pilot-hold "$JOB"
erm work pilot-resume "$JOB"
```

Resume only releases a scheduling pause. An interrupted send, uncertain result or exhausted budget stays on hold. Inspect the original item, chat and `erm work history "$ITEM"`. Complete it manually if appropriate. `erm work pilot-detach "$JOB"` permanently removes the job from automation and capacity counts, retaining its records and ERM work. Outstanding dependants will remain waiting. Detaching does not abort a native verification or delete evidence.

The private queue is under `$XDG_STATE_HOME/erm/pilot/` (normally `~/.local/state/erm/pilot/`), keyed by trusted checkout and Git directory identity. Preserve it with the ERM state, Codex journals, Git common directory, refs and worktrees. Its private checksummed file is atomically replaced under a separate lock. A corrupt queue, changed trust or ambiguous delivery must be inspected. Never force an old ledger over a newer one or infer completion from an empty queue.
