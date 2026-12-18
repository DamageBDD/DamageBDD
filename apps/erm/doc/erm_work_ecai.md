# Workbench and ECAI

The Damage release loads the ERM modules alongside ECAI. After upgrading that
release, use its trusted Erlang console for the commands below. No graphical
session is needed. The desktop can work offline without this connection.

## Publish a private snapshot

For a Damage node and desktop running as the same Linux user, create a
dedicated directory as that user.

```erlang
ok = erm_work_os:mkdir(filename:join(erm_work_os:state(), <<"erm/workbench">>)).
```

In the Damage console, publish once using the node's state home.

```erlang
erm_work_ecai:write().
```

The default is `$XDG_STATE_HOME/erm/workbench/ecai.json`, falling back to
`~/.local/state/erm/workbench/ecai.json`. Set `ERM_WORK_ECAI` in both environments
to use another absolute JSON path. An explicit filename takes precedence.

To publish immediately and then every five minutes, use the actual absolute
path on the node. Run the stop command when the publisher is no longer needed.

```erlang
erm_work_ecai:start("/home/alex/.local/state/erm/workbench/ecai.json", 300).
erm_work_ecai:stop().
```

Only one periodic publisher can run in a VM. It waits 60 to 86,400 seconds
between completed attempts. It stops on VM shutdown. The destination parent
must be owned by the VM user with mode 0700. Each write atomically installs a
0600 regular JSON file, limited to 8 MiB. An existing file must belong to the
same owner and carry the bridge producer marker. A timeout, a branch change
away from `main` or a changed head during collection leaves the old file in place.

If Damage runs as a **different service user**, publish to that user's own
private directory. Use an authorised local transfer to put just the JSON file
in the desktop user's state directory with desktop ownership and mode 0600.
Repeat the transfer for each update. Keep the raw learning store, credentials
and patch files with the service user.

## Read the results

The configured ECAI checkout must be on `main`. The bridge publishes its
`head`, observation time in Unix seconds and a separate `learner.source_commit`.
The learner may still be processing an earlier generation. A current snapshot
alone does not establish that a commit was learned.

Schema 1 projects the existing sources into a small set of fields.

| Field | What it contains |
| --- | --- |
| `learner` | Phase, readiness, pinned commit, progress and failure counts |
| `modules` | Application and module names with one-hop code graph neighbours |
| `repairs` | Fingerprint, finding version, target, status and severity |
| `integration` | Patch set job ID, status, first target and the full target list |
| `vulnerabilities` | Open monitor findings by fingerprint, application, module and severity |
| `unavailable` | Missing or incomplete feeds, including unavailable per-app graphs and scan failures |

For example, `vulnerabilities:erm` means the ERM findings are incomplete. Empty
rows in an incomplete feed do not establish that its queue is clear. ECAI's
own review and integration tools remain authoritative. Snapshot collection
never acknowledges jobs, submits patches, calls an inference model or renews a
rate-limited request. Source code, vulnerability descriptions, proposed fixes,
repository URLs and provider receipts are excluded.

## Request a learning pass

Use the exact full commit from the integrated Workbench item. For example,
after assigning that binary to `Expected` in the Damage console, call

```erlang
erm_work_ecai:refresh(Expected).
```

This is an explicit operator action. The running learner must admit the
checkout with the sole permitted branch `main`, and the clean checkout head
must match `Expected`. The normal ECAI learner handles the request and its
budget, rate limits and checkpoints. Its refresh is asynchronous. An `ok`
reply means the request was sent. It neither pins a future cycle nor confirms
completion. Publish again and check the pinned source commit, readiness,
completion and failure counts before recording an outcome. A later generation
may have superseded the requested commit.

## Isolated tests

Run from the repository root with OTP 27 or newer.

```text
escript apps/erm/test/run_workbench_tests.escript
```
