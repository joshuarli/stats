# Performance measurement

## Offline native soak analysis

Run `xsh bench/analyze-native-soak.xsh -- CAPTURE.jsonl --output REPORT.json`
on a completed `native-soak.py` capture. The input digest covers the exact
bytes. Output creation is exclusive. A successful analysis can still report
`blocked` or `fail`. Check the state and causes before interpreting the
six-hour warmup, RSS comparison, hourly actor and queue medians, or retained
counter deltas. A measured plateau with missing coverage stays blocked.

Run `cd bench && xsht test` to exercise the analyzer without a live deployment.
At migration, the full report and summary matched the Python version from
`131fdde5` on ten variants of its 1,441-record sample series, including an
incomplete run, RSS growth, increasing queues and actors, coverage gaps,
counter regression, restart, unavailable group, sequence gap and missing
coverage declaration. Compare parsed JSON because formatting differs.

## Native observation overhead

`observation-overhead.mjs` owns ten isolated agent-browser sessions. Each full
round performs 200 uncached selections and 200 cached selections per range,
with 1,024 concurrent ingested events drawn across the frozen operation mix.
The five disabled/enabled pairs retain browser errors, exact response digests,
Stats process CPU, Engine process CPU, memory and collector delivery counters.
Latency acceptance compares p95 separately for every range, retaining p50 and
p99 as well. A faster range cannot hide another range's regression.
CPU includes each measured process's stable descendant tree. Process replacement
invalidates the round. Collector and driver CPU share a separate accounting field.

The server compares complete browser responses with `application-reference.mjs`.
It also reads back every acknowledged ingestion event and checks duplicate,
conflicting and malformed batches. A final round injects HTTP 503 from the
collector and compares application outcomes with the disabled baseline.
Native actor selector discovery uses untimed 100% sampling, followed by a
new application process with the production 10% sampler before measurement.
CPU accounting includes a six-second export drain and the final producer flush.
Both hosts are gated before and after each measured round.

Run the native server in a dedicated Linux production-image container with
two CPUs, 3 GiB and an isolated internal network. Mount the repository sources
read-only and a protected disposable study directory at `/bench/study`.
The directory contains `engine/` and `fixture/` from the repaired private
runtime. The Engine configuration must use storage paths under that directory.
The server verifies binary and Worker digests before starting them:

```sh
node /source/bench/observation-overhead-server.mjs --root /bench/study --engine-sha256 SHA256
```

Forward the isolated container's ports 8787 and 8790 through SSH to Mac
loopback ports 18787 and 18790. Docker internal networks do not provide
published host ports. Use the container's actual inspected internal address
as the SSH forwarding destination. Never forward a production Engine port.
Copy the fixture authentication file to protected Mac scratch, then run:

```sh
node bench/observation-overhead.mjs --diagnostic --auth-file .work/tmp/fixture-auth.json --output .work/tmp/overhead-rehearsal.json
```

For source diagnosis, start the server with `--cpu-profile` and use a diagnostic
driver run. Node writes parent and Worker CPU profiles under the protected
study root. Profiling invalidates overhead timing acceptance. Each variant and
round opens a distinct document so browser delivery counters cannot carry over.

`native-scale-recovery.mjs` uses the same private server and authenticated
loopback control port. Run it with `--auth-file` and a new `--output` path only
within an authorized recovery cohort. It keeps the application alive through
ten Engine-only TERM/start cycles, requires exact canonical rows and unchanged
application process identities, gates each cycle and retains the first failure.
It temporarily fences objects only for snapshot export, then unfences them;
ordinary restart cycles are unfenced. Preserve a failed depot before reopening.
Snapshot cleanup begins before requesting the fence, so a lost fence response
still triggers restoration. Protected diagnostics retain both snapshot and
cleanup failures. Inspect maintenance state before reusing a failed fixture.
An existing fence is rejected and remains owned by its original operation.

Omit `--diagnostic` for the five-pair study only within its recorded allowance.
Both host timing gates must pass.
`--diagnostic-cycles 20` exercises a full-length diagnostic round while retaining
the diagnostic classification. It does not authorize another accepted study.
The Mac driver supplies authentication through a loopback streaming proxy on
port 18887. Credentials never enter browser arguments, assets or result files.
The SSH route remains explicit in results and does not establish ordinary
tailnet-ingress browser acceptance. The browser clock uses the imported corpus
anchor. Retention-clamped response windows remain explicit in each sample.

