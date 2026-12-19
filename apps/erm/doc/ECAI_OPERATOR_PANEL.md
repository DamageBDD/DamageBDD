# ECAI Operator panel

Use this native ERM window to inspect recovery, approve owner-policy changes,
edit daily budgets and manage existing inference providers. It reads the live
grant, so a budget raised through the panel does not silently return to a
prepared ten-retry profile.

## Open it

After applying the patch and building ECAI and ERM, choose **ECAI Operator** in
the ERM launcher, or run in the trusted desktop Erlang shell:

```erlang
erm_ecai_operator:show().
```

The panel opens on demand; it does not automatically open at boot. On the same
node as Damage, it uses the existing ECAI runtime configuration and owner
capability from the autonomy quickstart. No extra connection settings are
normally needed.

Opening this window explicitly starts the configured GTK session on demand,
even when its boot `enabled` flag is false. It leaves that boot setting intact;
optional-service reconciliation preserves the explicitly requested live session.
It does not invent a display address or change display permissions. A local
GTK process still needs access to the graphical session.

If startup fails, the returned error now names the failed stage and a sanitized
reason. Run the bounded, read-only diagnostic:

```erlang
erm_ecai_operator:ui_status().
```

`boot_enabled => false` alone is not a fault. `gtk_start / display_unavailable`
means this VM cannot see a graphical session; use the trusted ERM desktop node.
`gtk_ready / timeout` means the native backend did not become ready; the
`native_port.last_error` tag helps distinguish an executable/transport failure.
`widget_create` errors identify the first failed widget. Diagnostics omit raw
configuration, environment values, cookies, keys and backend response bodies.

For a separate trusted ERM node, configure these entries in its existing `erm`
application settings:

```erlang
{autonomy_damage_node, 'damage@threadripper0'},
{autonomy_owner_token_file, "/secure/owner/ecai-owner.cap"}
```

Use the actual existing Damage node atom and existing trusted Erlang connection.
The capability file is **local to the ERM desktop**, contains the same raw owner
capability as the target, and must be a private regular file. Provision it through
your existing owner setup with mode `0600`; generating a different key will not
authorize the target. The panel does not fetch private keys from Damage.

Without a valid capability, status remains available where the trusted node is
reachable and mutation controls remain read-only. A missing service, node-scope
mismatch or connection failure is shown as a state to resolve, not as a healthy
empty system.

## Read the doctor view

The status view distinguishes provider health, active leases, controller pause,
recovery results and full-release prerequisites. A healthy pool with no active
leases can still have receipts blocked by a daily budget or attempt ceiling.

For recovery-only installations, missing build/maintenance services and
`full_automation.ready => false` are expected. They do not prevent permitted
inference recovery. Full installation and rollback still require the independent
maintenance service and a verified healthy baseline.

The latest recovery result describes a bounded batch. Budget counters show
reservations rather than invoices or completed requests. The reset time is
displayed in UTC. Daily allowance resets do not reset a receipt's attempt limit.

Receipt-discovery checkpoints use expiring pool-owned handles. On a pool or
table restart, recovery consumes any saved pending rows and restarts discovery
when the old handle expires. Legacy raw DETS cursors are rejected before they
can send to an old node incarnation. This does not delete receipts, approve
retries or reset daily budgets.

## LLM settings

Open **ECAI Operator → LLM settings** to manage the active pool and the
shared daily recovery budget. The budget applies across the standing grant.
Selecting a provider only changes which connection you edit.

### Change a daily budget

1. Refresh the live grant and review **used**, **limit**, **remaining** and reset
   time for inference retries and total actions.
2. Enter the desired daily retry and total-action limits.
3. Review the change in the owner confirmation dialog and approve once.

For example, increasing ten daily retries to 100 after ten reservations leaves
90 additional reservations that day. Allow room in the total-action budget for
drain operations. Ambiguous retries may incur duplicate provider usage.

The change preserves existing counters, scope, per-receipt limits and attempt
history. Unchanged settings do not create a new grant revision. A changed live
revision rejects a stale edit; refresh and review the current values before
trying again. Automatic status refresh does not overwrite an unfinished form.

Use the panel or `doctor/0` for subsequent checks. Explicitly approving an old
prepared profile is a separate policy replacement and can restore that profile's
older limits; inspect the preview before accepting it.

## Review owner approvals

The approvals view shows the standing grant and its allowed actions. A prepared
profile is approved only after its scope and limits are previewed and confirmed.
Approval is bound to the exact file bytes shown; changing the file or live grant
while the dialog is open requires a fresh review.

The attached GTK backend does not implement the generic message-dialog command.
The panel falls back to a native window built from supported widgets, with
scrollable review details and Cancel focused. Closing the window or waiting
60 seconds cancels without submitting a change.

Pause stops admission of new controller work; already admitted work can finish.
Revoke withdraws authority at subsequent action boundaries. Where the external
maintenance executor is configured, its revocation acknowledgement is separate
from local submission. A recovery rollback already needed to restore service
may still finish.

These are owner-policy approvals. They do not fabricate another human reviewer
or bypass the existing patch-review publication rules. Workflow/job details and
journal evidence remain available for investigating what ran and why.

**Full-release grants:** a changed grant revision also requires the protected
external maintenance authorization to be aligned through the owner installation
workflow. The desktop panel cannot rewrite that root-owned deployment ceiling.
See [MAINTENANCE_EXECUTOR.md](MAINTENANCE_EXECUTOR.md). Recovery-only grants do
not require that external installation.

### Add or remove a provider from the pool

Select a configured connection. Set its default model, allowed models and
roles, then tune concurrency, weight and timeouts. **Add to pool** reviews
those settings and enables routing in one change. **Review scope and limits**
updates the settings without changing membership.

To stop future routing, save or reload any draft edits and choose **Remove
from pool**. Confirm the change in the owner dialog. The disabled connection
remains available for reuse.

The provider registry validates the edit and checks its revision before saving.
An outdated form or a temporary recovery drain requires a refresh before another
edit. In-flight work and current configuration are not represented as cancelled
merely because an edit was submitted.

Endpoint and authentication settings are kept intact. Use the existing compute
settings/dashboard to provision credentials or change a connection's trusted
endpoint; the native panel neither displays nor accepts raw API keys.

**Probe** checks discovery/connectivity and model availability. It does not run a
paid generation, prove end-to-end inference, or approve an uncertain receipt.

## Installation and validation limits

This is a native desktop surface. It is not exposed through the unauthenticated
`/erm/apps` route; that route is restricted to the existing public Chat/Dose
`show` adapters and does not resolve arbitrary request text to module atoms.

The delivered source is not installed on your running node. Component, mocked
UI and real-widget-protocol tests with a deterministic backend do not replace
the target's complete OTP 28 build, real GTK display test,
trusted-node connection check or provider probe. The supplied native executable
requires the matching GTK4, Graphene and Shumate runtime libraries.
