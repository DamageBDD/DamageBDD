# LodgeiT L402 regression checks for 1.7.9

These scenarios pin the production commit on lightning.lodgeit.org. Run one
file at a time, with concurrency 1, on a separate trusted DamageBDD runner
with the 1.7.9 HTTP steps. Use an empty request context. The features clear
Authorization and Cookie on requests to LodgeiT. They never pay an invoice,
submit a preimage, change acceptance or use NWC spending. Normal runner
charges may apply.

## Check the staged gate

Open `features/lightning/lodgeit_l402.feature` in the runner or submit it
with an existing runner token from the repository root. For example, if
your token is for run.dev.damagebdd.com, use the following command.

```bash
curl --fail-with-body --silent --show-error \
  https://run.dev.damagebdd.com/execute_feature/ \
  -H "Authorization: Bearer ${TOKEN:?Set TOKEN for this runner}" \
  -H 'Content-Type: text/plain' -H 'Accept: application/json' \
  -H 'X-Damage-Stream: false' \
  --data-binary @features/lightning/lodgeit_l402.feature
```

Read the execution verdict and report. A successful run should have
`status=ok` and five passing scenarios. HTTP 200 alone is insufficient.

The feature checks the release identity, exported metric text, both malformed
report URLs, HTTP 400 for an array and HTTP 503 for a valid mint request with
`new_wallet_acceptance_required` and `server_signed`. The 503 is the expected
staged behaviour. If the gate opens, the valid request may create a real
invoice and the test should fail. Retire the staged expectation when wallet
issuance is approved. This does not demonstrate wallet creation, spending,
or recovery of the original malformed report link.

## Request quotes only when needed

Run `features/lightning/lodgeit_l402_quotes.feature` separately. This creates
two real unpaid mainnet invoices. Leave it out of routine schedules and avoid
automatic retries. Each identical request must return 402 with two DAMAGE,
Coinstore ask pricing, the declared rounding rules, a 20-minute price age
limit and a positive invoice amount. The sat price can change between calls.
Keep raw HTTP responses, authorization material and execution contexts private.

## Recheck the two paid reports without another payment

Use the SHA-256 printed at collection time for a five-run ZIP made with
`bundle.py --node`. Set BUNDLE to the ZIP path and DIGEST to its recorded
digest. The helper uses the Python standard library and runs offline.

```bash
python3 bin/lodgeit_report_feature.py "$BUNDLE" --sha256 "$DIGEST" \
  -o "$HOME/Downloads/lodgeit_paid_reports.feature"
```

It requires exactly one passing public, staged, quotes, paid-pass and
paid-notok record from the reviewed build. It checks the manifest, recorded
HTTP and payment deltas, unchanged retained mint invoice count, operator
snapshots, prices, payment proof flags and distinct report IDs. Each paid
run must show one payment and one redemption. The deliberate failure must
show a streamed HTTP 200 with a 400 footer, one failed step and one
`notok` execution. A digest lets you match the collected bytes. The
operator observations still come from the operator.

Run the generated file on the same independent runner. It only makes GET
requests to LodgeiT. It checks production identity, both run IDs and outcomes,
the intended assertion failure, directory entries and named file responses.
Keep it local unless the report identifiers are cleared for sharing.

## When fresh counter evidence is required

The native features check responses and metric names. The offline helper
checks recorded observations. For fresh before/after values, absence of the
mint authentication challenge and paired invoice counts, use the separate
1.7.9 verification kit in a quiet window. Do not run other probes concurrently.

```bash
cd ~/Downloads/lodgeit-179-checks
export LODGEIT_SHA=538a09689643e85dcb3a9edbbbbd9cb8ef795f9a
python3 verify.py staged --node
```

Follow the two snapshot prompts. For independent quote arithmetic and
invoice matching, use `python3 verify.py quotes` instead of the optional
quote feature. It also creates two unpaid invoices. Keep new collections in
a fresh kit directory so duplicate modes cannot enter a five-run ZIP.