`prepare-observation-fixture.mjs` creates a fresh Engine, depot, credentials,
namespace and timestamped import from a protected template. It refuses an
existing destination and records the single 30-minute attempt. Run it only
within the recorded preparation allowance:

```sh
node /source/bench/prepare-observation-fixture.mjs --template /bench/template --root /bench/study --image stats:6cc06db247a3 --sha256 SHA256 --namespace stats-scale-sta128-RUN
```

Preserve failed state and receipts. The server owns its Engine, application and
collector resources. The Mac driver owns its proxy and browser sessions. Both
clean up on errors and termination signals. Host-owned containers and SSH
tunnels remain the caller's responsibility.

## Agent benchmark method

Run on a named Linux host only:

```sh
bench/bench.sh agent/dist/stats-x86_64-unknown-linux-musl 4 15000 .work/tmp/bench-idle.json
```

The agent's `--bench <iterations> <interval_ms>` mode samples without network,
reports collection latency, process user/system CPU, and max RSS, and exits.
`/usr/bin/time -v` records the process RSS ceiling; `perf stat` records cycles,
instructions, context switches, and page faults when available. Record the
kernel, CPU model, filesystem, capabilities, load, and interval with every run.

Compare with Node Exporter only on the same host and interval. Report median and
spread across repeated runs; never mix partial metric sets. Local numbers from a
development macOS host are not evidence. The agent's targets are
aspirations: at most 16 MiB steady RSS and under 0.1% of one logical CPU at 15 s
on an idle representative host.

## Recorded 2026-10-31

Host `oracle-free`: Ubuntu 24.04.4 LTS, kernel 6.17.0-1007-oracle, x86_64,
AMD EPYC 7551 (2 vCPU), ext4, about 1 GiB RAM, load 0.00-0.07 during the runs.
The telemetry service was stopped and the two tools ran interleaved: five runs
of four samples at 15 s, plus one agent run under `/usr/bin/time -v` and
`perf stat`. Node Exporter 1.12.1 used its default collectors, scraped four
times per run. Median [minimum-maximum]:

| Metric | Agent | Node Exporter |
| --- | --- | --- |
| CPU per sample | 0.93 ms [0.89-1.15] | 22.5 ms [15.0-32.5] |
| CPU over the run | 0.0082% [0.0079-0.0102] | 0.199% [0.133-0.288] |
| Max RSS | 1.70 MiB | 20.45 MiB [20.38-20.58] |

The agent's collection latency median was 0.92 ms [0.87-1.05]. The separate
perf run recorded 136.5 ms task-clock, 10,001,322 cycles, 6,011,430
instructions, 5 context switches, and 51 page faults over 45.14 s; `/usr/bin/time`
reported 1,124 KiB maximum RSS for that run. The event set did not include
syscalls, and the collection-only benchmark did not measure bytes sent. The
agent met both targets on this
host. Node Exporter's default collectors expose a broader metric set than the
agent's fixed groups, so this is a same-host, same-interval cost comparison,
not a like-for-like metric-set comparison. `threadripper` was not used because
its load average was above 5.5 on 32 CPUs; no performance claim is made for it.

## Dashboard load

The dashboard benchmark target was retired with the Cloudflare platform
migration; the recorded workload used `--runs 9 --cpu 4 --latency 100`. It
built the client, started the local preview, and loaded the fleet, host, and
project pages in Chromium under an emulated 1.6 Mbps / 150 ms link. It
reported medians for first paint, largest paint, content-ready, JS heap, DOM
nodes, listeners, and transferred bytes. `--runs`, `--latency`, `--down`, and
`--cpu` changed the workload.

The preview serves captured fixtures without the production cache headers or
the Worker's compression, so compare runs of the same build. The Worker serves
hashed `/assets/*` with `private, max-age=31536000, immutable`; a reload after
the first visit should transfer no bundle bytes.

## Ingest protocol

The ingest benchmark target and its `bench/ingest.sh` harness were retired with
the Cloudflare platform migration. The historical harness printed request and
acknowledgment bytes for the fixture workloads, the agent's encoder time and
allocations (`agent/examples/ingest_bench.rs`, release), the Worker's
complete decode-to-stored-string work, and end-to-end ingest through the
Worker and Durable Object in local workerd. Method, results, and limits are in
[`docs/binary-ingest.md`](../docs/binary-ingest.md).

