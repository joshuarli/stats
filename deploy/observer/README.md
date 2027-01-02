# Replay runner observations offline

Use synthetic data in a scratch directory. These XSH modules can replay
observations without contacting GitHub or reading credentials.

`hosts-check.xsh` invokes `statsctl check hosts` with JSON output and a
60-second default deadline. In the XSH pairing tests, `check_xsh` takes
the runtime, CLI script and an explicit loopback HTTP origin. The check
requires a successful child exit and a JSON response containing a host
list. A readable report from a failing child remains available as evidence.
The replay limits the response to 65,536 UTF-16 code units.

`http-check.xsh` sends a GET to an explicit IPv4 loopback HTTP port on
the test host. A 2xx response succeeds as soon as its headers arrive. The
probe closes the stream without reading the body or following a redirect.
The caller can shorten the 15-second deadline. The production observer
still handles external URLs.

`tcp-check.xsh` connects only to an explicit port at `127.0.0.1` and
closes the connection without exchanging data. Its maximum deadline is ten
seconds. Tests compare silent, immediately closed and refused connections
with the Node observer on a caller-owned listener.

`runner-health.xsh` takes a monotonic timestamp `now` in milliseconds and a
`sample`. The sample can be null or an object with `at` and `result`.
The result requires `ok`. The optional fields include `reason`, `pending`,
`verified`, `disconnected`, `queued`, `queued_by_lane` and `stalled`.
An absent queue count means the observation omitted demand. An explicit null
means demand is unknown. The response preserves lane order in the GitHub
detail and reports missing observations and samples older than 30 seconds
as degraded.

`runner-queue.xsh` takes a `lane`, its runner `labels` and the recorded API
`pages`. Each page supplies the repository `repo`, request `path` and
`result`. The replay verifies pagination and applies the trusted workflow,
ref and runner filters before returning the pending jobs. It accepts UTC
timestamps ending in `Z`. It rejects other date forms accepted by JavaScript,
duplicate JSON keys, files over 4 MiB, more than 2,000 pages or more than
100 repositories.

`runner-check.xsh` fetches a runner health document with a two-second deadline
and 65,536-byte body cap, validates the policy, scheduler, GitHub session
and VM fields as Node, and optionally merges queue demand from a callback.
Unlike Node, it rejects duplicate JSON object keys as a controller failure;
Node keeps the last value.
Transport, content-type, policy validation and callback failures become the
controller unavailable result, except cancellation, which propagates. The
returned record exposes its Node-compatible sparse JSON as `wire`. Its
differential test uses loopback HTTP
fixtures for the Node `runnerCheck` control.

`incident.xsh` validates service names and interprets a captured incident
response. It returns ordered transitions for the existing outbox. An
unknown state leaves open conditions alone. The module never sends alerts.

Run `xsh deploy/observer/outbox.xsh -- DIR` to reconstruct open conditions
and pending runner deliveries from `alerts.jsonl` and
`runner-delivered.jsonl`. Missing journals count as empty. Each file must
be a regular file with at most 10,000 records and 4 MiB. The reader rejects
links, incomplete lines, duplicate keys and noncanonical delivery times.
Use UTC with milliseconds, for example `2024-02-29T23:59:59.999Z`.
Reconstruction leaves the journals unchanged.

`cycle.run_round` replays captured checks, space status and incidents with
a supplied clock. It writes local evidence and transitions. In tests,
`outbox_state.flush` accepts a sequence of delivery outcomes and writes a
receipt for each success up to the first failure. Reopening the directory
reconstructs the undelivered suffix. Neither helper sends alerts.

`evidence.xsh` appends a JSON line to a local journal and syncs both the file
and its containing directory. `append_rotating` checks free space before
modifying the journal, retains up to 12 rotated files by default and records
the preceding file's size and SHA-256 in the new journal. The tests use a
fixed clock to exercise repeated rotations in the same millisecond.

XSH sorts object keys and Node preserves insertion order. The rotation tests
compare checkpoint bytes and digests for records that serialize identically.
A separate test covers the case where the same values produce different
bytes. Keep Node as the production writer pending a shared record encoding.

Use `targets.xsh` to parse named HTTP and TCP targets or the content
checks from a captured configuration. It rejects carets in URL paths
because XSH and Node normalize them differently. `health.xsh` interprets
a captured Stats response. Supply a complete UTF-8 body of at most 4,096
bytes and use `null` if reading failed. Details use the same 256 UTF-16
code unit limit as Node. Duplicate JSON keys fail validation in XSH.

Use `content.xsh` to replay a captured response in order. Bound the capture
to 16 MiB and 65,536 chunks. Preserve the completion event, any read error,
the declared length and the ETag. Never truncate a response to fit the limit.
The replay checks the byte count and SHA-256 against the configured target.

Run the comparisons from the repository root with the pinned Node and XSH
executables on the path.

```sh
xsht test deploy/observer/tests
```

The tests use the JavaScript health server, runner checks, queue reader and
incident handler, outbox and journal writer as independent controls. Live
collection, scan timing, webhook delivery, provisioning and rollback still
require qualification before retiring Node.
