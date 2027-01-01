# Replay runner observations offline

Run the XSH programs on synthetic JSON files. Neither program contacts GitHub,
reads credentials or changes the production observer.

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

`evidence.xsh` appends a JSON line to a local journal and syncs both the file
and its containing directory. `append_rotating` checks free space before
modifying the journal, retains up to 12 rotated files by default and records
the preceding file's size and SHA-256 in the new journal. The tests use a
fixed clock to exercise repeated rotations in the same millisecond.

XSH sorts object keys and Node preserves insertion order. The rotation tests
compare checkpoint bytes and digests for records that serialize identically.
A separate test covers the case where the same values produce different
bytes. Keep Node as the production writer pending a shared record encoding.

Run the comparisons from the repository root with the pinned Node and XSH
executables on the path.

```sh
xsht test deploy/observer/tests
```

The tests use the JavaScript health server, runner checks, queue reader and
journal writer as independent controls. Live collection, scan timing, webhook delivery,
provisioning and rollback still require qualification before retiring Node.
