# ECAI autonomy quickstart

Start with receipt recovery. It needs no Git, build-service or NFT configuration.
Then upgrade the same setup to patching, signed releases and rollback when the
host services are installed. Keys and the standing approval survive restarts.

## 1. Install the update once

From your DamageBDD checkout, apply **one** patch from the download:

| Your checkout | Patch |
| --- | --- |
| Previous owner-autonomy package already applied | `ecai-autonomy-quickstart.patch` |
| Original supplied December 9 ECAI / December 6 ERM snapshots | `ecai-autonomy-complete.patch` |

```sh
git apply --check /path/to/ecai-autonomy-quickstart.patch
git apply /path/to/ecai-autonomy-quickstart.patch
```

For the second case, substitute the complete patch filename in both commands.
If the check fails, preserve your local changes and rebase; do not force it.
Build and test with your normal OTP 28/rebar3 toolchain, then perform one
controlled Damage restart. The receipt protocol changes require that restart.
These patches have not been installed on your running machine.

## 2. Enable recovery: three commands

Run in the **Damage node's Erlang shell**, such as `damage@threadripper0`:

```erlang
{ok, Setup} = ecai_autonomy_setup:recovery().
ecai_autonomy_setup:enable(Setup, accept_duplicate_inference_cost).
ecai_autonomy_setup:doctor().
```

The second command is your standing approval. An uncertain request may already
have run at Ollama, so an authorized retry can incur duplicate provider usage.
The default allowance is **10 retries per UTC day, one per receipt/incident**.
Old live workers are not retried merely because a timer expired.

Expected: `status => running`, `startup_saved => true`, the policy/controller
services running, and your enabled provider, currently `ollama_pro`, listed.
`full_automation.ready => false` is normal in recovery mode.

The helper discovers the enabled providers, generates private keys once, saves a
recovery-only grant, starts missing supervised services, and saves startup
configuration. There is no manual `sys.config` merge. Repeating the same setup
reuses its grant revision, keys and retry accounting. Disabled providers remain
disabled. Recovery checks run every 30 seconds; normal scanning consumes an
approved retry on its next pass. Historical receipts remain as evidence.

**No need to make receipt counts zero.** A clear idle pipeline has no active
leases, a healthy enabled provider and no unresolved recovery error. One active
lease can simply be legitimate work. Never delete the receipt DETS to unblock it.

Prefer the native ERM approval dialog? Replace the second command with:

```erlang
ecai_autonomy_setup:initialize(Setup).
erm_autonomy:start(maps:get(grant_file, Setup),
                   maps:get(owner_token_file, Setup)).
```

Click **Authorize profile** once, then **Resume** if the controller was paused.
Use either approval route. The shell route is sufficient on a headless node.

## 3. Optional: enable patch, push, local release and rollback

Commit the code you intend to build first. Full setup creates a separate clean
managed checkout from the **committed HEAD**; it does not copy uncommitted changes.

Provide your real loopback version URL and data/config compatibility contract.
The port and schema values below are examples, **not detected values**:

```erlang
{ok, Full} = ecai_autonomy_setup:full(#{
    version_url => <<"http://127.0.0.1:8080/version">>,
    compatibility => #{data_schema_min => 1, data_schema_max => 1,
                       config_schema => 1}
}).
ecai_autonomy_setup:enable(Full, approve_standing_policy).
ecai_autonomy_configure:authorization(maps:get(output_dir, Full)).
```

If the compatibility range spans multiple data-schema versions, also provide
`data_schema => CurrentVersion`. The health response must identify the actual
loaded Git commit, by default in `commit_hash`; a generic HTTP 200 is insufficient.

Full setup discovers the repository, push URL, branch, node, providers, Unix
account and development runtime. It reuses recovery's keys and grant ID and
generates matching build, deployment, ERM and service settings. It also persists
the managed learning/review repository. You supply each setting once.

If tools or repository discovery need an override, include absolute paths in the
same map, for example `source_repo`, `erl` and `rebar3`. The Erlang path must belong
to a development installation with `erlc`. The selected toolchain and dependency
cache must be readable by the separate `damage-build` account.

