Prefix: STA
Next: 162

Production measurements quoted below are dated evidence, not a fresh account audit. Work in other repositories and owner acceptance remain open unless explicitly verified.

### STA-160 · P2 · Threadripper being down can go unnoticed for hours

- **Area:** Operations · Alerting
- **Where:** .github/workflows/outside-watch.yml; docs/operations.md#watch-from-outside-threadripper
- **Problem:** Stuff's registry watch, a cron job on Threadripper, now starts the outside watch within minutes when a public registry read fails. It stops with Threadripper, its network or its cron, and then only GitHub's schedule is left. That schedule asks for a run at 7, 22, 37 and 52 minutes past each hour, but from 2026-12-22 15:10 to 2026-12-23 10:59 UTC GitHub started three, at 23:35, 03:37 and 10:58, where about 80 were due. The probe, the issue it opens, the failed run and the automatic close all work: a manual run on 2026-12-22 opened #124 and the next one closed it.
- **Recommendation:** Find a second caller that keeps time, does not depend on Threadripper and can reach `api.github.com`, and have it call `workflow_dispatch` every 15 minutes. The `boxes` VM, recommended here before, cannot: it has only IPv6 and GitHub's API has no IPv6 address (its request timed out on 2026-12-23). A Cloudflare Worker cron trigger is a candidate that is not yet tried; it would share the account's free daily requests and miss a Cloudflare outage. The caller needs a fine-grained token with only Actions write access to this repository, which the owner must create. Keep the probe and the issue in the workflow, and GitHub's schedule as the backup. Accept with 24 hours in which no two runs start more than 20 minutes apart.
- **Fix with:** none
- **Effort:** S

### STA-161 · P2 · The observer's public registry probes do not take the public path

- **Area:** Operations · Observer
- **Where:** deploy/observer/stuff-content.json; deploy/observer/observer.mjs (`contentCheck`); docs/openorange.md#independent-observer
- **Problem:** The 14 content targets with `"path": "public"` set no `resolve` address, so the observer uses the host's resolver. Since 2026-12-21 Threadripper's `/etc/hosts` sends the Stuff names to its tailnet address `100.98.145.91`. On 2026-12-23 an unpinned request from that host connected there and got no `cf-ray` header, while a pinned one reached Cloudflare. The public targets therefore repeat the 14 `direct` ones, and `content.jsonl` records them as `public`: a Cloudflare or tunnel outage would look healthy. The `crates`, `npm`, `pypi` and `mirror` checks in `--http` have the same fault.
- **Recommendation:** Choose one. (1) Look the addresses up at a public resolver and pin them, and fail an answer without `cf-ray`; Cloudflare can change the addresses, so do not write them into the file. Lengthen the interval in the same change. At 15 seconds the 12 targets under 256 KiB would send 69,120 requests a day through the `stuff-failover` Worker, whose free quota is 100,000 for the whole account; the other two add 576 and the `--http` checks 5,760. All 14 every five minutes send 4,032. (2) Drop the public targets, or label them `direct`, and leave the public path to Stuff's registry watch and the outside watch. Until then, do not read `public` rows since 2026-12-21 as evidence about Cloudflare or the tunnel. These figures come from the configuration and measured body sizes, not from Cloudflare's own count.
- **Fix with:** none
- **Effort:** S

### STA-128 · P2 · Qualify observation overhead on the prepared tenfold fixture

- **Area:** Performance
- **Where:** docs/roadmap.md#campaign-performance (W4/P7); bench/results/2026-11-17-observation-overhead/README.md; bench/results/2026-11-17-term-fence-diagnosis/README.md
- **Problem:** The tenfold fixture has 203,950 verified events. The first full overhead study aborted in the disabled round after two incomplete browser journeys. The failures followed the two slowest retained uncached reads, and the old probe omitted the failure phase. Bounded diagnostics did not reproduce the failures. Delivery-counter isolation and the 38.8 percent CPU reduction in the canonical insertion batching experiment have component evidence only. P7 remains unqualified. The separate P9 recovery cohort stopped when its tenth Engine TERM exited 1. The original lease-fence trigger remains unproven.
- **Recommendation:** Classify the original browser failure using the retained evidence. Preserve the frozen corpus, failed depot and consumed allowances for preparation and W4. For any authorized follow-up comparison, reuse the prepared fixture and run five interleaved enabled/disabled pairs with representative ingestion and ten real dashboard clients. Measure Stats and Engine CPU separately. Require less than 3 percent CPU and 5 percent latency overhead and events queryable within 5 seconds at p95. Verify exact outputs and collector-failure parity, retain failed outcomes, and report inconclusive when same-variant spread exceeds either overhead threshold.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-154 · P2 · Registered services lack the identity and health that diagnosis needs

