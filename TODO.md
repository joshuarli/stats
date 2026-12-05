Prefix: STA
Next: 152

Production measurements quoted below are dated evidence, not a fresh account audit. Work in other repositories and owner acceptance remain open unless explicitly verified.

### STA-128 · P2 · Measure observation overhead after the tenfold fixture is usable

- **Area:** Performance
- **Where:** docs/roadmap.md#campaign-performance W4; bench/results/2026-11-15-scale-prep-review/README.md; Stuff STUF-87
- **Problem:** STUF-87 is repaired in merged Stuff PR39. The single fresh preparation verifies all 203,950 events. The first full overhead study aborts in its disabled round after two incomplete browser journeys; a bounded full-length diagnostic does not reproduce them. Distinct per-variant documents fix independently demonstrated delivery-counter contamination. Profiled diagnostics preserve exact outcomes and zero delivery failures, but establish no overhead bound. Native canonical insertion batching passes five component pairs with full readback and reduces median whole-container CPU 38.8 percent; this is not P7 acceptance. Nine Engine-only recovery cycles pass before the tenth TERM exits 1; STUF-90 tracks the unproven lease-fence trigger. Preserve the failed depot and original attempt budgets. Current evidence and next conditions are in docs/roadmap.md#campaign-performance.
- **Recommendation:** The fresh tenfold fixture is prepared and its single preparation allowance is consumed; reuse it. Preserve failed state and the original campaign thresholds. Run five interleaved enabled/disabled rounds with representative ingestion and ten real dashboard clients, separating Stats CPU from Engine CPU. Require less than 3 percent CPU and 5 percent latency overhead, preserve failed outcomes, verify collector failure leaves application results unchanged, and report inconclusive when same-variant spread exceeds either threshold.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-147 · P2 · Self-observation stores three events per dashboard request for seven days with no row cap

- **Area:** Needs owner · Observability storage
- **Where:** cloudflare/src/node/application.ts (`capture`, `recordInvocation`, `recordOperation`, `bodyCompletion`); cloudflare/src/observe/core/store.ts (`ingestExternal`); cloudflare/src/observe/core/limits.ts (`RETENTION_MS`)
- **Problem:** Each non-excluded request to the Node backend records about three external events (`http.<method>.<route>`, `installation.request`, `http.response.body`) plus an operation event for history, each about 460 B of JSON repeating a `delivery` block. Measured on 2026-12-05 over 1,000 dashboard-shaped requests: 3,004 events and 4.84 MB by `dbstat`, about 1.6 KB per event with its covering index. External events are kept seven days and, unlike invocations and occurrences, have no row cap. By arithmetic, not a live measurement: one always-open fleet tab at about 9 requests per 15 s is about 14 MB an hour, 330 MB a day and 2.3 GB at the seven-day steady state.
- **Recommendation:** Owner decision, because it changes what the stats application page shows: stop recording `installation.request` and `http.response.body` for polled GET reads or sample them, keep raw self events for less than seven days since the rollup tables carry the summaries, and add a row cap for external events beside the existing caps. Acceptance: `test/node/self-observation.test.ts` pins the events one polled read records, a test shows the cap evicting oldest first, and the database size after 1,000 polled requests is measured again.
- **Fix with:** architect
- **Effort:** M

### STA-130 · P3 · Deliver observer alerts

- **Area:** Operations
- **Where:** deploy/observer/observer.mjs; docs/openorange.md#independent-observer
- **Problem:** The observer on Threadripper's host records alert transitions with `delivery: unconfigured`, so a sustained health, host or ingest failure reaches nobody. The VM crash watchdog (`673975b`) restarts the standby guest. The owner accepted that a Threadripper outage stops both the writer and the observer, and deferred alert delivery on 2026-11-21.
- **Recommendation:** When the owner names a destination, deliver each outbox transition durably with retry, keeping the token out of argv. A hosted dead-man check would also cover a Threadripper outage.
- **Fix with:** error-model
- **Effort:** S

### STA-137 · P3 · Typecheck the canary and qualification harness

