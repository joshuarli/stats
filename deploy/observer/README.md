# Offline runner health projection

`runner-health.xsh` is an experimental offline projection of the runner health
response. It reads a synthetic JSON file and emits a JSON object containing the
HTTP status and body. It does not serve requests or run in production.

The input has `now` in monotonic milliseconds and `sample`, either null or an
object with `at` and `result`. The result must contain `ok`, `reason` (use an
empty string when absent), `pending`, `verified`, `disconnected`, `queued`,
`queued_by_lane`, and `stalled`. This normalized input is narrower than the
live observer's result: controller-only and missing fields need adaptation
before it can replace the server. Lane names in this replay are ASCII. XSH's
JSON parser rejects duplicate keys that JavaScript accepts. The projection
preserves lane insertion order in the GitHub detail.

Run the differential test from the repository root:

```sh
node --experimental-strip-types --test deploy/observer/runner-health.test.mts
```

The test supplies synthetic samples to both the XSH projection and the existing
JavaScript HTTP server. It covers stale and controller failures, degraded checks,
redaction, ordering and truncation. It does not exercise collection, queue scan
timing, webhook delivery, provisioning, or rollback. Those remain necessary
before changing the caller or retiring Node.
