---
name: stats
description: Use to instrument a service with Stats telemetry and verify it on the local stack, or to investigate a failure or regression from Stats evidence with bounded read-only queries, then fix it and verify the deployment. Pairs with the usr stats-improve skill for performance work.
---

# Stats

Stats is the fleet's production evidence layer. This skill is the agent path for two jobs: onboard a
service, and investigate from evidence to a verified fix. It links the contracts instead of copying
them: [integration](../../../docs/integration.md), [operations](../../../docs/operations.md),
[testing](../../../docs/testing.md), the [TypeScript](../../../packages/producer/README.md),
[Rust](../../../packages/stats-producer/README.md) and [XSH](../../../packages/xsh-producer/README.md) producers. For a performance or cost win chosen from
metrics, use the usr `stats-improve` skill; this skill owns onboarding and incident evidence.

Run from the stats repository root; read its `AGENTS.md` first. Below, `statsctl` is
`node --experimental-strip-types cloudflare/src/cli/statsctl.ts` (or `pnpm --dir cloudflare -s statsctl`,
whose relative paths start in `cloudflare/`). `statsctl help workflow` and each command's `--help` are authoritative.

## Guardrails

- **Bounded reads only.** Always pass `--window` and `--json`. Read `payload.source`, `windows`,
  `warnings` and `payload.frames` before the numbers. `moreOperations`, `next` and a full `limit` mean
  the read is truncated; narrow the window, never loop it. Event reads take `limit` 1 to 5000: read the
  summary first. Reads cover whole minutes ending at the last completed minute.
- **Diagnostics never mutate.** Only `host retire`, `service create|update|token rotate|token revoke`, `deploy mark` and
  `backup *` change state, and only with the owner's authority for that environment. Never deploy, rotate
  credentials or resolve issues from an investigation. Tokens live in 0600 credential files, never in argv,
  logs or chat.
- **Know the origin.** `statsctl` defaults to production. For local work always set `STATS_URL` first.
  Do not read production data for onboarding. The `curl` reads below need `STATS_URL` set to the origin
  (production is `https://stats.17166969.xyz`, reachable only on the tailnet).
- **Absence of events is not absence of faults.** Producers sample detail, drop under pressure and restart.
  Trust `payload.frames` (exact counts and `gaps`), the producer's `stats().dropped`/`lastError`, host
  freshness and the health probe. Exit 5 is pending or insufficient data, never a pass.
- **Worker isolates send no interval frames** until isolate lifetime and delivery are qualified. Frames
  stay off there; never infer coverage from a Worker's events alone.

## Onboard a fresh service

1. Print the plan for your service and language. It makes no request and changes nothing.

```sh
statsctl init --service NAME --language typescript --workload long-lived
```

   `--language` is `typescript`, `rust` or `xsh`; `--workload` is `long-lived`, `short-lived` or `worker`. XSH fits only
   `short-lived`: copy and pin one file, register the service as `finite`, and follow the steps `init` prints. Steps 2, 3 and 5
   below are for the other two.