- **Area:** qualification harness
- **Where:** deploy/orange/canary/*.mts, deploy/orange/qualification/promotion.mts, deploy/orange/tsconfig.json
- **Problem:** deploy/orange/tsconfig.json includes neither the canary modules nor promotion.mts, so type errors there go unnoticed. A probe including qualification/promotion.mts and canary/*.mts reports 8 errors in those files (evidence.mts: engineName on the narrowed session, a spawn overload, an unknown digest; fault-proxy.mts and workload.mts: Uint8Array<ArrayBufferLike> where ArrayBuffer is required; promotion.mts: a spawn overload and a never-typed collector child) and 4 in cloudflare/src/history-frame.ts, whose extensionless relative imports fail under the deploy tsconfig's NodeNext resolution. The misnamed gateway-secret header in recover() was fixed on 2026-11-22; it was the one live defect found.
- **Recommendation:** Choose how deploy/orange typechecks imported cloudflare sources (their own bundler-resolution project reference, or explicit extensions), then add the canary and qualification modules to the deploy/orange typecheck and repair the 8 harness errors without changing harness behaviour.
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
- **Where:** Stuff guest service cgroups and agent/src/config.rs
- **Problem:** Both guests report per-unit resource samples. Stuff has separate series for two readers and one publisher, with no combined service series.
- **Recommendation:** Use a shared parent cgroup or support multiple units per service.
- **Fix with:** none
- **Effort:** M

### STA-146 · P3 · The 24h history and the services endpoint parse every one-minute rollup on each read

- **Area:** Performance · History
- **Where:** cloudflare/src/core/installation/installation.ts (`historyBuilder` `rows.map(JSON.parse)`; `GET /hosts/:id/services`)
- **Problem:** A 24h window is the only range built from one-minute rollups, and each rebuild parses up to 1,440 payloads of about 1.9 KB although a rollup is immutable once its minute has passed and no late sample rebuilds it. Measured on 2026-12-05 (busy host, CPU time): 28.2 ms per 24h rebuild over 200 runs, 52 percent of it in the parse and 8 percent in GC; a live poll rebuilds every 15 s per host. `GET /hosts/:id/services` has no ETag and no cache and parses the same rollups whole to read their services: 3.75 ms for 6h, 13.9 ms for 24h, 29.4 ms for 2d (median of 7).
- **Recommendation:** For the services endpoint, read only the services object in SQL (`json_extract`) so the rest of each payload is never parsed. For history, keep computed points for closed minutes the way `RawRowCache` keeps raw rows, dropped when `rebuildMinute` rewrites a minute, on purge and on alarm deletion. Acceptance: a parity test shows a warm read equal to a cold one through a late sample that rewrites a closed minute; a paired CPU measurement shows the 24h rebuild and the services endpoint at least 2x cheaper; `make cloudflare-test`.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-148 · P3 · Fleet and Host initial bundles carry the OS marks and the service and observe decoders

- **Area:** Performance · Frontend
- **Where:** cloudflare/src/client/os-marks.ts; cloudflare/src/client/api.ts; cloudflare/scripts/bench-bundle.mjs; docs/frontend-efficiency.md
- **Problem:** On 2026-12-05 the production build put `os-marks.ts` (about 14 KB Brotli, about 17 percent of the Fleet route's JavaScript) and the service and observe response decoders in the initial graph of the Fleet and Host routes, which render neither until a mark is shown or a service page opens. The Node backend now compresses these assets (Fleet 307 KB raw is 94 KB Brotli, Host 434 KB is 136 KB), so this is what remains of the first-load transfer.
- **Recommendation:** Split the marks so a route loads only the marks its hosts use, or inline the few common ones and lazy-load the rest; move the service and observe decoders behind the routes that call them. Hold the result to the existing 5 percent floor in docs/frontend-efficiency.md. Acceptance: `bench-bundle.mjs --compare` shows the Fleet and Host initial Brotli bytes at least 5 percent lower and `make dashboard-test` passes with unchanged goldens.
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
- **Where:** cloudflare/src/metrics/store-core.ts:54 (`nativeSeries`), cloudflare/src/metrics/catalog.ts (`nativeCatalog`)
- **Problem:** The authenticated native metrics API and statsctl native series read stored families with exact release and process identity. The dashboard and a controlled two-release comparison still lack those series.
- **Recommendation:** Add the compact dashboard view, run one controlled improvement comparison with exact process identity, then decide whether to keep the families.
- **Fix with:** dead-code-archaeology
- **Effort:** S

### STA-150 · P4 · Infrastructure metrics ingest scans the scrape table on every write

- **Area:** Performance · Metrics
- **Where:** cloudflare/src/metrics/store-core.ts (`ingest`)
- **Problem:** Read on 2026-12-05 and not measured: each metrics ingest runs a `SELECT DISTINCT` over `metric_scrapes`, a `count(*)`, and a delete whose subquery orders by `expires_at` with no index, against a table capped at 20,000 WITHOUT ROWID rows that carry payloads. The only collector that writes it is the retired OpenOrange one, so the path is probably idle in production.
- **Recommendation:** Confirm whether any collector still writes `metric_scrapes`. If none does, delete the path under `delete`; if one does, measure a write at the cap and give the expiry delete an index or a watermark. Acceptance: either the path is gone with its tests, or a paired measurement shows the write no longer scans.
- **Fix with:** dead-code-archaeology
- **Effort:** S

### STA-151 · P4 · The statsctl help startup test fails under host load

- **Area:** Tests
- **Where:** cloudflare/test/cli/help.test.ts (`statsctl --help starts in at most 300 ms (median of 5)`)
- **Problem:** On 2026-12-05 with a load average of 64 on 18 cores the test measured a median of 808 ms inside `make cloudflare-test` and 360 ms run alone (335, 350, 360, 407, 484), on a branch that does not touch the CLI. A wall-clock bound in the unit suite fails the release gate on a busy developer host for a reason unrelated to the change.
- **Recommendation:** Bound what the test protects with a counter that load cannot move, such as the modules the help path imports (the neighbouring test already asserts it imports no UI module) or user CPU time of the child, and leave wall-clock startup to the perf gate. Acceptance: the test passes with the host deliberately loaded and still fails when the help path imports the dashboard client.
- **Fix with:** test-audit
- **Effort:** S

