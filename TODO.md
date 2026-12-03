Prefix: STA
Next: 146

Production measurements quoted below are dated evidence, not a fresh account audit. Work in other repositories and owner acceptance remain open unless explicitly verified.

### STA-128 · P2 · Measure observation overhead after the tenfold fixture is usable

- **Area:** Performance
- **Where:** docs/roadmap.md#campaign-performance W4; bench/results/2026-11-15-scale-prep-review/README.md; Stuff STUF-87
- **Problem:** STUF-87 is repaired in merged Stuff PR39. The single fresh preparation verifies all 203,950 events. The first full overhead study aborts in its disabled round after two incomplete browser journeys; a bounded full-length diagnostic does not reproduce them. Distinct per-variant documents fix independently demonstrated delivery-counter contamination. Profiled diagnostics preserve exact outcomes and zero delivery failures, but establish no overhead bound. Native canonical insertion batching passes five component pairs with full readback and reduces median whole-container CPU 38.8 percent; this is not P7 acceptance. Nine Engine-only recovery cycles pass before the tenth TERM exits 1; STUF-90 tracks the unproven lease-fence trigger. Preserve the failed depot and original attempt budgets. Current evidence and next conditions are in docs/roadmap.md#campaign-performance.
- **Recommendation:** The fresh tenfold fixture is prepared and its single preparation allowance is consumed; reuse it. Preserve failed state and the original campaign thresholds. Run five interleaved enabled/disabled rounds with representative ingestion and ten real dashboard clients, separating Stats CPU from Engine CPU. Require less than 3 percent CPU and 5 percent latency overhead, preserve failed outcomes, verify collector failure leaves application results unchanged, and report inconclusive when same-variant spread exceeds either threshold.
- **Fix with:** make-it-fast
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

### STA-145 · P4 · Compare and display native runtime series

- **Area:** Metrics · Storage
- **Where:** cloudflare/src/metrics/store-core.ts:54 (`nativeSeries`), cloudflare/src/metrics/catalog.ts (`nativeCatalog`)
- **Problem:** The authenticated native metrics API and statsctl native series read stored families with exact release and process identity. The dashboard and a controlled two-release comparison still lack those series.
- **Recommendation:** Add the compact dashboard view, run one controlled improvement comparison with exact process identity, then decide whether to keep the families.
- **Fix with:** dead-code-archaeology
- **Effort:** S

