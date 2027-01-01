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

Run both comparisons from the repository root with the pinned Node and XSH
executables on the path.

```sh
node --experimental-strip-types --test deploy/observer/runner-health.test.mts deploy/observer/runner-queue.test.mts
```

The tests use the JavaScript health server, runner checks and queue reader as
independent controls. Live collection, scan timing, webhook delivery,
provisioning and rollback still require qualification before retiring Node.