2. Choose per workload. Long-lived: `frames` on, and `sample` only for the one or two operations that
   dominate event volume (a rate from 0 to 1; there is no universal default; failures follow their own rule, the first 5 a minute
   per operation and code, then 1 in 100; counts stay exact). Short-lived: frames on, `shutdown()` must run so the final frame is sent. Worker: frames off.
   Operation, outcome and `errorCode` are fixed low-cardinality labels, never messages or input text.
   Serve the [health contract](../../../docs/integration.md#4-health-semantics).
3. Add producer v0.3.0 and the configuration `init` printed. Check
   [producer versions](../../../docs/integration.md#producer-versions) for what the registries serve.
4. **Verify locally.** The Node backend plus a loopback identity proxy is the offline stack that runs
   without workerd. It seeds one host and a health endpoint, and prints one JSON line.

```sh
node --experimental-strip-types cloudflare/test/support/local-node.ts --state .work/tmp/local-stats   # keep running; SIGTERM stops it
export STATS_URL=STATS_URL_FROM_READY_LINE STATSCTL_TARGET=node
statsctl service create --name NAME --host HOST_ID --health-url "HEALTH_URL?service=NAME" --credential-file .work/tmp/NAME.json
```

   Run the service, or the reference producer, against `ingestOrigin` with the ingest token from the
   credential file. The reference sends sampled events and frames, then shuts down:

```sh
node --experimental-strip-types cloudflare/test/support/example-producer.ts --service NAME --credential-file .work/tmp/NAME.json --endpoint INGEST_ORIGIN --release local1
```

   Wait for the next whole minute, then read. Good looks like this (from the recorded run):

```sh
statsctl observe application --service NAME --window 1h --json
curl -fsS "$STATS_URL/api/observe/NAME/external/telemetry/summary"
curl -fsS "$STATS_URL/api/observe/NAME/issues"
statsctl service check --service NAME --json
statsctl services usage --window 1h --json
```

   - `payload.source` is `application` and `provenance` is `application`: the service's own report, not CPU or billing.
   - `operations` holds sampled detail (50 `cart.view` events kept as 5); `payload.frames.operations` holds the
     exact counts (50) and `frames.totals` the lifetime totals. `frames.complete` is false with `gaps` naming
     what no frame covers, such as the minutes before the producer started.
   - `moreOperations: false` and `next: null` state that nothing was cut. A coded failure became one open issue
     with its occurrence count and release.
   - `service check` is exit 5 until the next probe and a marker exist, then `probe.state` is `up`. Its `transitions` list the probe's state changes of the last 7 days (time, status, HTTP status, reason; newest first) so a past outage can be dated, and is `null` when the origin predates them. An unknown service
     is exit 4 `not_found`. `services usage` shows `reported: false` and null CPU, never zero, without cgroup data, and its `cgroup.state` says why (`not_listed`, `unavailable`, `invalid_unit`, `not_applicable`, `no_host`, `stale` for a sample older than the online window, `no_sample`, `no_usage_read`). `service inspect` adds `producer` (package and version, or `unknown` for a producer that does not send it) and the same `cgroup` reason per host.
5. Deploy through the service's own authorized workflow. Then record the marker and verify:

```sh
statsctl deploy mark --service NAME --version RELEASE --token-file .work/credentials/NAME.json
statsctl service check --service NAME --json
statsctl verify --service NAME --deployment latest --policy POLICY.json --json
```

   Copy `bench/policies/service-example.json` and set `service`, commit the policy before deploying, and
   read the verdict table in `statsctl help workflow`. A fresh window reports `pending` (exit 5) until it settles.
   `insufficient-coverage` (exit 5) means producers were missing, so the release cannot be called unregressed: read `producerCoverage`.

## Investigate a failure or regression (read-only)

1. **Identify.** Start broad and bounded:

```sh
statsctl services usage --window 1h --json
statsctl service check --service NAME --json
statsctl observe application --service NAME --window 1h --json
```

   Read `payload.incident` from `service check` first. `state` is `incident` (exit 7): `operations` gives the
   `current` share, `baseline`, `threshold` and `sinceOnset.onsetMs`, so check the arithmetic and start step 2 there.
   `silent` (exit 5): a producer stopped sending frames without a final one; look for a crash, a dead host or a delivery
   failure. `insufficient-coverage` (exit 5): fewer producers report than the service expects; `coverage` lists the expected,
   reported and missing ones, and a clean read of the rest is not health. `idle` has heartbeats and no work, `stopped` ended cleanly, `unknown` names what coverage lacks in `gaps`.
   A service registered as `finite` never reads `silent`: `service check` exits 0 without a probe or marker and
   `payload.completeness` says to judge finished runs from their own receipts.
   Exit 0 does not mean the state is known. A failure at the edge never reaches the producer and is not detected here:
   check the service's external probe. [Rule and limits](../../../docs/integration.md#9-deployment-to-observation-correlation).
   Then look for failed counts by operation, a down probe, a stale host or incomplete `frames`.
2. **Bound the incident in time.** Pass an exact window of two hours or less, which returns one bucket a minute, and
   read when probes changed state over the same hours:

```sh
statsctl observe application --service NAME --from 2026-12-19T20:00:00Z --to 2026-12-19T22:00:00Z --json
statsctl service check --service NAME --json
```

   `--from` (inclusive) and `--to` (exclusive) take epoch milliseconds or ISO 8601 UTC ending in `Z`, need each
   other, exclude `--window`, are narrowed to whole minutes (`--from` up, `--to` down), and are refused when `--from` is older than the 7-day retention or `--to` is in the
   future. `payload.buckets` lists only the non-empty buckets (`atMs`, `events`, `failed`, `cancelled`, `status5xx`) for one
   `stepMs`; a longer window has at most 120 buckets, so wider `stepMs`. `service check` `transitions` lists the newest 200 probe state
   changes of the last 7 days, starting at the first probe after the upgrade. A missing bucket is a minute with no delivered event,
   not a minute without faults: compare it with host freshness and with an operation the service sends on a timer
   (Stuff's `stuff.native.runtime`) before calling it idle.
3. **Read evidence** for the suspect operation. Issues carry first and last release; occurrences and events carry
   trace ids; hosts and rollouts come from the registry:

```sh
curl -fsS "$STATS_URL/api/observe/NAME/issues"
curl -fsS "$STATS_URL/api/observe/NAME/issues/FINGERPRINT/occurrences?limit=20"
curl -fsS "$STATS_URL/api/observe/NAME/external?from=FROM_MS&to=TO_MS&limit=50"
statsctl check hosts --hosts HOSTNAME --json   # judged by the host's registered interval, or 2m without one
statsctl service deployments --service NAME --json
```

   The Cloudflare-project reads (`observe issues`, `traces`, `routes`, `rollouts`) exit 2 on a Node origin.
   Raw events are capped at 50,000 per service and occurrences at 20,000 per service, so for a busy service they
   cover only the last hours. An issue's `occurrences`, `firstAtMs` and `lastAtMs` cover every occurrence received
   since it began, and `retainedOccurrences` says how many are still stored; `countExact: false` (shown as `>=`) marks
   an issue that predates the counters, whose count is only a lower bound. Received is not failed: a sampling producer
   sends each operation and error code's first 5 failures a minute and then 1 in 100, so take the number of failures from
   the rollups in step 2, and cross-check the onset there.
4. **Locate the owning revision.** Join the issue's `firstVersion` to the marker with that `version`
   ([correlation](../../../docs/integration.md#9-deployment-to-observation-correlation)), then `git log` or
   `git bisect` the service repository between that marker and the previous one. A regression needs both
   windows covered by frames; otherwise say so. If that release served the same operation cleanly before the
   onset, the failure is not release-owned: look for a host boot, restart or edge change at the onset instead.
5. **Reproduce locally** with the offline stack above and the failing input. Write the failing test first in the
   service's repository, then fix.
6. **Deploy** through the service's authorized workflow, record the marker, and run
   `statsctl verify --service NAME --deployment latest --policy POLICY.json --json`. Service verification has no
   `--wait`: rerun it after the window settles. Report the verdict, its sample sizes and any pending or unavailable
   source; do not call pending a fix.

## Investigate Boxes work and compute hosts (read-only)

Boxes is a `finite` service: one event is one finished operation, sent from the host's own receipts.

1. **Hosts.** State, profile and what limited each machine; hosts retired in the window are included:

```sh
statsctl hosts --window 24h --json
```

2. **Workloads.** Group by `host`, `release`, `backend`, `operation` or `outcome`, and filter with `--host`, `--release`,
   `--backend`, `--operation` and `--outcome`. `--backend any` keeps jobs only:

```sh
statsctl observe application --service boxes --by outcome --backend any --window 24h --json
statsctl observe application --service boxes --by operation --outcome failed --window 24h --json
```

3. **Read the limits before the numbers**: `warnings`, `payload.values`, `payload.cannotKnow`. **Received is not run**:
   undelivered work is in no count. `boxes receipts ls` on the host shows what is pending, rejected or expired; `hostsWithoutEvents` does
   not prove that a host was idle. `durations.unknown` is lost work, never 0 ms. Boxes has no `timed_out`: a timeout inside a job
   is `failed`.
4. **Do not go further than the evidence.** Host levels beside a workload are correlated with the machine. Compare backends
   and releases by finished jobs, success and durations, and refuse a per-CPU or money figure.
   [Which command answers what](../../../docs/operations.md#what-the-compute-hosts-did).

Report: the window and command that chose the failure, the evidence read with its provenance and truncation, the
owning release, the test that reproduced it, the deployed marker, and the verdict.