## Ingest CPU

```sh
node --experimental-strip-types cloudflare/bench/ingest-cpu.ts
```

`cloudflare/bench/ingest-cpu.ts` sends two-sample `linux-normal` batches (200
warmup, then 2,000) through the real `InstallationCore` ingest on node:sqlite,
advancing the clock per batch, and reports CPU milliseconds per batch at p50,
p90, and p99. node:sqlite commits to a file synchronously, which Durable
Objects do not, so compare runs of this script with each other, not with
production CPU.

## Collection and project history

```sh
node --experimental-strip-types cloudflare/bench/collection.ts [small|production|heavy]...
node --experimental-strip-types cloudflare/bench/capture-collection.ts
```

`cloudflare/bench/collection.ts` runs the real collector and project store
in-process against node:sqlite. It replays one production collection
(`cloudflare/bench/fixtures/collection.json`, every analytics response for
the five production projects) and first seeds a week of history by replaying
the same window shifted back in 90-minute steps. It reports CPU
milliseconds for one collection into a new window, for a repeated collection
that changes nothing, and for the dashboard's project history read at 1h,
24h, and 7d. The tiers are `small` (the `stats` project), `production`
(all five), and `heavy` (ten copies of the five under new ids). The heavy
tier is where per-project work that grows with the project count shows up.

`capture-collection.ts` refreshes the fixture with `cf`. It replaces every
route path segment and D1 statement with a stable pseudonym of the same
shape, so route folding behaves as it does on the real labels and nothing
private reaches the public repository. Version segments such as `v1` stay
verbatim.

## Durable Object rows per ingest

```sh
pnpm --dir cloudflare run bench:workerd ingest-rows
```

`cloudflare/bench/ingest-rows.workerd.ts` ingests fixture batches into the
`Installation` object in local workerd and prints `writtenPerSample`, the
SQLite rows written per persisted sample from cursor totals. The count is
deterministic; it read 7.762 at `c85450f` and 7.254 at `1baf925`, once hourly rollups were deferred.

## Producer queue bound

```sh
node --experimental-strip-types bench/producer-queue.ts 1024
node --experimental-strip-types bench/producer-queue.ts 256
```

The first count is the pre-O1 default; the second is the current cap. The
script constructs the largest valid event (16 work keys, maximum label and id
lengths) and multiplies its encoded size by the queue count. The queue stores
parsed events, so this is the protocol-side bound, not a heap measurement.

Recorded 2026-11-06: one event is 1,512 bytes. 1,024 events is 1.477 MiB,
above the 1 MiB budget; 256 events is 0.369 MiB. Both producers cap the queue
at 256.

## Local stack counts

The `bench-local` target was retired with the Cloudflare platform migration.
Its `cloudflare/bench/local.ts` harness ran two fixed workloads against the
local stack and printed one JSON object per workload. Every value is a count,
so two runs
on the same revision print the same numbers and the host-load rules for timing
do not apply. Each object names its `revision`, whether the tree was `dirty`,
and the `miniflare` and `workerd` versions.

- `ingest` sends 40 warm-up batches and then 1,500 two-sample `linux-normal`
  batches to the `Installation` object, advancing its clock per batch the way
  the Durable Object rows bench does. `writtenPerSample` matches that bench:
  7.254.
- `collection` runs one S1 collection of the production registry through the
  offline `ANALYTICS_SQL` provider.

Each object's `provenance` maps every field to where its number comes from:

| Provenance | Meaning | Fields |
| --- | --- | --- |
| `local-measured` | Counted by the real code in local workerd: cursor totals, operation work, observe store writes, and file sizes on disk | rows read and written, statements, `metricRows`, `upstreamQueries`, response bytes, database growth, observation rows per invocation |
| `fixture-replay` | Fixed by the replayed fixture input | ingest `invocations`, `requestBytes` |
| `modeled` | Produced by the scenario model, not by Cloudflare | `analyticsRowsReturned` |

Database growth counts the Installation's SQLite file and its WAL, which
local workerd does not checkpoint, so it is not the size Cloudflare bills.
Nothing here measures CPU time. `cloudflare/test/local/bench.test.ts` checks
that two runs agree and that one planted SQL statement per ingest raises
`statements` by one per batch.