- **Area:** Operations · Service registry
- **Where:** service registrations; docs/integration.md (sections 4 and 9)
- **Problem:** On 2026-12-19, of 15 registered services (10 since the five retired `oo-*` registrations were removed that day), 8 had no deployment marker (Stats among them, so `verify --service stats` exits 4), 7 had no health URL, 5 answered HTTP 200 with a body Stats rejects and so read as down, and 2 reported a cgroup. No read exposes the producer package version, so a stale producer cannot be found.
- **Recommendation:** Mark each Stats activation from its deploy, and correct the five health bodies in their own repositories. Acceptance: `statsctl service check` exits 0 for every service kept.
- **Progress (2026-12-20):** `deploy/native/deploy.sh` now marks each Stats deploy (#106); the first marker lands with the next deploy, using the `stats` deploy token rotated into its default `~/.config/stats/services/stats.json` (no token was on the host before). Stats' health URL is now the in-guest `http://127.0.0.1:8080/health`, which answers ok. discover (joshuarli/discover#81, Artists and Wine) and nanoshop (joshuarli/nanoshop#16) answer the health contract on merged main and take effect at their next deploys. smolrunners-macos records a marker at its next observer deploy (the documented deploy now ends with `statsctl deploy mark`, joshuarli/niceforge `0256c1de`). `agentctl` and `agentctl-node` were decommissioned and, with the owner's approval, deleted by the coordinator with `service token revoke` on 2026-12-20.
- **Reconciliation (2026-12-21, read-only, 00:00–00:05 UTC against `stats-node-5ca0b420ddce`):** `statsctl services`, then `service check`, `service deployments` and `service inspect` with `--json` for each service, `services usage --window 1h|24h|7d`, and each health URL's body. Eight services are registered. `agentctl` and `agentctl-node` answer 404 `not_found`, so they are no longer registered (the coordinator revoked them on 2026-12-20 with owner approval); nothing remains to revoke. Each latest marker names the release that the service reports in its own health body. For `tansu` the host's `/opt/tansu/current` agrees, and for `stats` the deploy record does. No read exposes a producer package version for any service.

  | Service | Check exit | Latest marker (= deployed) | Health URL | Probe | cgroup (7d) |
  | --- | --- | --- | --- | --- | --- |
  | stats | 0 | `stats-node-5ca0b420ddce`, 2026-12-20 23:00 | in-guest `/health` | up | yes |
  | stuff | 0 | `native-db5c4ad01313`, 2026-11-30 | `stuff.…/healthz` | up | no (no unit) |
  | tansu | 0 | `448545ccf0df`, 2026-12-19 09:24 | `tansu.…/healthz` | up | no (unit `openrc.tansu` named) |
  | smolrunners-macos | 5 | none; runs `1907a51dfcda` | tailnet `:8788/health` | up | no (unit named) |
  | discover | 7 | `474aa21f680b`, 2026-12-19 08:47 | `hq.…/healthz` | down: 200, invalid body | no |
  | discover-preview | 7 | `49e06adfb352`, 2026-12-19 08:47 | `hq-preview.…/healthz` | down: 200, invalid body | no |
  | discover-wine | 7 | `49e06adfb352`, 2026-12-19 08:47 | `wine.…/healthz` | down: 200, invalid body | no |
  | nanoshop | 7 | `59e87fb2b4e3`, 2026-12-19 08:47 | `shop.…/healthz` | down: 200, invalid body | no |

  The four down services serve the pre-contract `{ok, release}` body. Their deployed releases are commits from 2026-12-12, before the health fixes merged on 2026-12-20 (discover #81, nanoshop #16). Their markers are the evacuation re-marks of those releases.
- **Progress (2026-12-21, branch `feat/sta-154-cgroup-producer-version`):** both engineering items are done in the PR and need a Stats deploy to reach production.
  - **cgroup.** The collector is correct: `unit_cgroup("openrc.tansu")` is `/sys/fs/cgroup/openrc.tansu`, which exists on Threadripper and is world-readable with `cpu.stat`, `memory.current` and `io.stat`. The miss is configuration. A registered `unit` is display metadata; a host reports only the `services` in its own agent config, matched by `name`. Threadripper's newest sample (`/api/v1/hosts/HOST/latest`, read-only) lists `niceforge-forge` and `agentctl-node` (both unavailable) and `stats`, not `tansu`. An unlisted service left no rollup, so every read said "no cgroup data" whatever the cause. `smolrunners-macos` is registered on Threadripper with unit `smolrunners-macos`, which is not a cgroup unit (use `openrc.NAME`, `NAME.service`, `NAME.scope` or `NAME.slice`); its observer runs as OpenRC service `smolrunners-macos` on Threadripper (cgroup `openrc.smolrunners-macos` exists) and watches macOS runners. `services usage` and `service inspect` now give each service's reason per host: `reported`, `not_listed` (naming the entry to add), `unavailable`, `invalid_unit`, `not_applicable` (the host agent has no cgroup hierarchy, as on macOS), `no_host` (the service has no host), `stale` (the host's newest sample is older than the 45 s online window, so it gives no reason), `no_sample` (that sample could not be read) or `no_usage_read` (the service's usage read failed). Against production `tansu` reads `not_listed` and `smolrunners-macos` `invalid_unit`. No macOS-specific code was added.
  - **Producer version.** Both producers (0.4.0) send `producer: { name, version }` in every batch. The receiver stores each package version per service (last seen, 7 days, at most 16; the higher version first on a tie) and serves `GET /api/observe/SERVICE/external/producers`; `service inspect` prints the newest package and other versions seen, or `unknown` for a producer that omits it. Older producers are accepted unchanged. A receiver older than this change rejects a 0.4.0 producer's batches, so deploy the receiver before adopting 0.4.0. `service check` is unchanged: a stale producer needs a reference version, which nothing defines yet.
- **Remains:** redeploy discover (all three sites) and nanoshop through their own workflows so that their checks exit 0. Deploy the smolrunners observer so it records its first marker. Owner actions for cgroup data, in the host agent config `/etc/stats/agent.json` (an iac secret): add `{"name":"tansu","unit":"openrc.tansu"}`, drop the decommissioned `agentctl-node`, and for `smolrunners-macos` either list `openrc.smolrunners-macos` and register that unit or leave it unlisted; `stuff` is registered without a unit while its host lists `stuff-publisher` and `stuff-reader-a`/`-b`, so those names need a decision. Deploy Stats with this change, then publish `@stats/producer` and `stats-producer` 0.4.0 (`statsctl init` already names 0.4.0) and move services to them. Acceptance is not met: 3 of 8 checks exit 0.
- **Fix with:** none
- **Effort:** M

### STA-156 · P2 · Issue counts and first-seen come from retained occurrences

- **Area:** Observe · Issues
- **Where:** `cloudflare/src/observe/core/store.ts` (issue reads use `COUNT(*)` and `MIN(observed_at)` over `observe_occurrences`); `MAX_RETAINED_OCCURRENCES` in `cloudflare/src/observe/core/limits.ts`
- **Problem:** Occurrences are capped at 20,000 per service and the oldest are evicted. Issue reads count only the rows that remain. In Stuff's 2026-12-19 outage the only issue reported 20,000 occurrences, first seen at 23:23:11 UTC. The minute rollups hold 118,862 failures, starting at 20:16. An agent that trusted the issue would place the onset 3 h 7 min late and count about a sixth of the failures ([investigation](docs/roadmap.md#sig-3-production-investigation-stuffs-registry-outage-2026-12-21)).
- **Recommendation:** Keep an exact count and first and last seen per issue, updated at ingest and independent of occurrence retention. Report how many occurrences are retained beside the count. Test with an issue that passes the cap: the count and the onset stay exact.
- **Progress (2026-12-21, branch `feat/sta-156-issue-counts`):** `observe_issues` now holds `occurrence_total`, `first_seen_at`, `last_seen_at` and `counts_exact`, updated in the ingest transaction, with one write per issue per batch. Reads return `occurrences` (lifetime), `retainedOccurrences`, `countExact`, `firstAtMs` and `lastAtMs`; `observe issues` prints count, retained, first seen and last seen. A propagated copy absorbed into a stacked occurrence is subtracted. Existing issues are backfilled from the occurrences retained at the upgrade and read `countExact: false` (`>=` in the CLI): their counts and onsets are lower bounds, because evicted rows cannot be recovered. For the 2026-12-19 outage issue that means the onset stays 23:23:11 until it ends and a new row starts. The columns change the `observe_issues` definition, so a backup from before this release does not import into it ([backup note](docs/openorange.md#back-up-and-restore)); take an export before the first start. Not changed: `firstVersion`, `lastVersion` and `versions` still come from retained occurrences, and rollout impact (`newIssues`, `regressions`) still counts within the retention window. The test passes 21,000 occurrences of one issue through the cap and keeps the exact count and onset.
- **Fix with:** SIG-4
- **Effort:** M

### STA-157 · P2 · Incident reads cannot show probe history or an exact past window

- **Area:** Operations · CLI · Service registry
- **Where:** `service_probe_results` (one row per service), `cloudflare/src/cli/commands/observe.ts` (`observe application` takes only `--window` ending now)
- **Problem:** Stats keeps only each service's latest probe result. Whether `stuff`'s health URL failed during the 2026-12-19 outage, the 1027 quota exhaustion or the ctrs outage cannot be established afterwards, and `service check` reads ok today. `observe application` covers only a trailing window and returns no buckets, so finding an incident's first and last minute took a `curl` of `/external/telemetry/summary` with exact bounds.
- **Recommendation:** Keep probe state transitions (time, state, HTTP status, reason) for the 7-day observe retention, and expose them in `service check` or a bounded history read. Add `--from`/`--to` to `observe application`, rejecting windows beyond retention, and include the minute buckets. Test a down-then-up transition and an exact two-hour window against fixtures.
- **Progress (2026-12-21, branch `feat/sta-157-probe-history`):** probe state changes (time, status, HTTP status, reason) are kept in `service_probe_transitions` for 7 days, at most 200 per service, and `service check` prints them (`GET /api/v1/services/NAME/health/transitions`). History starts when a server first probes after the upgrade; the installation export gains a table, so take an export before the first start. `observe application` takes `--from`/`--to` (epoch milliseconds or ISO 8601 UTC; refused beyond the 7-day retention, in the future, or with `--window`; narrowed to whole minutes) and returns `payload.buckets`, the non-empty rollup buckets (at least one minute each: one minute for windows up to two hours, wider beyond, at most 120 buckets). `service check` also reports an ongoing incident with its onset, or a silent producer (2026-12-22, branch `feat/sig-5-ongoing-incident`). The onboarding test's `service check` read no longer races the minute probe: it runs right after create and waits out a boundary less than 10 s away.
- **Fix with:** SIG-4
- **Effort:** M

### STA-130 · P3 · Deliver observer alerts

- **Area:** Operations
- **Where:** deploy/observer/observer.mjs; docs/openorange.md#independent-observer
- **Problem:** The observer on Threadripper's host records alert transitions with `delivery: unconfigured`, so a sustained health, host or ingest failure sends no alert. The VM crash watchdog can restart the production writer guest. The owner accepted that a Threadripper outage stops both the writer and the observer, and deferred alert delivery on 2026-11-21. Progress (2026-12-22, branch `feat/sig-5-ongoing-incident`): with `--incident-services` the observer also records `incident:NAME` and `silent:NAME` transitions from `service check`, still `delivery: unconfigured`; deployed 2026-12-22 with `--incident-services stuff,stats`. The incident semantics branch adds `cancelling:NAME` locally, also unconfigured and undeployed. Delivery remains.
- **Recommendation:** When the owner names a destination, deliver each outbox transition durably with retry, keeping the token out of argv. A hosted dead-man check would also cover a Threadripper outage.
- **Fix with:** error-model
- **Effort:** S

### STA-137 · P3 · Typecheck the canary and qualification harness

- **Area:** qualification harness
- **Where:** deploy/orange/tsconfig.json (`include`); deploy/orange/canary/*.mts; deploy/orange/qualification/promotion.mts; docs/testing.md (runtime artifact qualification)
- **Problem:** The OpenOrange harness remains in use for local runtime qualification. Its NodeNext tsconfig includes `qualification/manifest.mts` and `qualification/identity.mts` but omits the canary modules and `promotion.mts`. The November 22 probe reported eight harness diagnostics involving session narrowing, spawn overloads, a digest type, typed arrays and collector-child typing. It also reported four module-resolution diagnostics in imported history-frame code. The recovery header defect from that probe was fixed in `e8e4d4c`.
- **Recommendation:** Re-run the expanded typecheck to refresh the diagnostics. Resolve any conflicts between the deploy harness and the imported Cloudflare modules, include the canary and promotion modules in the checked project, and fix the resulting errors while preserving harness behavior.
- **Fix with:** typing-audit
- **Effort:** M

### STA-142 · P3 · Design per-service disk usage

- **Area:** Agent · Protocol · Design
- **Where:** [RFC](docs/rfc/STA-142-service-disk-usage.md); agent/src/config.rs (`services`); docs/protocol.md
- **Problem:** Stats reports disk usage per mounted filesystem only, so space a service uses on a shared filesystem cannot be attributed to it; Stuff's 20 GB had to be measured by hand. A periodic walk was rejected because its cost grows with file count.
- **Recommendation:** Decide among project quotas, per-service volumes, filesystem accounting, change-event accounting and service-reported usage as laid out in the RFC, then implement the chosen mechanism with its protocol change.
- **Fix with:** architect
- **Effort:** L

### STA-143 · P3 · Report combined Stuff service resource usage

- **Area:** Operations · Hosts
- **Where:** agent/src/config.rs (`ServiceConfig`, `resolve_services`); [Stuff guest unit inventory](https://github.com/laputa-systems/stuff/blob/9e4cfa3d377c0a1db0e7506b04057f91b42f8ad2/docs/evidence/native-host-observation-20261205.md)
- **Problem:** The Stuff guest runs `stuff-native.reader-a`, `stuff-native.reader-b` and `stuff-native.publisher` as separate OpenRC units. Stats records a separate resource series for each. The agent maps each configured service to one cgroup, so it cannot report those three units as a single series.
- **Recommendation:** Use a shared parent cgroup or support multiple units per service.
- **Fix with:** none
- **Effort:** M

### STA-159 · P3 · Producers do not carry the root's sampling decision across services

- **Area:** Producers · Tracing
- **Where:** producer package (sampling, trace API); Stuff reader to publisher hop (laputa-systems/stuff crates/stuff-worker)
- **Problem:** The keep decision is a hash of the trace id against each service's own rate. Same id and same rate agree, but a downstream service with a different rate does not inherit the root's decision: offline with a child at 5%, only 19.8% of kept traces were whole (#113). Stuff passes no trace context at all, so each process samples by counter. The #109 item "downstream services honor the propagated root sampling decision" is false today.
- **Recommendation:** Carry the root's keep decision (the W3C `sampled` flag) in the producer API and honor it downstream; then have Stuff's reader parse or create `traceparent`, forward it to the publisher and pass `trace`. Acceptance: the offline two-producer test keeps whole traces at unequal rates.
- **Progress (2026-12-21, branch `feat/sta-159-root-sampling`):** both producers (folded into the unpublished 0.4.0) take the root's decision: `trace.sampled` (`Trace.sampled` in Rust) read with `traceFlagsSampled`/`trace_flags_sampled`, sent by a root with `sampledTraceFlags`/`sampled_trace_flags` from `producer.sampled(operation, traceId)`, which reuses the root's configured rate. Downstream, an operation with a configured rate keeps or drops its success detail as the root decided; a root without `sampled` decides by its own rate, and the wire is unchanged. Offline, a 100%/5%, 5%/100%, 1%/50%, 50%/1% and 10%/10% pair keep identical traces over 1,000 (Rust) and 6,000 (TypeScript) traces (`cloudflare/test/producer/root-sampling.test.ts`, `packages/stats-producer/tests/producer.rs`, vectors in `fixtures/observe-ingest/root-sampling.json`). Stats' own server does not adopt the bit: its browser client sends flags `00` on every read. A service at the edge of untrusted callers must stay a root (an external `-01` forces 100% retention).
- **Remains (Stuff, not touched here):** in laputa-systems/stuff `crates/stuff-worker`, have the reader parse or create `traceparent` (the root decides with `trace_sampled` at its `registry.request` rate and sends `sampled_trace_flags`), forward it to the publisher, and have both pass `Trace` with `sampled` set from the incoming flags; this needs the producer release that carries this change.
- **Fix with:** none
- **Effort:** M

### STA-146 · P3 · Host history rebuilds and service reads repeatedly parse rollup payloads

- **Area:** Performance · History
- **Where:** cloudflare/src/core/installation/installation.ts (`historyBuilder`, out-of-order ingest, `GET /hosts/:id/services`); cloudflare/src/core/installation/service-resources.ts (`resourceWindow`)
- **Problem:** A 24h history rebuild within minute retention parses the full one-minute payloads. Late ingest can rebuild a closed minute and the minute that holds the following sample. `GET /hosts/:id/services` also parses whole payloads to read their `services` fields and has no ETag. It chooses minute or hour rollups from the requested window. On 2026-12-05, a 24h history rebuild took 28.2 ms of CPU over 200 runs (52 percent parsing, 8 percent GC). Median service reads over seven runs took 3.75 ms for 6h, 13.9 ms for 24h and 29.4 ms for 2d.
- **Recommendation:** Project only the `services` object for service reads. For history, reuse computed points for closed minutes and invalidate affected entries on minute rebuild, purge and alarm deletion. Acceptance includes warm/cold parity through late ingest, at least a 2x reduction in paired CPU measurements for the 24h history rebuild and service reads, and a passing `make cloudflare-test`.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-148 · P3 · Fleet and Host initial bundles carry the OS marks and the service and observe decoders

- **Area:** Performance · Frontend
- **Where:** cloudflare/src/client/components/OsLogo.tsx; cloudflare/src/client/pages/FleetPage.tsx and HostPage.tsx; cloudflare/src/client/api.ts; cloudflare/scripts/bench-bundle.mjs; docs/frontend-efficiency.md
- **Problem:** The 2026-12-05 build put the full `os-marks.ts` table (about 14 KB Brotli) and service and observe response decoders in the initial Fleet and Host graphs. Both routes render OS marks for hosts with OS data, and Host has an inline Services panel that uses service resource decoding. The shared modules bring the full mark set and feature-specific decoders into those graphs. The measured initial JavaScript was 94 KB Brotli for Fleet and 136 KB for Host.
- **Recommendation:** Load the marks each route uses and move feature-specific decoders to the code that reads their responses, including Host's Services panel. Acceptance requires `bench-bundle.mjs --compare` to show at least 5 percent fewer initial Brotli bytes on both routes and `make dashboard-test` to pass with unchanged goldens.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-149 · P3 · Agent uploads open a connection and write the request head in about 20 sends

- **Area:** Performance · Agent
- **Where:** agent/src/transport.rs; agent/Cargo.toml (`h12tiny-client-sync` 0.9.0); laputa-systems/smolith SMOL-31, SMOL-32
- **Problem:** After the idle polling fix the upload path is the agent's largest steady-state cost. Traced on 2026-12-05 in an alpine aarch64 container over plain TCP: each upload opens a new socket (the client sends `Connection: close`) and makes about 20 `sendto` and 23 `setsockopt` calls for a 266-byte body, 650 of the 3,312 syscalls in a 150 s run; over HTTPS each upload also pays a TLS handshake. Both behaviours live in `h12tiny-client-sync` and are filed there as SMOL-31 (request head written a token at a time) and SMOL-32 (no connection reuse).
- **Recommendation:** When a smolith release carries SMOL-31 or SMOL-32, bump `h12tiny-client-sync`, opt in to reuse if it is opt-in, and trace the daemon again. Acceptance: the same 150 s strace shows at most 3 `sendto` per upload and, with reuse, one socket for the run; `make agent-test` and `make agent-build` pass.
- **Fix with:** make-it-fast
- **Effort:** S

### STA-145 · P4 · Compare and display native runtime series

- **Area:** Metrics · Storage
- **Where:** cloudflare/src/metrics/store-core.ts (`nativeSeries`); cloudflare/src/cli/commands/native-series.ts; docs/roadmap.md#campaign-native-stats (NS4)
- **Problem:** The authenticated API and `statsctl native series` read stored families with exact release and process identity. NS4 accepted the deployed reader's attribution, correctness and rollback. Its paired startup and request CPU results were within the observed spread. The dashboard view and a controlled two-release comparison using the stored series remain open.
- **Recommendation:** Add the compact dashboard view, run one controlled improvement comparison with exact process identity, then decide whether to keep the families.
- **Fix with:** dead-code-archaeology
- **Effort:** S

### STA-150 · P4 · Infrastructure metrics ingest scans the scrape table on every write

- **Area:** Performance · Metrics
- **Where:** cloudflare/src/metrics/store-core.ts (`ingest`); deploy/orange/qualification/promotion.mts; docs/operations.md (production cutover)
- **Problem:** Metrics ingest runs `SELECT DISTINCT`, `count(*)` and an expiry delete ordered by unindexed `expires_at` against `metric_scrapes`, which retains up to 20,000 payload rows. The production guest collector was removed on 2026-11-26. The qualification harness still posts infrastructure batches and reads the results for its release evidence. The cost at the row cap is unmeasured.
- **Recommendation:** Check for other deployed writers and measure qualifying writes at the row cap before changing the schema. If the scans are material, remove them from the ingest path and demonstrate the improvement with a paired measurement. Retiring the path requires resolving the qualification consumer as well as any deployed writers.
- **Fix with:** dead-code-archaeology
- **Effort:** S