The result is `configured_paused`. This approves the repair scope, but keeps the
release controller paused while the host is prepared. The existing patch manager
may generate eligible repairs under that scope. The authorization helper writes
the **actual installed grant revision**, including a recovery-to-full upgrade;
you do not type or guess that number.

### One-time host installation

The generated directory contains `install-map.config`, a `directory_plan` in the
setup summary, service units, build configuration, matching public keys and the
private request key. The authorization call adds `authorization.term` and
`maintenance-enabled.config`. Install those last two at the targets returned by
that call; the original `maintenance.config` deliberately remains disabled.

Complete these host steps once using the generated values:

1. Install the separate build account, trusted builder BEAMs, cached toolchain,
   directories, units and narrow start permission from
   [BUILD-SERVICE.md](../priv/autonomy/BUILD-SERVICE.md).
2. Install the independent maintenance VM and protected configuration from
   [MAINTENANCE_EXECUTOR.md](../../erm/doc/MAINTENANCE_EXECUTOR.md). It must survive
   a failed Damage release. Keep mutable state and secrets outside releases.
3. Establish the first signed, tested, healthy release using that guide's explicit
   initial-install procedure, then return `allow_initial_install` to `false`.
   A legacy checkout is not automatically treated as a verified rollback target.
4. Start the maintenance service, then run:

```erlang
ecai_autonomy_setup:doctor().
ecai_autonomy_setup:resume().
```

`resume/0` returns `{ok,running}` only when its host checks pass, including an
authenticated healthy baseline receipt matching the current release selector.
Otherwise it returns `{error,{host_setup_incomplete,Checks}}` with the missing
checks. The coordinator cannot read the root-protected authorization file: install
the newly generated authorization for the current grant revision, or the executor
will reject deployment. These checks do not replace a real staging build/deployment
test.

Within the standing scope, covered changes can then build, test, push a review
branch, fast-forward the canonical branch, install locally, and update the
managed checkout after successful health verification. Failed activation can
restore a cached, compatible healthy release. The default full grant lasts
30 days; renewal/scope changes require a new owner decision and matching external
authorization. Routine covered jobs need no approval dialog.

## Daily commands

```erlang
ecai_autonomy_setup:doctor().          % Read status and missing setup
ecai_autonomy_controller:jobs().       % Workflow IDs and progress
ecai_autonomy_controller:pause().      % Pause new controller work
ecai_autonomy_setup:resume().          % Resume after checks
```

Pause does not revoke the grant or cancel already admitted work. To stop authority
at subsequent action boundaries, use **Revoke grant** in ERM and check the external
revocation acknowledgement. Recovery, repairs, releases and rollbacks have
journaled workflow identities:

```erlang
ecai_workflow_journal:events(WorkflowId).
{ok, Evidence} = ecai_workflow_journal:export(WorkflowId).
ecai_workflow_journal:verify(Evidence).
```

Signed release packages and traceable local evidence are part of full setup.
Public IPFS publication and NFT minting remain optional. To enable them, provide
the explicit network, deployed contract, issuer, recipient and fee ceilings in
the `nft` option described in
[RELEASE_PACKAGE_AUTONOMY.md](RELEASE_PACKAGE_AUTONOMY.md). NFT confirmation does
not block compatible local rollback. An NFT records provenance, not proof that
code is safe.

## If setup reports an error

| Result | Action |
| --- | --- |
| `receipt_recovery_patch_and_restart_required` | Install the complete fenced-receipt implementation and restart Damage once. |
| `code_security_stack_not_running` | Start the existing ECAI code-security stack before enabling recovery. |
| `no_enabled_inference_provider` | Enable and test a provider in the existing compute settings. |
| `{tool_required,Tool}` / `development_erlang_required` | Supply the installed development executable path in `full/1`. |
| `setup_profile_changed` / `configuration_changed` | Inputs differ from a prepared setup. Review the scope change; for full setup use a new `output_dir`. Preserve the existing keys and durable state. |
| `live_configuration_conflict` | Use the live authority's existing state and key paths. Do not create replacement keys to work around it. |
| `host_setup_incomplete` | Complete the false checks printed by `doctor/0`, then retry `resume/0`. |

See [QUICKSTART_VALIDATION.md](QUICKSTART_VALIDATION.md) for executed tests and
validation limits. A full production build and live host installation are still
required on your machine.