## Review work counts, 2026-11-12

These local probes exercised source revision `4f111c4` under Linux and Node
24.22.1, not the release pin of 26.13.1. They count repeated work and response
bytes; they do not measure production latency, throughput, billed rows or
savings. Findings and acceptance conditions are in [work/tickets](../work/tickets).

| Path | Input and observation | Ticket |
| --- | --- | --- |
| Producer batch selection | 64 valid events, public TypeScript `flush()` and an acknowledging fake transport: 65 batch serializations visit 2,144 event representations, including the final 64-event send; no drops | STA-117 |
| Project overview deployment history | Real SQLite-backed API and production decoder: 3 deployments/6 versions return 1,113 bytes; 1,000/2,000 return 344,983 bytes, with the same latest ID, time and title | STA-118 |
| Rollout timing distributions | Real `rolloutImpact` with synthetic grouped SQL rows: 100 distinct timing values cause 11,577 array-iterator steps; 1,000 cause 1,015,707, including helper iterations | STA-119 |
| External-event retention | 10,000 retained, unexpired events through real `cleanup`/`nextCleanupAt`: no deletions, correct next alarm, but the expiry count and nested minimum both scan retained rows | STA-120 |
| Cost ledger | Retained `stuff` 30-day capture, 406 route series and 720 rows: `buildLedger` makes 1,625 route `names()` calls and 166,866 route `cells()` calls | STA-121 |
| Full cost report | Same capture through `buildCostReport`, including plan-month histories: 4,264 route `names()` calls enumerate 1,731,184 names; 169,708 route `cells()` calls | STA-121 |
| Known deployment versions | Real `knownDeploymentVersions` with 2,000 stored versions parses 2,000 payloads to return IDs already present in a SQL column | STA-86 |

Reproduce the cost counters by loading `worker-30d.json`, `routes-30d.json` and
`r2-30d.json` from `cloudflare/test/ui/captures/stuff/` into `Table.from` using
the `tableView` helper in `cloudflare/test/support/history.ts`. Use the captured
Worker bounds as the current window, no previous histories, and those same
histories as the settled plan-month input. Count `Table.names()` calls and the
length of each returned list, and `Table.cells()` calls, separately by history
kind. Assert the captured 68,424 Worker requests and monthly projection
0.20705114667; these are fixture expectations, not a current account bill.
`planBill` alone makes only two Worker and three R2 cell lookups in this case.
Keep the cost parity and partial-coverage assertions when testing a cache.

For the deployment payload probe, use `openHarness` from
`cloudflare/test/node/support.ts`, seed the actual deployment/version tables
with fixed valid UUIDs and decreasing timestamps, and call
`GET /projects/demo/deployments` through `InstallationCore.fetch`. Each
deployment has one 100% version and null message; each version has a `tag-N`
label and null message. Decode with `decodeDeploymentHistory` and assert the
newest marker before counting UTF-8 response bytes.

For retention, seed valid external events within the seven-day window, call
the real store methods, and inspect `EXPLAIN QUERY PLAN` for their exact SQL.
The `(service, event_at)` index does not bound the global expiry count or
`MIN(MIN(received_at, event_at))`. Replaying those statements on the same schema
with Python SQLite at 10,000 and 100,000 rows produced approximately
50,000/500,000 VM steps for the count and 70,000/700,000 for the minimum
(progress callback every 100 steps). Those are SQLite instruction counts,
not Cloudflare row billing. Include index write/storage overhead when choosing
an alternative.

## Application-summary reads on Lisa

The [Lisa read results](results/2026-11-14-lisa-read-performance/README.md)
record captured-event HTTP replay, CPU, memory and Worker sizes for the native
application-summary query. The replay separates SQLite read cost from production
Rivet routing, queueing and disk latency.

## Local benchmark selection

The benchmark selection targets (`bench-list`, `bench`, and `bench-check`) were
retired with the Cloudflare platform migration. They listed the available
workloads and manual exclusions, ran the deterministic harness tests (Edit),
ran a captured collection replay (Change) with
`--tier change --name collection-small`, and checked its Node version, command
and fixture before running. Add `--dry-run` to print a selection without writing
a run. Select a
workload with `--name`, an area with `--area`, and exclude a workload with
`--skip`. Unknown or empty selections fail. `--tier scenario` includes the
local workerd, ingest and dashboard scenarios; these need their installed
build and browser prerequisites and may take minutes. Full requires explicit
`--tier full --full`; native and agent studies are listed as exclusions and
must be run separately on their named hosts under the instructions above.

