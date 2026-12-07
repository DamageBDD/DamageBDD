# Original AWS bunker handoff

Implementation delivery: 25 October 2026. Patch baseline: the uploaded
`latest-damage.tar.gz` application snapshot dated 14 October 2026. This is an
implementation and local validation delivery, not a claim that a live
instance has passed the new checks.

## Page background

The **AWS Nostr bunker** page records operational handover of the deployed EC2-hosted Nostr signing service
from its implementation provider to the service owner's designated operations
team. An always-visible **AWS deployment handover** panel states what is delivered,
who delivers it and who accepts responsibility. **What is a Nostr bunker?**
expands the protocol background separately.

The delivered scope is the remote signer, AWS vault-unlock integration, approved
client/relay configuration, and the procedures and evidence needed to operate
and recover the service. The receiving team owns ongoing operation, access
management, monitoring and recovery. Its AWS administrator prepares and promotes
secret versions; its node administrator runs verification and records acceptance
on behalf of the service owner. The implementation provider remains the contact
for software delivery issues.

Acceptance requires passing technical checks and the existing four evidence
references. The supporting handover record should name the delivery provider,
accepting operator and recovery custodian; role labels in the UI do not identify
or authenticate these people. The backend still attributes acceptance to the
authenticated actor. Sign-off records operational acceptance, not a signing-key
transfer or an automatic grant/removal of access. Ongoing health checks remain
available after handover.

### AWS deployment and custody boundary

This handover is specifically for the AWS-hosted online Nostr signer. The host
holds an encrypted signing-key vault, Secrets Manager supplies the vault unlock
value, and the running signer uses the key. Remote signing keeps the signing
key out of client applications; it does not provide isolation from the signer
host or eliminate trust in AWS account permissions, host security and operators.
Access to both the encrypted vault and its unlock value is inside this custody
boundary. The dashboard's checks evaluate the named controls, not absence of
host compromise or every possible administrator access path.

Bitcoin wallets, Lightning funds, hardware-wallet custody, cold storage and
proof of reserves are outside this handover. A successful Nostr signature test
does not establish control of a Bitcoin address or reserves. The page does not
certify hardware-backed signing or a general self-custody model. These limits
are deployment-specific; they are not claims about every NIP-46 implementation.

Nostr exchanges signed events through relays. A bunker signs for approved
applications while retaining the private signing key. In this deployment, the
key is held in an encrypted vault; AWS Secrets Manager supplies the vault's
unlock value. The handover verifies this service and its operational evidence.

