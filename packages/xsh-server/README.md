# XSH Stats server

`server.xsh` is the production receiver entry point for Node, replacing
`cloudflare/src/node`. It binds the configured loopback TCP listener or Unix
socket, runs eight request workers plus one scheduler worker on one shared
SQLite file, and serves today's receiver reads and ingest through
`dispatch.xsh`. The receiver and observation route lanes join at small points
in that module: `dispatch.route` handles the HTTP surface and
`dispatch.retain_observations` is the observation retention hook.

Run it from the repository root:

```sh
STATS_DATA_DIR="$PWD/.work/tmp/data" \
STATS_LISTEN=127.0.0.1:18791 \
STATS_AUTH=tailscale \
xsh packages/xsh-server/server.xsh
```

`STATS_DATA_DIR`, `STATS_LISTEN`, `STATS_AUTH`, `STATS_GATEWAY_SECRET_FILE`,
`STATS_SOURCE_COMMIT` and `APPLICATION_EVENTS_RELEASE` have the same names,
validation, messages and exit status 2 as `cloudflare/src/node/config.ts`.
`xsh packages/xsh-server/server.xsh -- drain` validates `STATS_DATA_DIR` and the
data-directory lock and prints the drain event.

## Architecture

- One process holds a nonblocking `fs.lock` on `STATS_DATA_DIR`. A second
  server or drain exits 2 with `stats: STATS_DATA_DIR ... is in use by another
  server`. Each SQLite worker opens its own connection to `stats.sqlite` with
  WAL, `synchronous=FULL`, a 1-second busy timeout and immediate write
  transactions. The scheduler holds its own installation and metrics
  connections, runs truncating checkpoints every 60 seconds, service probes at
  the next minute boundary, hour finalization and retention every 60 seconds,
  and a native runtime sample every 10 seconds.
- Request workers block on `accept` with a 50 ms timeout and share a mapped
  state file for the shutdown flag, active-request flags, response bytes and
  statement counters. One worker captures `SIGTERM`/`SIGINT` with
  `unix.signal_setup`; on a signal it stops admission, waits for idle acceptors
  to leave, closes the listener, drains active requests, closes worker
  databases, and exits 0 after logging `stopped`. A stalled request is bounded
  by the 5-second request deadline and the 9-second stop deadline exits 1 with
  `stop_deadline_exceeded`.
- Each request has a 16 KiB head limit, 65,536-byte body cap, 5-second head and
  body deadline, and a 5-second write timeout. Responses carry the Node
  security headers, `Cache-Control: no-store` unless an asset sets the private
  immutable policy, and `Connection: close`.
- Assets live in `packages/xsh-dashboard/assets`; `/assets/NAME` and
  `/llms.txt` are served from a rooted `FsRoot` so symbolic links and `..`
  cannot escape. Compressible extensions use gzip negotiation with
  `Vary: Accept-Encoding`, strong content ETags and `304` for matching
  `If-None-Match`. The Node release negotiates Brotli as well; Brotli is dropped
  because XSH's compression module has no Brotli encoder.

## Contract differences and open joins

- **Brotli is not offered.** XSH supports gzip and zstd, not Brotli, so a client
  that accepts only `br` receives the identity body. Gzip level 6 matches the
  Node gzip path.
- **No keep-alive.** Every HTTP/1.1 response sends `Connection: close`.
- **Tailscale loopback peer check is by bind address.** XSH's `TcpConnection`
  exposes no peer address. A listener bound to loopback (`127.*`, `::1`) or a
  Unix socket is admitted; a configured non-loopback bind rejects non-health,
  non-ingest requests with the Node loopback refusal because local loopback
  calls cannot be distinguished from remote ones.
- **Page routes and the remaining route lanes are 501.** `/`, `/host/ID`,
  `/services` and `/service/NAME` return 501 until `packages/xsh-dashboard`
  joins; observation reads and issue writes return 501 after authentication
  (and the same-origin check for writes); admin and unported installation
  routes return 501 after the Node method, cross-site and JSON/media checks;
  deploy markers and observation batch ingest return 501 after credential
  checks. Observation retention is a no-op returning 0 until the observation
  lane joins.
- **Runtime identity says `node: "xsh"`.** `/api/v1/runtime` keeps the Node
  snapshot shape and native metric catalog, but has no event loop or GC, so
  those fields are zero or empty; SQLite statement counts track dispatched
  requests rather than individual SQL statements. Native samples are written to
  `stats.sqlite.metrics/stats-infra.sqlite` and read by
  `/api/observe/stats-infra/metrics/native`.
- **History ETags/304 and asset ETags/304 match the Node history shape.** The
  server adds asset ETags on top of the Node asset reader. History frames,
  bundles, ETag values and gzip bytes are produced by the receiver lane's code.
- **Drain** prints `observe_drained` with `stores: []`; the observation stores
  join with the observation lane.

## Tests and fixtures

`xsht test packages/xsh-server` runs the unit and child-process suites; no test
runs Node. Expected server outputs under `fixtures/` were recorded once from
the Node release on Node 26.13.1: `host_list.json` and `host_missing.json` from
`InstallationCore.fetch`, and `ingest_ack.bin` / `ingest_ack_duplicate.bin`
from `cloudflare/src/ingest/ack.ts`. Tests start the server as a child process
on loopback, exercise Tailscale and gateway auth, Unix socket permissions and
stale-socket replacement, concurrent ingest plus reads (verifying no lost
writes), stalled clients, draining in-flight requests on SIGTERM, config
errors, the single-instance lock, runtime sampling, retention, service probe
rounds and asset path escapes. `tests/support.xsh` patches only the timestamps
in the golden `minimal.stb2` frame so ingest tests stay fresh.

## Measurement

One measurement run on the pinned XSH and Node on this host, not tuned:

```sh
export TMPDIR="$PWD/.work/tmp"
xsh packages/xsh-server/tests/measure.xsh
```

```json
{"startup_ms":410.8,"rss_bytes":37437440,"history_samples":100,"history_p50_ms":6.657,"history_p95_ms":16.909,"ingest_samples":24,"ingest_p50_ms":4.769,"ingest_p95_ms":47.350}
```

It records spawn-to-listening time, the server process resident set after the
workload, and nearest-rank p50/p95 of 100 host history reads and 24 ingest
requests with four concurrent clients (each ingest client uses its own host and
rate window). Please do not treat one host's numbers as a performance gate.