The runner writes logs and a summary under `.work/tmp/bench-*`. The summary
records source revision, dirty state, platform, host readiness before and after,
workload exits, elapsed time, exclusions, artifact identities and resource use.
A workload has a ten-minute deadline and its process group is stopped on
timeout or interruption. Completion is not a performance verdict. Use the
paired and host-gated methods above for a performance claim.
The harness test run took about one second and the small collection replay a
few seconds on the busy macOS host; those are observations, not budgets. The
latter replays a captured collection, checks and reports rows and response
bytes, and reports process CPU; it is not Workerd or deployed Cloudflare CPU.

Before any run, `--check` and the runner verify each workload's artifacts and
refuse stale ones. Tracked fixtures, such as `fixtures/v2` and the collection
capture, must match `HEAD`, including untracked files under them. Installed
dependencies must match `pnpm-lock.yaml`. The dashboard needs the Chromium
build that the locked Playwright resolves. Each workload's tools must be on
`PATH`. The summary records the fixture's Git object, the lockfile's Git object
and the browser executable.

`bench/rusage.py` wraps every workload. It records user and system CPU, the
largest single-process RSS, and block input and output counts. These cover
the workload and every descendant whose parent waited for it. A process that
outlives its parent is excluded, for example the preview server that
The retired `dashboard-bench` runtime starts the preview server in the background. The wrapper adds no
sampling, so the elapsed time stays comparable to earlier runs.

`--attribute` makes a separate instrumented run. Every 500 ms it samples
the workload's process group with `ps`. It reports CPU and peak RSS for each
command, and the peak combined RSS of the group, including orphaned members.
Sampled CPU is a lower bound. It misses work after the last sample and
processes shorter than one interval. Linux `ps` reports whole seconds.
Do not compare elapsed time from an attributed run.

## Short-lived hosts

`short-lived-hosts.xsh` takes virtual machines through the life of a short-lived host: create, enroll with
`deploy/add-host.xsh` as `ephemeral`, observe, run a Boxes job, retire. It then checks that the host's history and
operations are still readable and that nothing was counted twice. The receiver is `local-receiver.ts`, with a new data
directory for each run. A machine has no network: only a port on this machine's loopback leads to its SSH, and the
receiver comes to it through that connection. Production is never contacted. At most three machines run at once.

It needs Linux with KVM, usr's VM modules, an image of the Boxes control host with the installer it was built with, and a
Boxes bundle. In the `iac` repository the `boxes` image and bundle targets make them, below `~/alpine`. Build the agent and the receiver's assets
first:

```sh
xsh tasks.xsh -- agent-build --agent-arch x86_64
pnpm install --frozen-lockfile && pnpm --dir cloudflare build:native
assets=cloudflare/.cloudflare/output/v0/workers/default/assets
mkdir -p $assets && cp -RL cloudflare/.cloudflare/native-assets/. $assets/
sh ~/alpine/images/.usr/host/alpine/vm/module.sh run $PWD/bench/short-lived-hosts.xsh $PWD $PWD/.work/tmp/short-lived IMAGE ~/alpine/store/ISO_SHA256 ~/alpine/bundles/boxes-COMMIT.tar
```

`IMAGE` is a directory of `~/alpine/images`, and its `manifest.json` names the installer as `iso_sha256`. The first run
unpacks the image and adds a throwaway key to an overlay of it, which later runs reuse. After a failure the files and logs
stay in the directory that the script names.

Without a scenario it runs all three; add a name to the command to run one.

| Scenario | What it shows |
| --- | --- |
| `identity` | A reboot keeps the host ID. A new machine with a dead one's name does not get its registration, and their histories stay apart. |
| `failures` | A host that never reports; a controller killed after each step of a life; a connection cut after the receiver stored the operations and before it answered; a killed machine with unsent operations; a revoked token. |
| `churn` | Three machines at once, twenty in turn with one name, and 300 registrations that are only made and retired. |

Give the reservation 3 GiB: `agent-admit --class agent --memory-max 3G -- sh ...`. `churn` is the longest, at about twenty minutes on a busy host.
