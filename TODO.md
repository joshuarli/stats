Prefix: STA
Next: 155

Production measurements quoted below are dated evidence, not a fresh account audit. Work in other repositories and owner acceptance remain open unless explicitly verified.

### STA-153 · P1 · Reading one busy service's application events stalls all of Stats

- **Area:** Observability · Reliability
- **Where:** cloudflare/src/observe/core/store.ts (`summarizeExternalOperations`); cloudflare/src/cli/http.ts (`MAX_RETRIES`)
- **Problem:** `GET /api/observe/:service/external/operations` aggregates raw JSON payloads in one synchronous SQLite call on the only event loop. On 2026-12-19 at 20:23:52 UTC, `statsctl observe application --service stuff` at 24h and 7d timed out, each after three 15 s attempts, and unrelated reads took 15 to 46 s until 20:24:54. The CLI retries a timeout while the server may still be running the abandoned query, which lengthens the stall. The event count and database size behind it are unmeasured.
- **Recommendation:** Answer the route from the minute rollups (SIG-1A in the [roadmap](docs/roadmap.md#sig-1-contract-proposal)) and stop retrying timed-out reads. Until then do not run this command against `stuff`. Acceptance: a test shows the route reads no row of `observe_external_events`, and `test/cli/http.test.ts` shows one attempt after a timeout.
- **Fix with:** make-it-fast
- **Effort:** S

### STA-128 · P2 · Qualify observation overhead on the prepared tenfold fixture

- **Area:** Performance
- **Where:** docs/roadmap.md#campaign-performance (W4/P7); bench/results/2026-11-17-observation-overhead/README.md; bench/results/2026-11-17-term-fence-diagnosis/README.md
- **Problem:** The tenfold fixture has 203,950 verified events. The first full overhead study aborted in the disabled round after two incomplete browser journeys. The failures followed the two slowest retained uncached reads, and the old probe omitted the failure phase. Bounded diagnostics did not reproduce the failures. Delivery-counter isolation and the 38.8 percent CPU reduction in the canonical insertion batching experiment have component evidence only. P7 remains unqualified. The separate P9 recovery cohort stopped when its tenth Engine TERM exited 1. The original lease-fence trigger remains unproven.
- **Recommendation:** Classify the original browser failure using the retained evidence. Preserve the frozen corpus, failed depot and consumed allowances for preparation and W4. For any authorized follow-up comparison, reuse the prepared fixture and run five interleaved enabled/disabled pairs with representative ingestion and ten real dashboard clients. Measure Stats and Engine CPU separately. Require less than 3 percent CPU and 5 percent latency overhead and events queryable within 5 seconds at p95. Verify exact outputs and collector-failure parity, retain failed outcomes, and report inconclusive when same-variant spread exceeds either overhead threshold.
- **Fix with:** make-it-fast
- **Effort:** M

### STA-147 · P2 · External events have no row or byte cap, and one polled read stores three of them

- **Area:** Observability storage
- **Where:** cloudflare/src/node/application.ts (`recordInvocation`, `bodyCompletion`); cloudflare/src/observe/core/store.ts (`ingestExternal`, `cleanup`); cloudflare/src/observe/application/schema.ts; cloudflare/src/observe/core/limits.ts
- **Problem:** Every successful polled read stores `http.<method>.<route>`, `installation.request` and `http.response.body`, and every health-probe round stores an `installation.request` with duration 0. In the seven days to 2026-12-19 Stats stored 42,763 events about itself; 30,036 (70%) came from 10,012 `/api/v1/hosts` polls and about 10,080 (24%) from probe rounds. Events expire after seven days and have no other bound: the rate limit admits 15,360 a minute per service. A stored event costs about 1.7 KB, a third of it a covering index that holds a second copy of the payload.
- **Recommendation:** Land slices SIG-1A (caps, rollups that outlive evicted rows, no covering index) and SIG-1B (no child events for successful polled reads) of the [SIG-1 contract](docs/roadmap.md#sig-1-contract-proposal). The owner confirms the cap values, because a capped service keeps less than seven days of raw events.
- **Fix with:** architect
- **Effort:** M

### STA-152 · P2 · `statsctl native series` cannot read production

- **Area:** CLI · Metrics
- **Where:** cloudflare/src/metrics/http.ts (`/native`); cloudflare/src/cli/commands/native-series.ts (`decode`); cloudflare/src/cli/http.ts (`JSON_BODY_LIMIT`)
- **Problem:** The route answers `{ family, from, to, points }` and the decoder requires `fromMs` and `toMs`, so every response under the size limit fails with `invalid native series`. Larger windows exceed the 1 MiB body limit first, because each sample repeats its release identity. Database sizes, event-loop delay, telemetry drops and the running release are therefore unreadable from the CLI.
- **Recommendation:** Return `fromMs` and `toMs`, and send each distinct identity once. Acceptance: a test passes the real route's response through the CLI decoder, and a 24h window of 8,640 samples fits the limit.
- **Fix with:** root-cause
- **Effort:** S

### STA-154 · P2 · Registered services lack the identity and health that diagnosis needs

- **Area:** Operations · Service registry
- **Where:** service registrations; docs/integration.md (sections 4 and 9)
- **Problem:** On 2026-12-19, of 15 registered services, 8 had no deployment marker (Stats among them, so `verify --service stats` exits 4), 7 had no health URL, 5 answered HTTP 200 with a body Stats rejects and so read as down, and 2 reported a cgroup. No read exposes the producer package version, so a stale producer cannot be found.
- **Recommendation:** Mark each Stats activation from its deploy, correct the five health bodies in their own repositories, and decide whether to remove the five retired `oo-*` registrations. Removal revokes credentials and needs the owner. Acceptance: `statsctl service check` exits 0 for every service kept.
- **Fix with:** none
- **Effort:** M

### STA-130 · P3 · Deliver observer alerts

- **Area:** Operations
- **Where:** deploy/observer/observer.mjs; docs/openorange.md#independent-observer
- **Problem:** The observer on Threadripper's host records alert transitions with `delivery: unconfigured`, so a sustained health, host or ingest failure sends no alert. The VM crash watchdog can restart the production writer guest. The owner accepted that a Threadripper outage stops both the writer and the observer, and deferred alert delivery on 2026-11-21.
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

