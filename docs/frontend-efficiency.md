# Frontend efficiency and lifecycle

This is the measurement record for the completed frontend work through
`c4ede4a`, with a baseline at `576c99d`. Its timings and validation outcomes are
historical, not fresh results for every later commit. Current durable constraints
live in [architecture](architecture.md#dashboard), and remaining work lives in
[work/tickets](../work/tickets).

## Commands

Run these commands from the repository root with the pinned Node and pnpm versions:

```sh
make dashboard-bench BENCH_ARGS="--runs 5 --json --out .work/frontend-browser-baseline.json"
node cloudflare/scripts/bench-bundle.mjs --json --out .work/frontend-baseline.json
node cloudflare/scripts/bench-bundle.mjs --compare .work/frontend-baseline.json
PREVIEW_SCALE=large node cloudflare/scripts/bench-ui.mjs --runs 3 --json --retention 100 --out .work/frontend-retention.json
```

## Method and caveats

- `cloudflare/scripts/bench-bundle.mjs` inspects the built client assets in `cloudflare/.cloudflare/output/v0/workers/default/assets/assets/`, records raw, gzip (level 9 and level 6), and Brotli (quality 11 and quality 5) byte sizes per chunk, walks static and non-entry dynamic import graphs per route, and checks module markers (`uplot`, `projects-trends`, `project-signals`, `observe-issues`, `observe-requests`).
- `cloudflare/scripts/bench-ui.mjs` drives Chromium against `cloudflare/scripts/preview.mjs` under a 150 ms RTT, 1600 kbps downlink, 800 kbps uplink CDP network profile and records five-run medians for cold load and warm SPA navigation across seven route targets: `fleet`, `host`, `projects`, `project` (all collapsible sections closed), `services`, `service`, and `project-open` (`?open=errors,requests`).
- `cloudflare/scripts/preview.mjs` serves static assets without HTTP compression, so `jsBytes` and `cssBytes` in `bench-ui.mjs` reflect raw asset transfer sizes. Compare compressed bundle sizes with `bench-bundle.mjs`.
- Heap measurements call `HeapProfiler.collectGarbage` before `Runtime.getHeapUsage` and `Performance.getMetrics` to record `usedSize` (`heapUsedKb`), `backingStorageSize` (`heapBackingKb`), `Nodes`, `JSEventListeners`, `TaskDuration`, and `ScriptDuration`.
- Server-side Node response times in `previewNodeTimings` are local preview HTTP timings, not `workerd` or Cloudflare edge timings (`workerd` does not expose wall-clock timing inside the Worker execution context).

## Baseline at `576c99d` (F0a)

Environment: Apple Silicon macOS, Node `26.12.1`, Vite `8.3.5` (`pnpm --dir cloudflare build` client + SSR wall time: `139 ms`).

### Emitted chunks

| Chunk | Role | Raw (B) | Gzip-9 (B) | Brotli-11 (B) | Markers |
| --- | --- | ---: | ---: | ---: | --- |
| `index-DzdgVo1H.js` | `entry` | 95,975 | 40,075 | 34,615 | — |
| `ui-C1A3hv8E.js` | `modulepreload` | 63,446 | 24,445 | 22,014 | — |
| `effect-BV0kPjJe.js` | `modulepreload` | 47,105 | 15,396 | 13,835 | — |
| `ProjectPage-Dg9u4SZI.js` | `lazy` | 85,645 | 25,388 | 22,578 | `observe-issues`, `observe-requests`, `project-signals` |
| `shared-Rp-nYvJs.js` | `lazy` | 73,914 | 30,214 | 27,242 | `uplot` |
| `HostPage-CsZ3flOd.js` | `lazy` | 31,748 | 9,105 | 8,167 | — |
| `ledger-load-D9jsLdX3.js` | `lazy` | 24,943 | 7,851 | 7,182 | — |
| `Deployments-BGCNpSAZ.js` | `lazy` | 12,475 | 4,624 | 4,148 | — |
| `ProjectsPage-fqEFTSYV.js` | `lazy` | 10,815 | 3,800 | 3,429 | `projects-trends` |
| `ServicePage-CYL2vHDm.js` | `lazy` | 9,894 | 3,380 | 3,045 | — |
| `ServicesPage-BprpZ6PK.js` | `lazy` | 3,434 | 1,478 | 1,331 | — |
| `Info-DwfrGUyy.js` | `lazy` | 2,995 | 1,298 | 1,150 | — |
| `NotFoundPage-RZ2i1rAm.js` | `lazy` | 502 | 355 | 279 | — |
| `PageHeader-CSvtRoUB.js` | `lazy` | 405 | 264 | 226 | — |
| `DeploymentEvents-BLqzFkBP.js` | `lazy` | 64 | 81 | 67 | — |
| `index-CKgo0eI9.css` | `stylesheet` | 39,017 | 8,149 | 7,320 | — |
| `ProjectPage-9AdNqr7c.css` | `lazy` | 19,832 | 4,003 | 3,558 | — |
| `Deployments-CNU-YOjj.css` | `lazy` | 3,978 | 1,144 | 955 | — |
| `project-CMhgH885.css` | `lazy` | 2,370 | 770 | 648 | — |
| `services-Dnope6AL.css` | `lazy` | 1,646 | 637 | 502 | — |
| `shared-CnsZ1jie.css` | `lazy` | 1,644 | 690 | 545 | — |
| `projects-B3BmKXJ7.css` | `lazy` | 1,565 | 596 | 480 | — |
| **Total JS** | — | **463,360** | **167,754** | **149,308** | — |
| **Total CSS** | — | **70,052** | **15,989** | **14,008** | — |
| **Total all** | — | **533,412** | **183,743** | **163,316** | — |

### Initial route payload graph (`bench-bundle.mjs`)

| Route | JS Raw (B) | JS Gzip-9 (B) | JS Brotli-11 (B) | CSS Raw (B) | CSS Gzip-9 (B) | CSS Brotli-11 (B) | Markers in initial graph |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `fleet` | 206,526 | 79,916 | 70,464 | 39,017 | 8,149 | 7,320 | — |
| `host` | 315,652 | 120,878 | 107,316 | 40,661 | 8,839 | 7,865 | `uplot` |
| `projects` | 331,732 | 127,784 | 113,682 | 46,204 | 10,579 | 9,300 | `projects-trends`, `uplot` |
| `project` | 406,967 | 149,636 | 133,057 | 66,841 | 14,756 | 13,026 | `observe-issues`, `observe-requests`, `project-signals`, `uplot` |
| `projectOpen` | 406,967 | 149,636 | 133,057 | 66,841 | 14,756 | 13,026 | `observe-issues`, `observe-requests`, `project-signals`, `uplot` |
| `services` | 225,430 | 87,316 | 77,093 | 46,206 | 10,526 | 9,257 | — |
| `service` | 232,359 | 89,563 | 79,100 | 47,011 | 10,700 | 9,425 | — |

### Browser route baseline (`bench-ui.mjs`, 5-run medians, default 4-host / 5-project fixture)

| Route | Mode | FCP (ms) | LCP (ms) | Ready (ms) | JS (B) | CSS (B) | API (B) | Reqs (asset / json / history / observe) | Heap Used (KiB) | Backing (KiB) | DOM Nodes | Listeners | Task / Script (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| `fleet` | cold | 1,608 | 1,964 | 2,394.8 | 206,526 | 39,017 | 336,426 | 14 (`5 / 5 / 4 / 0`) | 4,242.3 | 535.2 | 1,253 | 50 | 80.2 / 15.8 |
| `fleet` | warm | — | — | 281.0 | 0 | 0 | 1,102 | 8 (`0 / 4 / 4 / 0`) | 4,701.8 | 554.9 | 2,250 | 73 | 23.4 / 2.3 |
| `host` | cold | 2,364 | 2,568 | 2,601.6 | 315,652 | 40,661 | 68,505 | 14 (`11 / 2 / 1 / 0`) | 5,505.1 | 382.8 | 1,828 | 217 | 132.2 / 26.0 |
| `host` | warm | — | — | 56.9 | 0 | 0 | 301 | 2 (`0 / 1 / 1 / 0`) | 6,677.6 | 712.9 | 4,078 | 315 | 60.2 / 6.4 |
| `projects` | cold | 2,484 | 2,660 | 3,146.4 | 331,732 | 46,204 | 119,246 | 33 (`14 / 4 / 15 / 0`) | 3,565.8 | 434.0 | 560 | 65 | 89.7 / 22.5 |
| `projects` | warm | — | — | 184.7 | 0 | 0 | 4,602 | 18 (`0 / 3 / 15 / 0`) | 4,807.2 | 765.9 | 2,166 | 105 | 29.0 / 4.7 |
| `project` | cold | 2,960 | 3,336 | 3,644.3 | 406,967 | 66,841 | 515,528 | 29 (`16 / 4 / 4 / 5`) | 4,497.5 | 877.9 | 990 | 88 | 91.0 / 27.8 |
| `project` | warm | — | — | 779.1 | 0 | 0 | 29,844 | 12 (`0 / 3 / 4 / 5`) | 5,521.3 | 966.6 | 2,026 | 132 | 36.1 / 7.8 |
| `services` | cold | 1,932 | 1,932 | 1,947.5 | 225,430 | 46,206 | 908 | 14 (`11 / 3 / 0 / 0`) | 2,714.5 | 223.1 | 234 | 45 | 57.1 / 16.6 |
| `services` | warm | — | — | 24.7 | 0 | 0 | 272 | 2 (`0 / 2 / 0 / 0`) | 3,792.1 | 554.8 | 1,390 | 65 | 8.8 / 1.2 |
| `service` | cold | 1,988 | 2,012 | 2,015.8 | 232,359 | 47,011 | 908 | 16 (`13 / 3 / 0 / 0`) | 2,764.8 | 230.0 | 273 | 41 | 55.6 / 15.6 |
| `service` | warm | — | — | 24.5 | 0 | 0 | 272 | 2 (`0 / 2 / 0 / 0`) | 3,008.0 | 234.1 | 447 | 47 | 14.3 / 1.3 |
| `project-open` | cold | 2,968 | 3,420 | 4,147.1 | 406,967 | 66,841 | 553,808 | 32 (`16 / 4 / 4 / 8`) | 6,580.4 | 884.5 | 2,832 | 102 | 130.6 / 37.6 |
| `project-open` | warm | — | — | 1,282.5 | 0 | 0 | 68,124 | 15 (`0 / 3 / 4 / 8`) | 8,581.4 | 973.1 | 5,269 | 160 | 61.8 / 14.2 |

#### Baseline API request lists (cold load)

- `fleet` (9 API requests): `/api/v1/hosts`, 4 `/api/v1/hosts/:id/history?range=1h&kinds=summary,disks,nets,filesystems`, and 4 `/api/v1/hosts/:id/system`.
- `host` (3 API requests): `/api/v1/hosts`, `/api/v1/hosts/:id/system`, and `/api/v1/hosts/:id/history?range=1h&kinds=summary,disks,nets,filesystems,block`.
- `projects` (19 API requests for 3 worker-enabled projects): `/api/v1/hosts`, `/api/v1/projects`, 2 `/api/v1/projects/:id/deployments`, 3 `/api/v1/projects/:id/history?range=1h&kinds=...`, 6 bogus `/api/v1/projects/:id/history?from=0&to=0&kinds=...` before the settled window resolves, and 6 windowed `/api/v1/projects/:id/history?from=...&to=...&kinds=...` for current and previous ledger windows.
- `project` (13 API requests with all collapsible sections closed): `/api/v1/hosts`, `/api/v1/projects`, `/api/observe/stats/health`, `/api/observe/stats/issues?state=open&limit=100`, `/api/v1/projects/stats/deployments`, `/api/v1/projects/stats/history?range=1h&kinds=...`, `/api/v1/projects/stats/deployments/:id/comparison?window=1h` (requested while `deploys` is closed), 2 `/api/observe/stats/objects?from=...&to=...`, `/api/observe/stats/issues/:id/occurrences?limit=100` (requested while `errors` is closed), 2 windowed ledger histories, and 1 month-to-date history.
- `project-open` (16 API requests with `?open=errors,requests`): adds `/api/observe/stats/explore?from=...&to=...`, `/api/observe/stats/traces?limit=100&from=...&to=...`, and `/api/observe/stats/traces/:traceId`.

### Conditional history revalidation (`200` vs `304`)

| Target | Range | Initial Status | Initial Frame (B) | Revalidate Status | Revalidate Body (B) |
| --- | --- | ---: | ---: | ---: | ---: |
| `host` (`lisa`) | `1h` | 200 | 67,568 | 304 | 0 |
| `host` (`lisa`) | `24h` | 200 | 20,048 | 304 | 0 |
| `host` (`lisa`) | `7d` | 200 | 4,880 | 304 | 0 |
| `project` (`stats`) | `1h` | 200 | 9,952 | 304 | 0 |
| `project` (`stats`) | `24h` | 200 | 177,344 | 304 | 0 |
| `project` (`stats`) | `7d` | 200 | 599,144 | 304 | 0 |

### Client history decode baseline (Node `26.12.1`, 15 rounds of 50 operations)

| Case | Frame (B) | Min (µs) | Median (µs) | Max (µs) |
| --- | ---: | ---: | ---: | ---: |
| `m1-max` `1h` `decodeFleetHistories` | 30,296 | 39.64 | 44.33 | 70.23 |
| `m1-max` `1h` `decodeHostHistories` | 30,584 | 42.38 | 49.93 | 60.97 |
| `m1-max` `24h` `decodeHostHistories` | 31,832 | 41.40 | 44.72 | 61.82 |
| `threadripper` `1h` `decodeFleetHistories` | 85,392 | 44.36 | 45.06 | 47.88 |
| `threadripper` `1h` `decodeHostHistories` | 85,688 | 47.34 | 49.98 | 76.76 |
| `threadripper` `24h` `decodeHostHistories` | 249,208 | 90.33 | 94.03 | 192.72 |
| `stats` `1h` `decodeProjectHistories` | 9,952 | 22.73 | 29.25 | 59.64 |
| `stats` `24h` `decodeProjectHistories` | 177,344 | 114.40 | 116.78 | 120.81 |

### Chart baseline (`HostPage`, 11 active `uPlot` instances)

| Metric | Value |
| --- | ---: |
| Initial host navigation to `.chart-plot .uplot` (`chartReadyMs`) | 52.1 ms |
| Active `.uplot` roots on `HostPage` (`activePlotsOnHost`) | 11 |
| Range-switch sequence (`1h → 24h → 7d → 1h`) wall time | 538.2 ms |
| Range-switch sequence CDP `TaskDuration` / `ScriptDuration` | 61.8 ms / 7.2 ms |
| 10 `Fleet ↔ Host` cycles forced-GC heap before / after | 8,863.4 KiB / 13,882.6 KiB (+5,019.2 KiB) |
| 10 `Fleet ↔ Host` cycles backing store before / after | 2,094.7 KiB / 2,094.5 KiB (-0.2 KiB) |
| `.uplot` roots remaining after returning to `FleetPage` | 0 |

### Local preview Node response times (`previewNodeTimings`, 15-iteration medians)

| Endpoint | Payload (B) | Min (ms) | Median (ms) | Max (ms) |
| --- | ---: | ---: | ---: | ---: |
| `/api/v1/hosts` | 636 | 0.25 | 0.42 | 0.80 |
| `/api/v1/hosts/:id/history?range=1h&kinds=summary,disks,nets,filesystems,block` | 67,568 | 2.86 | 3.09 | 4.16 |
| `/api/v1/projects/stats/history?range=1h&kinds=worker,routes,r2,collector,durable-objects` | 9,400 | 0.74 | 0.82 | 1.28 |
| `/api/observe/stats/health` | 335 | 2.60 | 2.70 | 3.02 |

## Scale fixture and 100-navigation retention baseline (F0b)

`PREVIEW_SCALE=large` synthesizes 24 hosts (spanning 3 fleet pages: 10 + 10 + 4), 12 projects, and 1 service from the repository captures in `cloudflare/scripts/preview.mjs`.

### Browser route baseline (`PREVIEW_SCALE=large`, 3-run medians)

| Route | Mode | FCP (ms) | LCP (ms) | Ready (ms) | JS (B) | CSS (B) | API (B) | Reqs (asset / json / history / observe) | Heap Used (KiB) | Backing (KiB) | DOM Nodes | Listeners | Task / Script (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| `fleet` | cold | 1,600 | 2,364 | 2,386.0 | 206,526 | 39,017 | 1,017,138 | 26 (`5 / 11 / 10 / 0`) | 6,248.0 | 1,196.4 | 2,534 | 74 | 83.9 / 11.7 |
| `fleet` | warm | — | — | 784.4 | 0 | 0 | 2,778 | 20 (`0 / 10 / 10 / 0`) | 6,931.4 | 1,216.4 | 4,806 | 121 | 34.2 / 1.7 |
| `host` | cold | 2,384 | 2,596 | 2,608.4 | 315,652 | 40,661 | 71,685 | 14 (`11 / 2 / 1 / 0`) | 5,528.8 | 382.9 | 1,948 | 217 | 120.4 / 21.7 |
| `host` | warm | — | — | 59.5 | 0 | 0 | 301 | 2 (`0 / 1 / 1 / 0`) | 7,510.1 | 1,374.8 | 5,473 | 339 | 55.9 / 6.2 |
| `projects` | cold | 2,500 | 2,696 | 3,146.7 | 331,732 | 46,204 | 509,099 | 84 (`14 / 10 / 60 / 0`) | 4,494.8 | 750.3 | 940 | 93 | 114.7 / 28.5 |
| `projects` | warm | — | — | 280.8 | 0 | 0 | 336,907 | 69 (`0 / 9 / 60 / 0`) | 6,635.8 | 1,836.6 | 4,267 | 185 | 53.9 / 10.8 |
| `project` | cold | 2,984 | 3,384 | 3,690.9 | 406,967 | 66,841 | 521,898 | 29 (`16 / 4 / 4 / 5`) | 4,512.8 | 877.9 | 990 | 88 | 92.3 / 28.0 |
| `project` | warm | — | — | 779.3 | 0 | 0 | 518,082 | 12 (`0 / 3 / 4 / 5`) | 6,134.1 | 1,622.3 | 2,399 | 160 | 36.5 / 7.4 |
| `services` | cold | 1,928 | 1,952 | 1,962.7 | 225,430 | 46,206 | 4,088 | 14 (`11 / 3 / 0 / 0`) | 2,720.6 | 223.1 | 234 | 45 | 50.3 / 13.6 |
| `services` | warm | — | — | 26.7 | 0 | 0 | 272 | 2 (`0 / 2 / 0 / 0`) | 4,600.1 | 1,216.1 | 2,665 | 89 | 10.0 / 2.0 |
| `service` | cold | 2,016 | 2,028 | 2,040.3 | 232,359 | 47,011 | 4,088 | 16 (`13 / 3 / 0 / 0`) | 2,770.9 | 230.0 | 273 | 41 | 66.4 / 14.9 |
| `service` | warm | — | — | 25.8 | 0 | 0 | 272 | 2 (`0 / 2 / 0 / 0`) | 3,014.1 | 234.1 | 447 | 47 | 15.7 / 1.7 |
| `project-open` | cold | 2,988 | 3,480 | 4,204.4 | 406,967 | 66,841 | 560,178 | 32 (`16 / 4 / 4 / 8`) | 6,563.8 | 884.7 | 2,832 | 102 | 156.1 / 43.3 |
| `project-open` | warm | — | — | 1,287.4 | 0 | 0 | 556,362 | 15 (`0 / 3 / 4 / 8`) | 9,162.9 | 1,628.7 | 5,665 | 188 | 75.7 / 15.6 |

### 100-navigation retention trace (`--retention 100`, `PREVIEW_SCALE=large`)

The trace cycles across 24 hosts (`1h`, `6h`, `24h`, `7d`, `30d`), 12 projects, `ProjectsPage`, and all 3 `FleetPage` pagination pages (`fleetPagesExercised: 3`), recording two-pass forced-GC heap and DOM checkpoints every 25 navigations (using `waitForFunction` so Playwright creates zero undisposed `ElementHandle` references across navigations):

| Step | Heap Used (KiB) | Backing Store (KiB) | DOM Nodes | Listeners | `.uplot` Roots |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 5,472.4 | 1,198.4 | 2,534 | 61 | 0 |
| 25 | 22,602.4 | 14,158.6 | 5,539 | 251 | 0 |
| 50 | 23,148.9 | 12,524.7 | 5,585 | 251 | 0 |
| 75 | 24,168.3 | 16,556.6 | 4,328 | 227 | 0 |
| 100 | 28,915.9 | 16,660.5 | 5,544 | 251 | 0 |
| Final on Fleet | 28,255.1 | 16,660.8 | 5,544 | 251 | 0 |

From step 25 onward, DOM nodes and event listeners remain flat (`4,328–5,585` nodes, `227–251` listeners) and backing-store memory stabilizes around `12.5–16.7 MiB` once the four 32-entry / 8 MiB `ConditionalCache` instances reach steady state.

## Async lifecycle verification and fixes (F1)

`cloudflare/test/ui/lifecycle.spec.ts` exercises 13 lifecycle scenarios using deferred route gates (`createGate`) and Playwright's fake clock (`page.clock`) with zero `sleep` calls:

1. Host A to Host B navigation while Host A's history is deferred: aborts Host A's in-flight request (`requestfailed`) and renders only Host B.
2. Project A to Project B navigation at the same range while Project B's history is deferred: clears Project A's ledger immediately, shows Project B's skeleton, and settles on Project B.
3. Host A to Host B navigation where Host B's history returns `500`: disposes Host A's view and renders only Host B's `<ErrorState>`.
4. Rapid Host A → B → C → A navigation with B and C deferred: aborts B and C and settles on A without late-resolution overwrite.
5. Range change (`1h → 7d → 30d`) across resolution boundaries while `7d` is deferred: aborts `7d` and renders `30d` with its 30-day window.
6. Live, paused, hidden (`document.hidden = true`), visible, and zoomed states across 15-second clock boundaries: issues exactly 1 history request per visible host per tick while live and visible, and 0 while paused, hidden, or zoomed.
7. Manual refresh during an automatic 15-second tick and overlapping `304` conditional revalidation: coalesces cleanly without warning banners or duplicate renders.
8. Auth `401` and malformed history frames during refresh: retains the last good telemetry on screen and surfaces an explicit `<Notice tone="warn">` banner.
9. Route disposal during an active chart load: aborts the in-flight history request and leaves `0` `.uplot` roots.

## Conditional cache and decode (F2)

### Conditional cache (`cloudflare/src/client/api.ts`, `cloudflare/test/client-cache.test.ts`)

The four history caches (`summaryCache`, `hostCache`, `fleetCache`, `projectCache`) now share `ConditionalCache<T>` with:

- **32-entry cap (`CONDITIONAL_CACHE_LIMIT = 32`) and 8 MiB retained-bytes cap (`CONDITIONAL_CACHE_MAX_BYTES = 8 * 1024 * 1024`) per cache.** Retained bytes equal `bytes.byteLength` when `openHistory` reports `zeroCopy: true`, and `2 * bytes.byteLength` when `zeroCopy: false` (unaligned buffer view).
- **Recency touch on `304`.** A matching `304` moves the cached entry to the newest LRU position before returning its value.
- **Mismatched `304` ETag retry.** A `304` whose `ETag` differs from the cached entry's `ETag` retries once without `If-None-Match`.
- **Per-path request sequence ordering.** `cache.begin(path)` assigns a monotonically increasing sequence number when a request starts; `cache.remember(path, seq, ...)` installs only when `seq` is still the latest sequence for `path`, preventing a slower older response from overwriting a faster newer response.

### Single-traversal host bundle decode (`cloudflare/src/client/history.ts`, `cloudflare/scripts/bench-history.mjs`)

`decodeHostHistories()` previously spread `decodeFleetHistories(root)` and then decoded `filesystems` a second time. Removing the duplicate `filesystems` decode keeps `decodeHostHistories()` to a single traversal per kind (`summary`, `disks`, `nets`, `filesystems`, `block`).

`node --experimental-strip-types --expose-gc cloudflare/scripts/bench-history.mjs --quick` (20 iterations × 5 rounds):

| Bundle | Frame bytes | `binaryOpenValidated` (µs) | `clientDecodeFleet` (µs) | `clientDecodeHost` (µs) |
| --- | ---: | ---: | ---: | ---: |
| `threadripper/1h` | 85,688 | 40.2 | 3.0 | 3.5 |
| `threadripper/24h` | 249,208 | 78.1 | 2.8 | 3.1 |
| `sentry/6h` | 440,448 | 143.1 | 3.8 | 4.4 |
| `sentry/24h` | 443,432 | 136.4 | 5.3 | 5.7 |
| `synthetic/host-bundle-240` | 119,392 | 79.2 | 2.8 | 3.9 |
| `synthetic/host-bundle-900` | 431,080 | 218.8 | 4.3 | 3.9 |

## Request and byte reductions (F3)

Changes in `cloudflare/src/client/queries.ts`, `FleetPage.tsx`, `ProjectsPage.tsx`, `ProjectPage.tsx`, `Deployments.tsx`, `Observe.tsx`, and `ledger-load.ts`:

- **Fleet `/system` cadence and per-mount reuse (`O2`, `S4`):** `FleetPage` keeps a per-mount `FleetRowCache` (`systems` and `histories` maps). `/api/v1/hosts/:id/system` is requested on initial mount, when a host newly enters the visible 10-host page, and on manual refresh (`Refresh` button), and omitted on the automatic 15-second live tick (`1 /hosts + 10 histories + 0 /system = 11` requests on a 10-host fleet tick, down from `21`). In that measurement, filtering and sorting reused the already-loaded `FleetRowCache` entries and issued `0` host requests. Current metric sorting can load histories for all matching hosts; the zero-request statement is not a general sorting invariant. `FleetPage` continues to request `summary,disks,nets,filesystems` because each fleet row renders disk and network throughput sparklines and root filesystem use alongside CPU, memory, and load.
- **Bounded concurrency scheduler (`S4`):** `mapLimit` runs a bounded 4-worker pool instead of 4-item `Promise.all` batches, starting the next visible host as soon as any in-flight host finishes while preserving output order and shared `AbortSignal` cancellation.
- **Projects overview settled-window ledger and trends reuse (`S5`):** `ProjectsPage` computes each row's settled window directly (`settledRangeWindow(rangeMs[range()], now)`) and passes `Accessor<TimeWindow | null>` to `createProjectLedger`, eliminating both the 6 bogus `from=0&to=0` ledger requests and the eager per-row `range=` history requests on collapsed rows. Expanded `<Trends>` reads the ledger's `histories` when the ledger loaded, and fetches the `range=` history on expand only if the ledger failed.
- **Closed project section deferral (`S5`):** `createProjectDeployments` gates `/comparison` on `() => sections().has("deploys")`, and `createObservability` gates `/occurrences` on `() => sections().has("errors")`, while keeping `/health` and open `/issues` eager for the header and section summary pills.

### API requests and bytes before vs after F3 (`bench-ui.mjs`, 3-run medians)

| Fixture | Route | Mode | Baseline API Reqs | F3 API Reqs | Baseline API Bytes | F3 API Bytes | Removed requests |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| Default (4 hosts, 3 projects) | `fleet` | cold / warm | 9 / 8 | 9 / 8 | 336,426 / 1,102 | 336,426 / 1,102 | Warm 15 s tick drops 4 `/system` requests (`9 → 5`) |
| Default (4 hosts, 3 projects) | `projects` | cold / warm | 19 / 18 | 10 / 9 | 119,246 / 4,602 | 82,895 / 4,003 | −6 `from=0&to=0`, −3 eager `range=1h` histories |
| Default (4 hosts, 3 projects) | `project` (closed) | cold / warm | 13 / 12 | 11 / 10 | 515,528 / 29,844 | 491,106 / 5,422 | −1 `/deployments/:id/comparison`, −1 `/issues/:id/occurrences` |
| Default (4 hosts, 3 projects) | `project-open` | cold / warm | 16 / 15 | 15 / 14 | 553,808 / 68,124 | 552,440 / 66,756 | −1 `/deployments/:id/comparison` (`deploys` remains closed) |
| Default (4 hosts, 3 projects) | `services` / `service` | cold / warm | 3 / 2 | 3 / 2 | 908 / 272 | 908 / 272 | Unchanged |
| `PREVIEW_SCALE=large` (24 hosts, 12 projects) | `fleet` (10 visible) | cold / warm | 21 / 20 | 21 / 20 | 1,017,138 / 2,778 | 1,017,138 / 2,778 | Warm 15 s tick on 10 visible hosts: `1 /hosts + 10 histories + 0 /system = 11` (baseline `21`) |
| `PREVIEW_SCALE=large` (24 hosts, 12 projects) | `projects` (12 rows) | cold / warm | 70 / 69 | 34 / 33 | 509,099 / 336,907 | 365,683 / 48,579 | −24 `from=0&to=0`, −12 eager `range=1h` histories (5-row equivalent: `28 → 13`) |
| `PREVIEW_SCALE=large` (24 hosts, 12 projects) | `project` (closed) | cold / warm | 13 / 12 | 11 / 10 | 521,898 / 518,082 | 498,075 / 9,211 | −1 `/deployments/:id/comparison`, −1 `/issues/:id/occurrences` |

## Chart lifecycle and rendering (F4)

### Audit of `TimeChart.tsx`, `chart-data.ts`, and host/project chart widgets

- **Memoized `series` and `data` in `TimeChart.tsx`:** Solid compiles JSX `series={[...]}` props containing reactive reads (`sumTracks`, `usedShare`, `metricTrack`) into getters on `props`. `TimeChart` previously defined `const series = () => ...` and `const data = () => ...` as plain functions rather than `createMemo`, causing inline series getters to re-evaluate across `aligned`, `signature`, `scoredColumns`, `sharedValue`, `mirrored`, `data`, `build`, and on every `showTooltip` cursor move (`sumTracks` across 4 disk/net fields on `threadripper/24h` costs `44.62 µs` per evaluation). Wrapping `series` and `data` in `createMemo` inside `TimeChart` ensures each chart evaluates its caller's series derivations once per telemetry change.
- **Complete construction-prop rebuild signature (`TimeChart.tsx`):** `TimeChart` captures `props.timeAxis` when constructing the `uPlot` options (`show: props.timeAxis !== false`). In stacked widgets (`CpuWidget`, `MemoryWidget`, `DiskWidget`), `timeAxis` flips when optional subcharts (GPU, PSI, swap activity, disk busy%) appear or disappear across range switches. Including `props.timeAxis !== false` in `signature` ensures `TimeChart` rebuilds its `uPlot` instance when and only when construction-captured props (`timeAxis` or series `label:color` list) change, while telemetry ticks and same-shape range switches update in place via `chart.setData(data(), false)`.
- **Teardown and observer/sync cleanup:** Every `TimeChart` registers `onCleanup` on both the inner `signature()` effect (`destroy()` + `telemetry.sync.unsub(current)`) and the outer component scope (`observer?.disconnect()`, `destroy()`). Across 10 `Fleet → Host → Fleet` mount/destroy cycles (`cloudflare/test/ui/charts.spec.ts` and `bench-ui.mjs --retention 100`), returning to Fleet leaves `0` `.uplot` roots, `0` active chart `ResizeObserver` targets, `+0` net DOM nodes, `+0` net event listeners, `+636.9 KiB` JS heap delta, and `-37.1 KiB` backing-store delta (well inside the `2 MiB`, `50` node, and `20` listener bounds).

## Observability state ownership (F5)

### State classification inventory (`Observe.tsx`, `Requests.tsx`, `TraceTimeline.tsx`, `Deployments.tsx`, `Heatmap.tsx`)

| State | Owner | Class | URL parameter / query key | Lifecycle rule |
| --- | --- | --- | --- | --- |
| `issueState` (`"open" \| "resolved"`) | `createObservability` | URL | `issues` (`resolved` when non-default) | Synced via `readParam`/`writeParam`; changing clears `issueId` and `mutationError` |
| `introducedIn` (`string \| null`) | `createObservability` | URL | `introduced` | Validated against `VERSION`; changing clears `issueId` and `mutationError` |
| `issueId` (`string \| null`) | `createObservability` | URL / ephemeral fallback | `issue` | Auto-selects first issue without writing URL when `issueId` is unset or absent from loaded page; explicit click writes `issue` |
| `issueResult` (`KeyedResult<Page<IssueSummary>>`) | `createObservability` | Remote | `${issueState}:${introducedIn ?? ""}` | Keyed union (`ok` / `error`); returns `null` immediately when filter changes, retains on same-key refresh |
| `occurrencesResult` (`KeyedResult<Page<Occurrence>>`) | `createObservability` | Remote | `issueId` | Keyed union (`ok` / `error`); returns `null` immediately when `issueId` changes, retains on same-issue refresh/mutation |
| `route` (`string \| null`) | `createObservability` | URL | `route` | Synced via `readParam`/`writeParam`; changing resets `band` to `null` |
| `band` (`Band \| null`) | `createObservability` | URL | `band` (`slow` or `cell:...`) | Synced via `readParam`/`writeParam` |
| `traceFilter` (`"all" \| "failed"`) | `createObservability` | URL | `traces` (`failed` when non-default) | Synced via `readParam`/`writeParam` |
| `exploreWindow` (`windowKey` / `windowAt`) | `ProjectPage` → `createObservability` | URL | `range`, `from`, `to` | Derived from global telemetry `range()` and `view()` |
| `exploreResult` (`KeyedResult<{ exploration, traces }>`) | `createObservability` | Remote | `${windowKey}\|${traceFilter}\|${route ?? ""}\|${bandParam ?? ""}` | Keyed union (`ok` / `error`); returns `null` immediately when window, filter, route, or band changes |
| `traceId` (`string \| null`) | `createObservability` | URL / ephemeral fallback | `trace` | Auto-selects first trace when unset or when filter/route/band changes without an explicit `trace` param; explicit click writes `trace` and resets `slice` |
| `traceResult` (`KeyedResult<TraceDetail>`) | `createObservability` | Remote | `traceId` | Keyed union (`ok` / `error`); returns `null` immediately when `traceId` changes, retains on same-trace refresh |
| `slice` (`string \| null`) and timeline `view` (`[number, number]`) | `createObservability` / `TraceTimeline` | Ephemeral | — | Reset to `defaultSlice(detail)` and `fit()` when `traceId` changes |
| `modals` (`readonly ModalView[]`) | `createObservability` | URL (top) + ephemeral stack | `modal` (`issue:...`, `trace:...`, `deployment:...`) | Top modal synced to `modal`; `IssueModalBody`, `TraceModalBody`, and `RolloutImpactPanel` each use `KeyedResult` keyed by subject ID |
| `resolving`, `mutation`, `mutationError` | `createObservability` | Ephemeral | — | Scoped to active issue mutation; `mutationError` clears on issue or filter change |
| `selected` deployment & `comparisonState` | `createDeployments` | URL + Remote | `deployment` + `window` | `ComparisonState` union (`ok` / `error`) prevents simultaneous value and error; `stale()` marks `aria-busy="true"` while next comparison loads |


## Route payloads and loading (F6)

Measured with `node cloudflare/scripts/bench-bundle.mjs --compare .work/frontend-baseline.json` on the production `vite build`; gzip is level 9. Bytes are initial JavaScript, meaning entry, `modulepreload`, and the static graph of the route's page chunk.

| Route | Baseline (`576c99d`) | F6 start (`c59ba2d`) | F6 | Ratio to baseline | Gate | Result |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| `fleet` | 79,916 | 80,577 | 81,081 | 101.5% | ≤ 105% | pass |
| `host` | 120,878 | 121,597 | 122,119 | 101.0% | ≤ 105% | pass |
| `projects` (rows collapsed) | 127,784 | 128,737 | 98,268 | 76.9% | ≤ 80% | pass |
| `project` (sections closed) | 149,636 | 150,698 | 139,434 | 93.2% | ≤ 95% (was 85%) | pass |
| `project` (all sections open) | 149,636 | 150,698 | 155,127 | 103.7% | ≤ 105% | pass |
| `services` | 87,316 | 88,059 | 88,559 | 101.4% | ≤ 105% | pass |
| `service` | 89,563 | 90,309 | 90,830 | 101.4% | ≤ 105% | pass |

Boundaries kept:

- **Projects trends (`pages/project/Trends.tsx`).** The overview imported `PanelChart` only for the collapsed trends row. Trends now load on the first expand inside a local `Loading` that shows the existing chart skeleton. uPlot (`shared`, 30.2 KB gzip) leaves the projects initial graph. The route drops 30.5 KB, 23.7% of its initial gzip.
- **Project errors, requests, and modal views (`pages/project/ObserveSection.tsx`, `pages/project/Requests.tsx`).** `IssuesWidget`, `IssueDetail`, `RolloutImpactPanel`, `ObserveModal`, the request explorer, the trace timeline, and the heatmap load when their section opens, a deployment's impact panel renders, or the modal stack is non-empty. `createObservability`, its health and issue reads, `HealthMeta`, `RouteLabel`, and `observe.css` stay eager, so the header pills and section summaries keep their counts and no section opens unstyled. `duration` and `defaultSlice` moved into `Observe.tsx` because `createObservability` uses `defaultSlice`. The route drops 11.1 KB, 7.4% of its initial gzip. Deep links (`open=errors`, `open=requests`, `route=`, `trace=`, `modal=`) open the section on first render, so the chunk is requested immediately.

Boundary rejected:

- **Project Signals.** Lazy-loading the closed Signals section saved 1,598 bytes (1.1% of the project initial gzip), below the 5% floor, so it was reverted.

Why the closed project page has a 95% budget: the cost ledger is part of the initial view. It selects the first cost line by default and renders that line's per-bucket `PanelChart`s, plus the month chart when the plan bill is isolated. uPlot is therefore needed on first paint. A lazy boundary around those charts would request the same chunk at once, one round trip later. The owner set the budget to 95%. Dropping the default ledger selection was rejected: the month chart would still load uPlot when the plan bill is isolated. The uPlot-exclusion gate in `bench-bundle.mjs` now covers only the fleet and collapsed projects routes.

Chunk graph: the fleet initial graph has no observe, project, or uPlot module, and no feature module is duplicated across chunks. Rollup now splits the common core into `state` and `api` instead of one `effect` chunk because the new lazy chunks share part of it. Every route has one more initial script request (fleet 14 → 15 in `bench-ui`), and the fleet bytes stay within 0.6% of the F6 start.

Browser routes (`bench-ui.mjs --runs 3`, default fixture, raw preview bytes; not production gzip):

| Route | F3 JS KB | F6 JS KB | F3 API requests (cold / warm) | F6 API requests (cold / warm) | uPlot chunk requested |
| --- | ---: | ---: | --- | --- | --- |
| `fleet` | 203.6 | 203.7 | 9 / 8 | 9 / 8 | no |
| `host` | 310.3 | 310.4 | 3 / 2 | 3 / 2 | yes |
| `projects` | 326.3 | 251.9 | 10 / 9 | 10 / 9 | no (was yes) |
| `project` (closed) | 399.8 | 359.8 | 11 / 10 | 11 / 10 | yes (cost ledger) |
| `project-open` | 399.8 | 403.1 | 15 / 14 | 15 / 14 | yes |
| `services` | 222.1 | 222.4 | 3 / 2 | 3 / 2 | no |
| `service` | 228.9 | 229.2 | 3 / 2 | 3 / 2 | no |

Tests: `test/ui/dashboard.spec.ts` checks that the projects overview loads chart code only when a row expands. `test/ui/observe.spec.ts` checks that a closed project page loads the errors, requests, and trace views only when one opens. Both failed on the pre-F6 build. Existing replay, layout, and observe goldens pass unchanged.

## Final report (F7, F8)

### Architectural assessment

The client keeps Solid 2, `@solidjs/router`, uPlot, the binary history format, and ETag revalidation. Loading stays on `loadQuery` inside `createMemo` with `createUpdateEffect` refreshes. A failed load keeps the previous value only when it refreshes the same key (`RefreshRetention`). A change of subject, range, zoom, or fleet page that fails reaches the page's error boundary instead. The conditional history cache is one `ConditionalCache` type: 32 entries, 8 MiB of retained bytes, recency touched on `304`, newest-started request installs, and no per-path state outlives a request. Observability results are keyed unions (`KeyedResult<T>`). Charts update in place and rebuild only on construction fields. Route chunks follow what renders.

### Recorded validation at `c4ede4a`

| Command | Result |
| --- | --- |
| `make fixtures`, `make lint` | pass |
| `make cloudflare-test` | pass (326 Workers-runtime tests and all Node suites) |
| `make dashboard-test` | pass (158 Playwright tests, including the Node target) |
| `make node-e2e`, `make smoke-local`, `make integration-local` | pass |

### Rejected experiments

- **Lazy project Signals section.** It saved 1,598 bytes gzip (1.1% of the route), below the 5% floor, and was reverted.
- **Lazy cost-ledger charts.** Not attempted. The ledger renders them in the initial view, so a boundary would move the same uPlot chunk later in the same load, not remove it.

### Deliberately out of scope

- Production CDN compression and caching (E1).
- A real 24-host installation (E2).
- Safari and Firefox timings (E3).
- workerd end-to-end timing (E4).
- Changing the ledger's default selection to keep uPlot off the closed project page. It was rejected; see F6.

## Native application overview (2026-11-14)

The native project overview now reads a bounded application summary and loads
only its visible section. Requests loads recent event payloads on demand;
Errors loads issue diagnostics on demand. Cloudflare billing/history modules
remain available for the Cloudflare adapter and are split from native routes.
The runtime capability contract explicitly identifies the project source.

The overview adds request/activity, failure and wall-time trends, current issue
counts and a ranked operation table. Missing intervals remain gaps; cancelled
work is excluded from failures. Mean wall time includes waits and is not CPU
usage. HTTP and background work use separate denominators.

### Controlled comparison

Baseline: `cca28956`; candidate: `25ec0a75` plus the uPlot allocation patch.
Both production frontends used the same isolated Node/SQLite backend replaying
1,847 real Stats application events captured on 2026-11-14. The source capture
SHA-256 is `751939a91b75d632ec7fbe5d1c9548c79a677339d04c7fcc1dc5645bda822d6b`;
raw events stay in the protected backup rather than Git. The frozen clock was
`1794698418842`. This is a frontend comparison, not a production Rivet latency
measurement.

Apple M5 Max, 18 physical cores, 48 GiB memory; Node 26.13.1,
Playwright 1.65.0, Chromium 158.0.8127.18; 1280×720 viewport; 150 ms latency,
1,600 KiB/s download, no CPU slowdown. Five interleaved baseline/candidate pairs
passed `perf-gate-ready` before and `perf-gate-ready -1` immediately after.
All cold and warm samples completed without failed HTTP reads.

| Measure | Baseline | Candidate |
| --- | ---: | ---: |
| Cold overview heading ready, median (range) | 4,426 ms (4,418–4,436) | 4,150 ms (4,142–4,151) |
| Warm navigation ready, median (range) | 1,283 ms (1,282–1,286) | 783 ms (778–785) |
| Cold decoded API bytes | 136,179 | 38,472 |
| Cold API requests | 8 | 5 |
| Initial project JavaScript, raw | 434,156 B | 361,127 B |
| Cold JS heap, median | 3,008.6 KiB | 3,625.3 KiB |
| Warm JS heap, median | 3,210.3 KiB | 4,101.8 KiB |

The heading-ready endpoint does not claim that every chart has painted.
The three charts account for higher steady heap use. Whole-dashboard JavaScript
is 205,324 B gzip versus 199,829 B at baseline (+2.75%); native project code is
138,372 B gzip. Bundle gates pass, including keeping uPlot out of the initial
fleet/projects graph. Measurements and decoded network accounting are recorded
in [browser results](../bench/results/2026-11-14-native-overview/browser.json)
and [bundle results](../bench/results/2026-11-14-native-overview/bundle.json).

### Navigation retention and reproduction

Thirty project → projects cycles leave zero chart roots, zero additional DOM
nodes and zero additional listeners after forced GC. Heap growth is 1,271.4 KiB,
within the 2 MiB gate. The uPlot allocation patch removes a demonstrated getter
retaining path; see [dependencies](dependencies.md#uplot-1632-rectangle-getter-retention).
The [retention result](../bench/results/2026-11-14-native-overview/retention.json)
records all checkpoints. The same limits failed before the patch (+458 nodes,
+22 listeners); they were not relaxed.

Start a shared, read-only local replay with
`node cloudflare/scripts/bench-native-replay.mjs --events CAPTURE --baseline BASELINE_ASSETS --candidate CANDIDATE_ASSETS`.
It prints both loopback origins and the capture clock. Use each origin with
`bench-ui.mjs --base URL --routes project --service stats --runs 1 --latency 150 --down 1600 --cpu 1 --now CLOCK --json`.
Run `bench-native-retention.mjs --base CANDIDATE_URL --now CLOCK` for the
30-cycle memory gate. Stop the replay with SIGINT/SIGTERM; it closes its servers
and removes its isolated database. It does not mutate production.

## Dashboard integration record

The owner accepted the dashboard package integration on 2026-11-10. The
0.9.0 rerun retained the accepted cost-disclosure payload growth. Warm route
readiness stayed within the measured spread; several cold routes exceeded it.
The measurements used a captured fixture and do not establish production
throughput. Screenshots are in [dashboard integration](dashboard-integration/).