NIPs (Nostr Implementation Possibilities) describe the protocol:
[NIP-46: remote signing](https://github.com/nostr-protocol/nips/blob/master/46.md),
[NIP-44: encrypted payloads](https://github.com/nostr-protocol/nips/blob/master/44.md)
and [NIP-01: events and relays](https://github.com/nostr-protocol/nips/blob/master/01.md).

## Scope

The node-admin dashboard has a **Nostr bunker** page with Overview, Setup,
Evidence and Recovery & handover views. Setup reads the deployed configuration
and guides the operator; configuration is applied through the existing approved
release process. The page never accepts an nsec or vault passphrase and does not
provision infrastructure or generate/replace an identity.

The controller records these original-handoff checks:

- Production AWS custody; an existing vault; pinned signing public key; absent
  local `nsecbunker_vault_passphrase` entry; private vault/audit files.
- Secret retrieval provenance: expected account/EC2 role, IMDSv2, the agreed
  secret identifier hash and AWSCURRENT.
- Separate relay round trips for ping, get_public_key, allowed kind 30023,
  forbidden method and forbidden event kind, using the existing authorised
  `damage_nostr` diagnostic identity. Explicit WSS relays are required (maximum
  six). The workflow never adds this client automatically.
- Canonical event IDs and actual BIP-340 signature checks on the request,
  response and signed article, exact requested article equality, recipient tags,
  request IDs and correlated decision/completion audit records.
- A real non-allowlisted local diagnostic request is rejected. A separate policy
  rehearsal checks rejection after removing the diagnostic client's permission;
  the live allowlist is not changed by this rehearsal.
- Cold restart of the bunker subtree followed by fresh AWS bootstrap and relay
  checks. The controller is supervised outside that subtree.
- Encrypted-vault copy/restore, unchanged public identity, a verified diagnostic
  signature, and rejection of a deliberately incorrect unlock value. The live
  vault is never replaced.
- An opaque logical DETS snapshot is restored into a separate private file and
  compared record-for-record, without decrypting or reporting its records. The
  restored snapshot must also lack the local bunker-passphrase entry. The live
  table is not replaced or closed. This is a logical snapshot rehearsal, not a
  claim that all concurrent application writes were transactionally frozen.
- AWSPENDING-to-AWSCURRENT **version-stage rehearsal**, with distinct version IDs,
  preserved identity, observed promotion of the exact tested version, and fresh
  service bootstrap using that version.

The stage rehearsal uses the existing unlock value. It does not implement a new
vault format, change the actual encryption passphrase, rewrap the production
vault or replace the Nostr identity. Actual vault rekey/identity rotation remains
outside this delivery's original scope.

## Apply and validate

From the existing DamageBDD repository root:

```sh
git apply --check ~/Downloads/damagebdd-bunker-handoff.patch &&
git apply ~/Downloads/damagebdd-bunker-handoff.patch
rebar3 compile
rebar3 eunit --module=damage_nsecbunker_handoff_tests,damage_aws_secret_provider_tests,damage_nsecbunker_config_tests,damage_nsecbunker_policy_tests,damage_nsecbunker_phase2_contract_tests,damage_nsecbunker_phase3_relay_tests
```

The ZIP also contains the patch, changed source files under `overlay/`, and local
validation results. Prefer applying the patch; the overlay is for review or a
manual merge. Do not overwrite newer application files blindly. If patch context
has diverged, rebase these changes against that source before deployment.

Build/deploy with the repository's existing release process. The application
registers the new routes and controller; the standard application `priv` assets
contain the UI, CSS, feature and templates. Full release assembly must be checked
in the complete umbrella repository: the supplied baseline contains only the
Damage application.

The dashboard URL is `/dashboard#node-bunker-tab`. The API is
`/api/admin/bunker`. Authenticated node-admin authority is required on every
request; wallet-only sessions are denied. POST requires JSON, a same-origin
request and `X-Damage-Bunker-Action: 1`. Bearer-authenticated CLI requests may
omit Origin but still require that custom header. No CORS permission is added.

Behind TLS termination, configure the exact public origin through the existing
application configuration when Cowboy cannot observe it directly:

```erlang
{nsecbunker_admin_origin, <<"https://bunker.example.com">>}
```

The signer keeps its existing read-only access to the agreed Secrets Manager
ARN. No IAM mutation/introspection permission is added. Existing customer-managed
KMS encryption may also require its narrowly scoped Decrypt permission. A
version-stage restriction can make AWSPENDING verification fail; it is surfaced
as a failure, never silently bypassed or broadened.

Ensure the existing vault and audit log are regular private files owned by the
service account. Audit directories must exist and the audit log must be writable.
Audit writes are now synchronized and fail closed: failure to record a decision
prevents signing; failure to record completion prevents returning that response.

## Compact operator interface

The top health bar shows the last check time and a separate **Check health**
button. Handover below it shows one short task and its responsible role:
**Dashboard node admin**, **AWS admin** or **Host admin**. This is a responsibility
label, not a permission check. Only one health action appears
in the default view when the next task is the initial health check.

The AWS step includes the profile selector, a read-only **Copy login & version
check**, the prepare or promotion commands, and the expected output. The profile
starts as `default`; choose a name from `aws configure list-profiles` if needed.
The selected name is included in copied commands. There is no separate profile
export to remember. A profile name selects saved CLI credentials; entering it does
not authenticate you or confirm permission. AWS credentials and the unlock value
never enter the dashboard.

**View commands** previews the current block. **Help** opens the relevant detail;
**Advanced details** contains manual controls, configuration and evidence.
**Sign-off** opens the four reference fields inline. **Sign off** refreshes health,
rechecks the reviewed report and requires backend eligibility before recording
acceptance. Copies and local UI choices never count as verification evidence.

Button labels **Test prepared version**, **Test recovery**, **Restart and test**
and **Download report** map to the existing actions. Confirmations and backend
eligibility checks still apply. Failures retain their corrective guidance;
historical acceptance retains its qualifications.

### Ownership and access

The service owner's team can complete the entire handover without giving the
developer AWS access. One person can hold both dashboard node-admin access and
a separate authorised AWS profile; otherwise coordinate one AWS admin session
around preparation, the dashboard candidate test and promotion. Dashboard admin
access and AWS access are independent.

| Responsibility | Owner |
| --- | --- |
| Prepare candidate and promote the exact tested version | AWS administrator with scoped access to the agreed secret |
| Health, signing, isolated recovery, confirmed restart and recording acceptance | Dashboard node administrator |
| IAM review and removal of temporary grants, credentials and sessions | AWS/security administrator |
| Independent client acceptance | External client owner |
| Retained encrypted backup and recovery runbook | Named recovery custodian |
| Final handover accountability | Service owner |
| Software fixes and implementation support | Developer; no ongoing AWS administration required |

The AWS commands may run on the administrator's workstation or an approved admin
host. They do not require AWS CLI on the bunker node. Installing CLI confers no
permissions. Keep the node's runtime role read-only and use a separate scoped
profile for writes; full account AdministratorAccess is unnecessary.
Preparation/promotion use secretsmanager:DescribeSecret, ListSecretVersionIds,
GetSecretValue, PutSecretValue and UpdateSecretVersionStage on the agreed secret.
Customer-managed KMS encryption may additionally require kms:Decrypt and
kms:GenerateDataKey on the relevant key. The optional inspection block also
requires its IAM/resource-policy read permissions. Effective access remains
subject to key/resource policies, permission boundaries and organisation controls.
The runtime's existing read policy must allow the tested version stages.

**How handover works · roles & terms** explains the workflow in the dashboard:
candidate (AWSPENDING), active (AWSCURRENT) and previous (AWSPREVIOUS). A staging
label is not proof of a successful test. The rehearsal creates a distinct version
of the existing unlock value; it does not rotate the passphrase or signing key.
Promotion moves the active label, not the running process. After promotion,
continue with recovery and restart, without repeating the pending test.

References: [AWS version labels](https://docs.aws.amazon.com/secretsmanager/latest/userguide/whats-in-a-secret.html),
[Secrets Manager permissions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_secretsmanager.html),
[KMS permissions](https://docs.aws.amazon.com/secretsmanager/latest/userguide/security-encryption.html).

## Operator closing sequence

The default view presents **one next action**, its owner and recorded status.
Use **Advanced details** for diagnostics or manual controls. Guide
links open the relevant detail automatically; the dashboard route stays intact.

1. **Operator preparation:** health, relay signing and the four evidence references.
2. **One AWS administrator session:** copy/run prepare, check pending, copy/run
   promotion. Keep the administrator present between these two CLI operations.
   Remove temporary access and retain its reference after the AWS work.
3. **Operator closeout:** verify current/restore, restart and verify, review the
   references, submit acceptance, and export the recorded evidence.

The next action uses recorded server evidence. Copying commands does not advance
the workflow. Run them in the administrator terminal, compare the output with the
success cue, then select the explicit test action. That action asks for confirmation
and runs the node's verification; it is not a declaration that the CLI succeeded.
After a page reload, use the same test action to resume already-completed CLI work
without recreating a version. No maintenance starts on page load, copy, tab
navigation or polling. Restore/restart/pending confirmations remain.

A successful restart already supplies fresh signing evidence. Matching maintenance
reports use the stable target across restart; the old pending fingerprint need
not equal the restarted process fingerprint. An observed promotion with expired,
replaced or non-distinct pending evidence goes to version reconciliation, never an
automatic repeat of the pending check.

**Refresh health & record acceptance** is one explicit submission. It refreshes
health, waits for the result, checks that the reviewed signing-report hash is
unchanged and that the server still permits acceptance, then submits the four
operator declarations. It stops on any error; it never silently retries acceptance
or runs other maintenance. If a maintenance report changes while a confirmation
is open, review the updated evidence before confirming again.

Existing acceptance is displayed as a retained record. Only current server closure
with a matching report is labelled accepted; historical acceptance never asserts
current health. A fresh health check remains available without redoing handover.

### Prepare the handover

Open `/dashboard#node-bunker-tab` with node-admin authority. Have the approved
deployment record, independently recorded signing public key, maintenance
window, AWS administrator and external-client operator available. The AWS
administrator uses separate authorised credentials for version creation and
promotion; do not give those write permissions to the bunker runtime role.

In **Setup**, compare the region, account, secret identifier, EC2 role and signing
public key with the approved record. Confirm one to six explicit WSS relays and
the approved clients/policy. The diagnostic client must already be authorised.
Apply any correction through the normal release process before starting the
rehearsal. Configuration is not edited on this page.

Prepare the four acceptance evidence references below before the final health
check. Coordinate secret-version changes so another administrator or rotation
job does not change the version under test during this sequence.

### Run the checks in order

Run the AWS commands on an approved Linux host with Bash, AWS CLI v2, jq and
Python 3.8+. Copied blocks launch Bash explicitly, including when pasted from zsh.
The main AWS step provides the following sequence; no separate chat instructions
or downloaded preparation script are required.

1. **Choose the CLI profile.** Keep `default` if it is your authorised login.
   Use `aws configure list-profiles` to find another saved name. If an existing SSO
   session expired, run `aws sso login --profile NAME`. To configure a new IAM
   Identity Center profile, use `aws configure sso --profile NAME` with the service
   owner's SSO start URL, SSO region, account and permission set, then log in.
   The SSO region can differ from the secret's deployment region. See the
   [AWS SSO setup guide](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html).
2. **Copy login & version check.** Run the read-only block. Confirm the identity,
   expected account and version labels against the approved deployment record.
   This check lists version metadata, including unlabelled versions, without
   reading the unlock value or requiring IAM policy-inspection permissions.
   Successful login alone does not establish permission to prepare or promote.
3. **Prepare, test, activate.** Use the sequence below. Keep the administrator
   available through promotion and coordinate other writers/rotation.

Commands use the displayed account, region and secret, plus your selected profile.
Review them before running. The browser does not run AWS or store credentials;
copying never performs an API mutation. The node's tests use its EC2 runtime role,
not the administrator's CLI profile.

| Who | Command or dashboard action | Continue when |
| --- | --- | --- |
| Operator | **Check health**, then **Verify signing** | Required controls and every relay pass. |
| AWS administrator | **Copy login & version check** | Identity, account and version labels agree with the approved record. |
| AWS administrator | **Copy prepare commands**; run in the administrator terminal | Output shows distinct baseline and pending IDs; AWSCURRENT stays on the baseline. |
| Operator | **Commands succeeded — test prepared version** | The node records a passing test with the same baseline and pending IDs. |
| AWS administrator | **Copy promotion commands**; run promptly | AWSCURRENT moves to the exact tested ID. Retain the change/audit reference. |
| Operator | **Commands succeeded — test recovery**, then **Restart and test** | Both pass; restored/restarted IDs match the tested version. |
| Operator/reviewers | Review the four references; **Sign off**, then **Download report** | Acceptance is recorded and its exported report is retained with the references. |

### If a command or test fails

Use **Copy login & version check** before retrying preparation. It stays separate
from the health/signing requirements so an administrator can inspect a blocked
handover. A partial command failure can leave a `HANDOFF-…` version even if no
AWSPENDING label was attached.

- **No AWSPENDING:** after reviewing any partial attempt and coordinating the
  change, prepare a new distinct candidate. The active version stays in use.
- **A distinct AWSPENDING exists:** identify its owner and check the recorded
  evidence. Use the prepared-version test only for the intended, unpromoted
  candidate; do not create another candidate over it.
- **The candidate is already AWSCURRENT:** retain its original passing pending
  report and continue to recovery. Do not rerun the pending test on the active
  version. Missing, expired or mismatched evidence requires reconciliation with
  the AWS administrator; do not remove labels or invent a passing result.
- **`aws_retrieval_failed` in the dashboard:** the node could not retrieve the
  requested stage. Review its EC2 role, secret/KMS access and stage restrictions.
  Your CLI profile working does not prove the runtime can read AWSPENDING. Keep
  runtime access read-only; no write permission is needed to test a candidate.
- **Access denied in optional IAM inspection:** ask the AWS/security reviewer for
  that review. The login/version check does not require those IAM read calls.

### What the AWS commands do

**Prepare** pipes the current response from `get-secret-value` into a bounded
Python reader, which validates the baseline ID and nonempty SecretString before
submitting anything. It builds the request in an anonymous Linux memory file
(`memfd_create`) and passes only its inherited descriptor path to AWS CLI.
AWS CLI v2 can read `--cli-input-json` twice; a one-shot `/dev/stdin` pipe is
consumed by the first read and fails JSON parsing on the second. The memory file
can be reopened and is closed after the command. No named plaintext file is made.
This preserves
the full string, including newlines. It disables AWS CLI history for the selected
profile first. Keep debug logging off; do not add `tee`, print the pipeline or
record secret-bearing command responses. No secret is put in shell arguments,
temporary files, this page or evidence.

The new version starts with a unique `HANDOFF-<UUID>` label. The command attaches
AWSPENDING with `update-secret-version-stage` without `--remove-from-version-id`,
so it fails if another version already holds that label, then removes only its
own HANDOFF label. It stops for enabled automatic rotation or existing pending
work. On error, inspect versions and reconcile before retrying; a HANDOFF version
may remain. It does not move AWSCURRENT, generate a new passphrase or rekey a vault.

**Promote** is available only after a passing pending rehearsal, with current
passing health and matching target/fingerprint. It embeds the baseline and tested
version IDs from the report, rechecks their AWS labels, then runs:

```bash
aws --profile "$BUNKER_ADMIN_PROFILE" --region "$BUNKER_REGION" \
  secretsmanager update-secret-version-stage --secret-id "$BUNKER_ARN" \
  --version-stage AWSCURRENT --move-to-version-id "$BUNKER_TESTED" \
  --remove-from-version-id "$BUNKER_BASELINE"
```

This excerpt illustrates the mutation; copy the complete dashboard block for its
configured region, exact IDs and guards. Never substitute whichever version AWS
happens to label pending. The block checks the health observation's one-hour expiry and the rehearsal's
24-hour expiry before calling AWS; keep the administrator host clock correct. It cannot re-observe
the running deployment, so run it promptly and recopy after a fresh health check
if delayed. It is not an AWS lock; keep the coordinated maintenance window. A mismatched current label
causes the conditional promotion to fail. **Do not rerun Check pending version
after promotion**; preserve its passing result and continue to restore/restart.

Inspection commands list role and resource policy references; they do not prove
effective IAM permissions. Review policy contents, KMS access and applicable
boundaries/session/organisation controls before recording IAM acceptance. Remove
only the identified temporary grants through the approved access process; these
commands do not guess which administrator principal should be removed.

The restore test deletes its isolated copies. Retain a separate encrypted backup
and custody record. Restart briefly interrupts signing and also records fresh
signing evidence. Acceptance submission refreshes health (one-hour window).
Live signing starts with a one-hour window. Each successful check extends still-valid
signing evidence by one hour for the unchanged running deployment; maintenance
evidence keeps its existing 24-hour limit. All backend closure and authorisation
checks still apply.

AWS command references: [PutSecretValue](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/put-secret-value.html),
[UpdateSecretVersionStage](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/update-secret-version-stage.html),
[CLI data protection](https://docs.aws.amazon.com/cli/latest/userguide/data-protection.html).

### What to put in the four acceptance fields

Sign-off is the receiving operator's declaration on behalf of the service owner
that the delivered AWS-hosted Nostr signer is accepted. Collect the four human
confirmations, enter their record references, complete the technical checks,
then sign off and retain the exported evidence with the handover record. One
ticket may cover all four fields if it contains all four confirmations and names
the delivery provider, accepting operator and recovery custodian.

The UI marks placeholder examples explicitly. The backend automatically records
the authenticated actor, acceptance time and signing-report hash; it does not
verify the referenced documents or automatically assert the human reviews.
The AWS/security administrator supplies the IAM review and temporary-access
removal evidence. The independent client owner supplies client acceptance.
The backup administrator and named recovery custodian supply backup evidence.
Existing technical observations can support those records but do not replace them.

Each entry is a reference to an existing reviewed record, not a credential or
an assertion manufactured by the dashboard. Use 8–256 ASCII characters: letters,
digits, spaces and `. _ : / # @ -`. Query strings, `nsec1` and AWS access-key
prefixes are rejected. Use a ticket or document identifier when its full URL
contains unsupported characters. The examples below are placeholders to replace
with actual evidence.

| Field | Supporting record must identify | Example reference |
| --- | --- | --- |
| Effective IAM permissions reviewed | Reviewer, review time, deployed account/role and agreed secret; effective access including applicable policies and KMS access. Use the [AWS IAM policy guidance](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_iam-policies.html). The dashboard's provenance check does not audit effective IAM permissions. | `IAM-REVIEW-2026-001` |
| Temporary administrator access removed | Temporary grant or principal, who removed it, removal time and supporting access-review/audit record after the AWS work. | `CHANGE-2026-001/admin-removal` |
| External client accepted | Approved client public key, pinned signer key, test time, tested operation and independently verified result accepted by its operator. | `ACCEPTANCE-2026-001/client-test` |
| Recovery custodian and retained backup confirmed | Named custodian, protected backup inventory/version and retention/access/recovery record for the actual retained backup. The dashboard's temporary restore copy is not that backup. | `RECOVERY-2026-001/backup-register` |

### Finding the retained backup

The dashboard has no retained-backup inventory. Its recovery check copies the
encrypted vault and snapshots opaque metadata into temporary files, tests the
isolated restore, then deletes those files. A passing rehearsal is not evidence
that an off-node retained backup exists.

Ask the node/backup administrator for an existing backup inventory record. That
record should identify a protected storage path, S3 object/version or AWS Backup
recovery point, together with backup time, integrity evidence, retention, restore
procedure and the named custodian. If there is no retained backup, create one
through the approved backup process before acceptance. Use a consistent snapshot
or supported export for metadata, not a raw copy of an actively written DETS file.

To identify the live source files, run these read-only expressions in the existing
node's Erlang console:

```erlang
maps:get(vault_path, damage_nsecbunker_config:load()).
secrets:secrets_dets_path().
```

These return source paths, not backup destinations. They neither make a backup
nor print the unlock value. Recovery must also have authorised access to the
matching AWS unlock secret; never include that value in the handover ticket.
Enter the backup record's reference in the sign-off form, rather than only a
path. No backup creation, IAM change, automatic reference population or new
acceptance claim is implemented by this explanatory UI change.

If pending/restore evidence expires, is replaced, or no longer matches the
deployment, coordinate a new distinct pending version and repeat the ordered
rehearsal. Do not promote an untested version or rerun pending against the
already-promoted version to try to clear the checklist. A restore or restart
failure should be resolved through the approved incident/recovery procedure;
the dashboard does not perform AWS rollback or vault replacement.

The Closing checklist identifies each missing requirement and its next action.
A green historical report alone cannot close the handover. Health and live signing
have one-hour freshness windows; maintenance evidence keeps its 24-hour limit.
Each successful health, signing, pending, restore or restart action records a new
health observation. Successful progress also renews signing evidence that was
still eligible when that action began, provided the final deployment fingerprint
matches. A bounded check may finish after the old window expires. Already-expired
signing must be tested again; failed checks, polling, copying commands and form
editing do not renew it.

Renewal is a separate, hashed progress record bound to the signing report SHA-256
and deployment fingerprint. Original check timestamps and report hashes stay
unchanged. The UI displays the signing eligibility deadline separately from the
observation time. Failed attempts remain labelled failed (or blocked for failed
prerequisites), even when old, so their cause is not hidden by a stale badge.
Configuration, code, backend-artifact, encrypted-vault, process or retrieved-secret
version changes invalidate affected current evidence. On controller startup,
previous health is cleared and recollected; a previous process's readiness is
not restored as current health. The historical handover acceptance remains
available separately (`handover_status`); expiring operational observations do
not erase that acceptance or require daily secret-version rehearsals. `closure`
describes eligibility against the current evidence for recording a new acceptance.

For subsequent operation, **Check health** reads status and controls;
**Verify signing** signs only fixed diagnostics through the authorised client.
Restart/restore/pending checks are separate explicit maintenance actions. GET does
not sign, restart, add clients or access pending versions. Controller startup
performs an observation-only health check. Only one maintenance/verification job
runs at a time. Its worker is linked/monitored, has a deadline, and cannot outlive
the controller. AWS bootstrap ownership is serialized with maintenance retrieval.

## Evidence and verification

Decision audit rows retain schema 1. New schema-2 completion rows contain only
public correlation metadata: request ID, requester/signing public keys, method,
decision and request/response/signed-event IDs. They contain neither ciphertext
nor plaintext request bodies. The exported diagnostic proof can include the
public encrypted relay envelopes and the signed diagnostic article; it never
includes either private key or the AWS value.

The controller stores public evidence below the configured bunker state
folder in `handoff/`, with a private directory and files. Each report has a
canonical JSON SHA-256; hash-named JSON archives are created exclusively and
never overwritten. A private state index retains the latest observations and
operator declarations. Keep exported report hashes with the independent handover
record. This is tamper-evident local evidence, not an assertion of immutable
storage against a privileged host attacker.

On a separate trusted DamageBDD installation with the existing signature
verification dependency available:

```erlang
damage_nsecbunker_handoff:verify_export("/path/to/bunker-handoff-evidence.json").
```

This verifies report hashes, public event signatures and matching audit IDs.
It cannot independently attest current IAM permissions, host integrity, actual
external-client use or offsite backup custody. The operator references retain
that distinction. NIP-46 signing also does not establish control of an unrelated
Bitcoin address or contract; the proposed asset-disclosure pilot is not included.

## UI validation

The browser test uses mocked API data to validate UI behaviour, not live bunker
operation. With Playwright available in Node's module resolution:

```sh
node --test apps/damage/test/scripts/bunker_admin_browser.test.mjs
```

Install a Playwright Chromium browser for the test, or set
`BUNKER_TEST_CHROMIUM=/absolute/path/to/chromium`. It covers opening the page
without side effects, action headers, maintenance cancellation/confirmation,
text escaping, mobile overflow and failure-state acceptance disabling.
