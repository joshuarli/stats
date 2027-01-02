# Architecture

The Rust agent posts STB2 batches over HTTPS. One Node process with SQLite
receives them, stores observations and serves the dashboard and API, behind the
[tailnet gateway](operations.md#production-in-the-threadripper-guest).
The [wire protocol](protocol.md) defines both frame formats.

## Source layout

- `cloudflare/src/core/` is the receiver: `http.ts` is the whole routing table,
  `installation/` holds host, history and service logic, written against the
  ports in `sql.ts` (`SqlStatements`, `SqlDatabase`, `SqlScopes`) and
  `ports.ts` (`Clock`, `Scheduler`).
- `cloudflare/src/observe/` is the observation store: model, grouping, SQL
  store, API and response decoders.
- `cloudflare/src/node/` implements the ports on `node:sqlite` and timers, and
  holds the server process.
- `cloudflare/src/client/` is the Solid dashboard; `cloudflare/src/cli/` is
  `statsctl`.

The directory keeps its historical name until the XSH port replaces it. No code
in it runs on or reads Cloudflare.

## Agent

`agent/src/main.rs` parses the command line, `config.rs` loads and validates
the config and token, `linux.rs` samples, `runtime.rs` runs the sampling and
upload threads (each sleeps in `poll(2)` on a pipe the signal handler writes,
so the agent wakes only to sample, upload or stop), `queue.rs` holds unsent samples, `wire.rs` encodes STB2
request frames and decodes STA2 acknowledgments, and `transport.rs` posts with
`h12tiny-client-sync` and Rustls (Graviola) against the system trust roots.
Samples hold native integers (`model.rs`): counters as `u64`, load averages
as thousandths, PSI averages as hundredths. The JSON form exists only for
`--once` and the fixture sources. The runtime asks the transport to prepare a
batch, which encodes the samples once in order and keeps the longest prefix
that fits 65,536 bytes; the samples after it go back to the front of the
queue in order and start the next frame.

A failed upload is logged to stderr with its class and message, rate-limited to
one line a minute while it repeats. A 401 or 403 keeps the batch, backs off at
the 60 s cap, and rereads the token file before each retry; a token rotation
needs only a file replace. Agent-side drops are counted separately from
rejections the server reports.

Sampling sources and filters:

- CPU from the `/proc/stat` aggregate; no per-core series.
- Memory from `/proc/meminfo` `MemAvailable`; swap activity from the
  `pswpin` and `pswpout` counters in `/proc/vmstat`, converted to bytes; load, uptime, and CPU count from
  `sysinfo(2)`.
- Disks from `/proc/diskstats`, whole devices listed in `/sys/block`,
  excluding `loop*`, `ram*`, `zram*`, and `fd*`. Beyond throughput and busy
  time it reads read and write milliseconds, weighted I/O milliseconds, and the
  in-flight count, from which the Worker derives mean read and write latency
  and average queue depth per interval.
- Network from `/sys/class/net/<if>/statistics` 64-bit counters, excluding
  `lo` and, unless `includeVirtualInterfaces` is set, every interface without
  a sysfs `device` link (veth, bridges, tunnels). Sysfs exposes the same `rtnl_link_stats64` counters as rtnetlink
  without hand-built netlink packets or an async netlink crate.
- PSI from `/proc/pressure/{cpu,memory,io}`, kept separate from iowait.
- Filesystems from `/proc/self/mounts` plus `statfs(2)`, one entry per block
  device (the shortest mount path wins, so bind mounts and btrfs subvolumes are
  not repeated), limited to the
  allow-list in `agent/src/parse.rs`, at most 16. `tmpfs` and `overlay` mounts
  are skipped unless `includeVirtualFilesystems` is set.

Procfs files are reopened each sample into bounded buffers. The baseline agent
has no per-process polling, async runtime, BPF, web server, or dynamic
libraries.

`seq` is `floor(monoMs / 1000)` and the boot id comes from the kernel, so a
process restart within a boot continues the sequence without a state file.
`sampleIntervalMs` has a 15,000 ms minimum, which matches the raw history step
and keeps `seq` unique.

## Collection profiles

A host's registration may hold a collection profile. `cloudflare/src/collection.ts`
defines the profiles, their bounds and the freshness rule;
`fixtures/collection/settings.json` holds the receiver and the agent to the same
numbers.

| Profile | Sample | Upload | Request timeout | Queue | Stale after | Offline after |
| --- | --- | --- | --- | --- | --- | --- |
| `persistent` | 15 s | 30 s | 10 s | 16 | 45 s | 105 s |
| `economical` | 60 s | 300 s | 10 s | 120 | 450 s | 1,050 s |
| `ephemeral` | 15 s | 20 s | 5 s | 64 | 35 s | 75 s |

`POST /api/v1/admin/hosts` takes an optional
`collection: { profile, sampleIntervalMs?, uploadIntervalMs?, requestTimeoutMs?, maxQueueSamples?, families? }`,
and `PATCH /api/v1/admin/hosts/:id` with `{ "collection": ... }` sets it, or clears
it with `null`. The upload interval must exceed the sample interval by 5 s, and the
queue must hold one upload interval. The answer and `GET /api/v1/hosts` carry the
resolved settings.

A host without a profile keeps every earlier rule and response: online for 45 s
after a receipt, and no `collection`, `freshness` or `staleAfterMs` field. A host
with one is judged by the receiver's clock only. It is stale after its upload
interval plus a tolerance (the largest of 15 s, one sample interval and half an upload
interval, at most 5 minutes) and offline after three upload intervals plus that tolerance.
`freshness.state` is `reporting`, `stale`, `offline`, `awaiting-first-observation`,
or `unknown`: an overdue host whose newest upload was refused, for example because its
clock is too far off, or a revoked host. `online` is true only while it is reporting.

The registration decides, not the upload. An agent that runs at another pace is
still judged by the registered interval: one that uploads less often reads stale
between uploads, one that uploads more often stays reporting. `observedSampleIntervalMs`,
the median of recent samples, shows the difference, and `statsctl check hosts`
warns `cadence_mismatch`.

History uses the larger of the storage tier's step and the host's sample interval.
Coverage is counted against that interval, so one sample a minute is full coverage for
an economical host, and a wider gap stays a gap. After a profile change the new
interval applies to the whole window, while stored rollups keep the coverage they were
written with. A window that spans the change can therefore show too little coverage, or
gaps, on one side of it.

## Guests

A virtual machine registered as a host shares its machine's hardware. `PATCH /api/v1/admin/hosts/:id`
with `{ "guestOf": "<host id>" }` records the machine it runs on, and `null` clears it; a
request carries `collection` or `guestOf`, not both. The machine must be registered, not
retired and not a guest itself, and a host with guests cannot become one. Hosts and
`GET /api/v1/hosts` carry `guestOf` when it is set. Purging the machine clears it. The Hosts page folds
guests under their machine and leaves them out of the totals; freshness, history and
`statsctl` treat them like any other host.

## Host retirement

A registration is one machine's life. A reboot keeps it; a new machine gets a new
registration, also when it reuses a name, so the host ID is the identity.

`POST /api/v1/admin/hosts/:id/retire` with `{ "reason": ... }` (1 to 200 printable
characters) ends it. It needs the same authorization as the other host administration, so
a host's own token cannot retire it, and Stats never retires a host by itself, however long
it is silent.

- The token is refused from then on. Uploads still queued on the host are lost, so retire
  it after its last upload.
- The host leaves `GET /api/v1/hosts`, which then carries `retiredHosts`, the number it
  leaves out. `GET /api/v1/hosts/retired?name=&limit=&before=` pages the retired ones,
  newest first, up to 500 at a time; `next` is the `before` of the next page.
- `GET /api/v1/hosts/:id` and the host's latest, system and history reads keep working.
- Retirement is final. Rotating the token or changing the profile answers `409`. A
  repeated retirement answers the first time and reason, so it is safe to retry.
- A service keeps a retired host it already lists and cannot gain one. Retired hosts do not
  count towards its 64, but the whole list holds at most 200, which fits one 8 KiB update.
  At 200, drop hosts that retired more than 7 days ago: their events have expired. A deploy
  marker cannot name a retired host.

### Host use

`GET /api/v1/hosts/:id/usage?fromMs=&toMs=` summarizes one host over a window: mean and peak
of CPU, memory, pressure, and its busiest disk, filesystem and network interface. It reads every stored
rollup, minutes for up to a day and hours for more, because `/history` leaves points out to fit a
chart. `coveredMs` of `expectedMs` says how much samples cover while the host was registered and
not retired. A level that no sample carried is null and listed in `unavailable`. These are the
whole machine's levels, never one workload's.

### Reconciling registrations

A controller reconciles after a crash or a lost answer by reading `GET /api/v1/hosts` and
retiring each of its own hosts that its records do not hold as running. That includes a
registration whose creation answer it never received.

A retired host's samples and rollups expire by the same windows as any other host's. What
stays is its registration, its last system facts and its history version, under 1 KB in
total, until someone purges it.

## Receiver

`handleStatsRequest` in `cloudflare/src/core/http.ts` is the whole routing
table. `/health` is public. `POST /ingest/v2/batches` with a token-shaped
bearer, the STB2 media type, no content encoding, and a declared length within
the cap is read as bounded bytes, decoded (`src/ingest/frame.ts`),
authenticated against the host's verifier, validated per sample and normalized
to the stored JSON shape (`src/ingest/sample.ts`), and answered with an STA2
acknowledgment (`src/ingest/ack.ts`). Any request to the retired
`/ingest/v1/batches` answers `410 Gone`.

Every other path that serves assets or data first passes the auth decision, so a
cache hit cannot bypass authorization. Methods other than GET and HEAD on
non-API paths are rejected before routing. `/api/observe/<service>/*` passes
the same check and answers `404` for a name that is not a registered service.
Its only write is an issue's resolve or reopen, which must be same-origin.

`cloudflare/public/llms.txt` is an ordinary asset, so it passes the auth gate; it
tells an agent how to read the API. `cloudflare/vite.assets.config.ts` copies
`docs/protocol.md` and `docs/architecture.md` into the assets, the two files
`llms.txt` links to; no other doc is served.

The `/api/v1/` routes are defined in `cloudflare/src/core/installation/installation.ts`.
History routes return [history frames](#history-frames); other responses use JSON.

Authorization boundaries:

- **Humans and tagged machines** reach Stats only through the tailnet. In
  `gateway` mode the gateway strips client-supplied identity headers, resolves
  the peer with tailscaled `whois`, and forwards `Stats-Gateway-Secret` with
  `Stats-Tailnet-Identity: user:<login>` or `tags:<tag:a,tag:b>`. The receiver
  compares the secret in constant time and validates the identity shape. The
  tailnet policy decides which devices reach the gateway; there is no login
  allowlist.
- **Hosts** send `Bearer nft_<43 base64url chars>`: 32 random bytes, stored only
  as a SHA-256 verifier, compared in constant time, bound to one host id, and
  individually rotatable and revocable. Rotating a revoked host clears the
  revocation.
- **Deploy scripts** send a service's deploy token, in the same format and
  stored the same way, only to `POST /ingest/services/:name/deployments`.
  That route never checks gateway or Tailscale identity, like ingest.

Revocation keeps the host row, verifier, and telemetry, so history stays
readable. Rotating the token undoes it, while [retirement](#host-retirement) is final. Purge
deletes the host row, raw samples, and rollups in one
transaction.

Responses carry a self-only CSP, `frame-ancestors 'none'`, `nosniff`, and
`no-referrer` (`SECURITY` in `http.ts`).

### Operations

Each instrumented request or background task publishes one `operation` message
on the `stats.observe` diagnostics channel (`src/operations.ts`,
`src/observe/producer/channel.ts`). It names an operation id (`host.ingest`,
`host.history`, `cleanup.retention`), the SQLite row account, and the work done:
persisted, duplicate and rejected samples and input bytes for ingest; points,
cells, output bytes and cache result for history; expired rows and backlog for
retention. Retention's `expired` includes index rows, and `backlog` counts
categories; neither is a logical row count.

`SqlAccount` (`src/sql-account.ts`) adds each statement's rows read and written
to its totals once the statement finishes, so the account counts what SQLite
read and wrote, not what the code expected. Application producers send the
external-event protocol in [the integration contract](integration.md).

## Node server

`cloudflare/src/node/main.ts` serves `handleStatsRequest` over `node:http`:

- **Storage.** One `InstallationCore` on a `node:sqlite` file,
  `$STATS_DATA_DIR/stats.sqlite`. One process owns the file, which makes it the
  single writer. Each observation service
  owns `stats.sqlite.observe/<service>.sqlite`, its capacity limits and caches.
  Metrics use `stats.sqlite.metrics/stats-infra.sqlite`. File-backed databases
  use WAL, FULL synchronous writes, exclusive locks, a one-second busy timeout,
  and a truncating checkpoint every minute.
  The registry opens at most 256 stores, each with an exclusive writer lock.
  A separate scheduler cleans them on startup and follows expiry and backlog,
  with an hourly maintenance ceiling.
  Shutdown stops timers before closing databases. Legacy external events and
  rate windows are copied by service; retained coded events establish ownership
  of issue fingerprints and occurrences. Each destination transaction records
  migration completion with its rows, preserving issue state and timestamps.
  The installation file retains all original observation tables, including
  artifacts and rollouts with ambiguous ownership, as a recoverable quarantine
  unavailable through service APIs.
- **Auth.** In the default `tailscale` mode, the server accepts a non-ingest,
  non-health request from a loopback TCP peer or the configured Unix socket
  only when it carries `Tailscale-User-Login`. In `gateway` mode, the shared
  gateway decision verifies the file-backed secret and asserted tailnet identity.
  The gateway must remove client-supplied identity headers and protect access
  to the listener. Both modes authenticate ingest separately by bearer token.
  A non-GET, non-HEAD, non-OPTIONS `/api/v1` request is
  rejected with `403 forbidden` when its `Origin` is not its own origin or
  its `Sec-Fetch-Site` is `cross-site`; the Node server derives its own origin
  from `Host` and `X-Forwarded-Proto`.
- **Assets.** `src/node/assets.ts` serves the Vite output in
  `cloudflare/.build/assets`, with `/` as
  `index.html` and no path outside that directory.
- **Observations.** With a release configured, request and operation events
  enter the bounded application producer and the local `stats` observation
  store. HTTP header and body completion times are separate. A ten-second
  sampler stores process, event-loop, GC, request, delivery, and SQLite
  observations in MetricStore, which keeps them for one day; the first sample
  after a start also cuts a longer table to its newest 8640 rows. The authenticated `/api/v1/runtime` route
  reads the current snapshot even if sampling cannot persist it.
- **Encoding.** History frames are compressed with `zlib` at Brotli quality 5 or
  gzip level 6. Node's Brotli default, quality 11,
  cost 18 to 243 ms of CPU per history frame against 0.2 to 6 ms at quality 5
  for a frame 13 to 23 percent smaller. Caddy does not compress, so
  `src/node/assets.ts` negotiates the coding for text assets (HTML,
  JavaScript, CSS, JSON, source maps, Markdown, text and SVG) with the API
  rule and marks them `Vary: Accept-Encoding`; images are sent as stored.

Service-health probes run every 60 seconds.

Source runs need installed runtime dependencies. See
[Node operations](operations.md#run-on-node) for backup, deployment preflight
and container preflight.

## Services and deploy markers

A service is a named set of agent hosts that deploy scripts report releases
for. Services are rows in the Installation database, created through the admin
API on either target, so adding one needs no redeploy. The code is
`src/core/installation/services.ts`, and both targets reach it through
`handleStatsRequest` in `src/core/http.ts`. The cross-repository contract for
service identity, credentials, health, telemetry, rollback, and correlation is
[the integration contract](integration.md).

`POST /api/v1/admin/services` takes `{ name, hostIds, healthUrl, unit?, lifecycle? }`
as `application/json`, at most 8 KiB, and needs the target's human auth:

| Field | Rule |
| --- | --- |
| `name` | The project id charset: `^[a-z][a-z0-9-]{0,31}$`. A taken name answers `409 conflict`. |
| `hostIds` | 1 to 64 distinct ids of existing hosts that are neither revoked nor [retired](#host-retirement), stored sorted. |
| `lifecycle` | Optional: `continuous` (the default) or `finite`, for work that runs to an end. See [finite services](integration.md#finite-services). |
| `healthUrl` | Required for a continuous service. See the [health contract](integration.md#4-health-semantics) for URL and response rules. |
| `unit` | Optional. A systemd unit or container name: `^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$`. |

It answers `201` with the service, `deployToken`, and `ingestToken`. Both
tokens are in that response only. The server keeps their SHA-256 verifiers in
`services.token_hash` and `services.ingest_token_hash`, and neither can be read
back. `POST /api/v1/admin/services/:name/rotate` returns `{ "name", "deployToken" }`;
`POST /api/v1/admin/services/:name/token/rotate` returns `{ "name", "ingestToken" }`;
`DELETE /api/v1/admin/services/:name` removes the service, both verifiers, and
its markers. `PATCH /api/v1/admin/services/:name` takes `application/json` with any of
`hostIds`, `healthUrl`, `unit` and `lifecycle` under the creation rules; `null` clears
`unit`, and `healthUrl` of a finite service only. Omitted fields keep their stored
values. Credentials and markers are unchanged. `statsctl service update` sends
this request. Each token authenticates only its own route.
`GET /api/v1/services` answers `{ "services": [...] }`, and
`GET /api/v1/services/:name` answers one service; neither carries a token.
Both expose the latest recorded health result. A legacy service without a URL
reports `missing`; a service without a completed probe reports `unprobed`.
See the [health contract](integration.md#4-health-semantics) for probe timing,
classification, and bucket aggregation.

`GET /api/v1/hosts/:hostId/services?fromMs=&toMs=` reads that host's cgroup
service counters (the agent's `services` group) from its rollups. Windows within
minute retention and at most two days use one-minute rollups, otherwise hourly
ones; the step is a whole number of rollup buckets giving at most 360 points.
Each point carries `cpuCores`, `memoryBytes` (mean `memory.current`) and
`ioBytesPerSec` (read plus write), or `null` where the agent reported nothing.
Names are the agent's service names, so a registered service's resources are
the series with its name on its hosts.

`GET /api/v1/services/:name/health?fromMs=&toMs=` answers the service's probe
history as at most 60 bars: five-minute probe samples for windows inside their
seven-day retention, hourly rollups (whose `up` is the hour's minimum) beyond.
Each bar has `probes`, `up` and `meanMs`; a bar with no probe result has
`probes: 0` and `meanMs: null`.

`GET /api/v1/services/:name/health/transitions` answers the probe's state
changes, newest first, with no query parameters. A row (`atMs`, `status`,
`httpStatus`, `reason`) is written when a probe's status, HTTP status or
reason differs from the last row, or when the service has none. Rows are kept
for 7 days and at most 200 per service; each service's newest row at or before
the 7-day cutoff is kept, because it says what state the service was in when the
retained window starts. The oldest row is the oldest kept, not necessarily a change. Changing a service's health URL or deleting
it clears them. They start when the server first records a probe after it gained
the table. The table (`service_probe_transitions`, schema version 12) joins the
installation export, so an export from an earlier release does not import into
this one: take an export before the first start of the newer release.
`statsctl service check` prints them.
Both shapes carry an optional `latestDeployment` with the latest retained
deployment summary. It is `{ status: "none" }` when no retained deployment
exists, `{ status: "unavailable" }` when the summary could not be computed,
or `{ status: "available", deployment, versions }` with the deployment the
history reader would return first and only the version metadata it references.
A summary failure never fails the list. `GET /api/v1/projects` carries the
same optional field with project deployments, and the Node target's empty
project list behaves the same way.

`POST /ingest/services/:name/deployments` records a deploy marker. Its only
credential is `Authorization: Bearer <deploy token>`. It skips gateway and
Tailscale identity checks, so a deploy script on any tailnet host can reach it,
as an agent reaches ingest, while `GET /api/v1/services/:name/deployments`
needs identity. A `POST` to that `/api/v1` path answers `405`. Rejections, all before
any write:

| Check | Answer |
| --- | --- |
| No bearer token in the token format | `401 unauthorized` |
| `Origin` or `Sec-Fetch-Site` names another site | `403 forbidden` |
| `Content-Type` is not `application/json` | `415 unsupported_media_type` |
| Body over 8 KiB, declared or streamed | `413 too_large` |
| Unknown service, or a token that is not the service's | `401 unauthorized`; the two are indistinguishable |
| Bad JSON, an unknown key, or a field outside its rule | `400 invalid_request` |
| A host outside the service, or unknown, revoked or retired | `400 invalid_request` |

The body is `{ markerId, version, message?, hostIds, atMs? }`:

- `markerId` is the client's idempotency key, `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`.
- `version` is what was deployed, `^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$`, such as a commit or a semver.
- `message` is at most 1000 characters; control characters become spaces, as Cloudflare deployment messages do.
- `hostIds` is a non-empty subset of the service's hosts.
- `atMs` is the activation time, epoch milliseconds. It must fall within the
  30-day marker retention and no more than 5 minutes in the future. When
  absent, the server stamps the receive time.

A new marker answers `201` with
`{ service, markerId, hostIds, deployment }`. `deployment` is a `Deployment`
from `src/deployments/model.ts`:

- `id` is a UUID derived from SHA-256 of the service name and `markerId`;
- `atMs` is the request's `atMs` when present, else the server receive time;
- `source` is `"marker"`;
- `versions` is `[{ id: version, percentage: 100 }]`;
- `deferred` is `false`.

A marker is unique on `(service, markerId)`. A repeat with the same
`version`, `message`, set of hosts, and `atMs` answers `200` with the stored
marker, its original `atMs` included. A repeat that carries `atMs` must match
the stored marker's `atMs`; a repeat without one matches regardless, so
markers recorded before `atMs` existed keep their retry behavior. A repeat
that differs in any compared field answers `409 conflict` and changes
nothing. A deploy script that records the activation time can therefore
retry a marker safely, and a delayed retry keeps the activation time, not
its own receive time.

`GET /api/v1/services/:name/deployments` answers the project deployments
route's `DeploymentHistory` shape. `projectId` and `worker` are the service
name, `enabled` is `true`, `sync` is `null`, and `versions` is `[]`. The added
`markers` array maps each deployment id to its `markerId` and `hostIds`.
Deployments are newest first, at most 1000 from the last 30 days. Ties at the
same millisecond list the later-recorded first. The alarm deletes markers
older than 30 days in batches of 1000.

`decodeDeploymentHistory` in `src/deployments/decode.ts` requires UUID
version ids, so service histories go through
`decodeServiceDeploymentHistory` in `src/deployments/service-decode.ts`, which
accepts marker versions such as a commit.

### Service comparison

`GET /api/v1/services/:name/deployments/:id/comparison?window=1h|6h|24h`
(default `1h`) compares one marker with the marker before it, with the project
comparison's windows, settling, and baseline rules. `gateDeployment` in
`src/deployments/compare.ts` is the shared part: the before window ends at the
bucket the marker landed in, the after window starts one full bucket later, and
a marker with no earlier marker at least one window before it, a split or
overlapping deploy, or an after window not yet settled withholds a verdict
with a reason code. The service settle time is 15 minutes
(`SERVICE_SETTLE_MS`), because agents report continuously and no collector has
to catch up. `compareServiceDeployment` in
`src/deployments/service-compare.ts` supplies the metrics. The response is a
project `DeploymentComparison` (invocation counts are `null` and
`analyticsInvocations` is empty) plus:

- `hostIds`, the hosts named in the marker, which are the hosts compared;
- `sources`, `[{ source: "hosts" | "cgroup" | "probe" | "application", status: "available" | "unavailable", detail }]`,
  always in that order; an available `cgroup` names the metrics it supplied,
  and an available `application` names the successful event count and
  operation count and says the ratios are per observed work. An unavailable
  `hosts`, `cgroup` or `probe` names the window it lacks: reported before the
  marker only, after it only (no baseline), or neither, and while the after
  window is still open it gives the time it closes. On a target that runs no
  health probes, `probe` says so;
- `applicationSuppression`, `null` or `{ code, detail }` with `code`
  `application-truncated` (the event read for both windows reached its 5,000-event limit, `APPLICATION_EVENT_READ_LIMIT`, or starts at or before the newest raw event removed by age or the cap) or
  `application-unavailable` (the target has no reader, or the observe store did
  not answer). Either one withholds every application-derived value: `work` is
  empty, no `application.*` metric is returned, and `application` is
  `unavailable`. A policy on an application metric is then `insufficient-data`
  with that code as its reason. Host, cgroup and probe levels are unaffected;
- `applicationCoverage`, `null` when suppressed, otherwise `{ before, after }`
  with `{ buckets, bucketsWithEvents, emptyBucketsWhileUp, completeness,
  unrecorded }` per window. `emptyBucketsWhileUp` counts five-minute buckets
  with no application event in which the health probe was up or the service's
  cgroup reported. `completeness` is `complete` only when every reported
  producer has checkpoints bracketing the window, unchanged dropped counts,
  empty queues at both boundaries, and contiguous sequences reconciling the
  accepted-count difference. Reads include one five-minute bucket of padding
  on each side and retain the existing event cap. Missing checkpoints, legacy
  events and unaccounted sequences keep completeness `unproven`, or
  `gaps-observed` when an up bucket has no events. Completeness covers reported
  producer sessions. It cannot discover a producer that never reported;
- `producerCoverage`, the [expected, reported and missing producers](integration.md#producer-coverage)
  of each window.

Resource metrics are levels, each the mean of five-minute buckets in the
window, and a bucket counts only when every compared host reported at least
150 s of it. Application metrics come from the service's external event
stream, read through the observe service for the two windows:

| Metric | Source |
| --- | --- |
| `host.cpu` (user + system, %), `host.memory` (used, %) | host one-minute rollups |
| `host.pressure.cpu`, `.memory`, `.io` (PSI some, 60 s average, %) | host one-minute rollups |
| `host.net` (rx + tx excluding `lo`, B/s), `host.disk` (read + write, B/s) | host one-minute rollups |
| `service.cpu` (cores), `service.memory` (`memory.current`, B), `service.io` (read + write, B/s) | the service's cgroup in host one-minute rollups, from agents configured with the service |
| `probe.health.ms`, `probe.health.failure` (%) | service health probes, only when `healthUrl` is set |
| `application.<operation>.duration` (ms per successful event), `application.<operation>.failure` (%) | external events whose `outcome` is `ok` for the duration; all outcomes for the failure share |
| `application.<operation>.<work>.duration` (ms per unit), `.cpu` (CPU-seconds per unit), `.io` (B per unit) | successful external events with that work key in every event; `.cpu` and `.io` only when one operation owns the service's cgroup in that window |

`.cpu` and `.io` divide a window's cgroup resource by the work the events
reported, so they are per observed work, not per completed work: their metric
carries `basis: "observed-work"` and a label reading "per observed". When either
window has `gaps-observed` coverage they are `null` with `reasonCode`
`application-gap`, since a missing event would inflate the ratio. `.duration`
sums only observed events and is unaffected. `statsctl verify --service` adds
the `application-gap`, `application-truncated`, `application-unavailable` or
`observed-work` reason to the verdict.

A cgroup metric supersedes its host counterpart (`service.cpu` for `host.cpu`,
`service.memory` for `host.memory`, `service.io` for `host.disk`) only when it
has a value in both windows; the host row then stays in the response, listed
after the others and marked `supersededBy` the cgroup metric. Otherwise the
host metric stays unmarked and the cgroup metric is left out, so an agent rolled out between the windows never yields a
cgroup comparison against nothing. A cgroup bucket also needs 150 s of cgroup
counter coverage. Network and pressure have no cgroup counterpart and stay
host-level.

Hosts are averaged, so a host that has no bucket makes that bucket absent. A
window needs 75% of its buckets, as probe metrics do for projects. A metric
with no value in a window is `null`, never zero, and its verdict is
`insufficient-data`. When no metric has a value on both sides, the comparison
carries the reason code `no-data`. An application work counter is complete only
when every successful event of that operation in the window reports the key; a
missing key, a missing side, or a cgroup shared by more
than one operation makes the affected per-work metric `null` with a reason.
When the deployment gate withholds the comparison, application ratios are
`unavailable` rather than shown with a confounded verdict. The warnings state
that resource levels and per-work ratios are descriptive, not causal, and that
host metrics include every process on the host (and, when cgroup metrics were
used, that those cover only the service's unit).

Probes on the Node target run on the scheduler port every five minutes, on the
bucket boundary (`src/node/probes.ts`), with `runProbes` from
`src/projects/probes.ts`. `InstallationCore.collectServiceProbes` writes
`probe.health.up` and `probe.health.ms` to `project_samples` under the owner
`service:<name>`, which cannot collide with a project id. The Worker target
runs no service probes (`InstallationPorts.probesServices` is `false`), so a
service's probe source is `unavailable` there and says the target runs no
probes.

## Storage and rollups

One Durable Object per installation holds the host tables below and the project
tables in [Cloudflare projects](#cloudflare-projects), created with
`CREATE TABLE IF NOT EXISTS` in `src/core/installation/schema.ts`:

- `hosts`: credentials, revocation, retirement (schema version 15), the machine a guest runs on (schema version 16), last receipt, and the
  rate-limit window.
- `host_history_versions`: a per-host version advanced by ingest and when retention removes rows of that host,
  used for history ETags.
- `host_system`: the latest `system` object per host and when it arrived.
- `samples`: raw samples for 48 hours, unique on `(hostId, bootId, seq)`. The
  payload is the sample's canonical JSON (decimal-string counters, sorted
  keys), the same text the v1 JSON protocol stored; the binary ingest format
  does not reach storage, and duplicates compare this text.
- `rollups`: keyed by `(hostId, resolution, bucket)`; one-minute buckets for
  7 days and hourly buckets for 30 days.
- `rollup_pending_hours`: `(hostId, hour)` pairs whose hourly rollup lags its
  minutes (schema version 10).
- `services`: one row per service, with its deploy and ingest token verifiers
  and its host ids as a sorted JSON array (schema version 9).
- `service_deployments`: deploy markers keyed by `(service, markerId)`, with
  the `Deployment` JSON and the marker's host ids, for 30 days.

Rollups store counter delta sums with the interval each device covered and
gauge sums with counts; they never average counters. A device rate divides by
its own covered interval, so a missing sample is a gap rather than a lower
rate; swap in and out sums carry their own covered interval the same way, and GPU energy carries the interval it covers. GPU residency and system power readings sum as plain deltas. Block histograms sum bucket counts and totals and keep the observed
minimum and maximum; percentiles come from bucket upper bounds and are not
exact. A service's cgroup counters (`services` in a sample) roll up per service
name: `cpuUsec` and the io byte sums each carry the interval they covered, and
`memoryCurrent` is a gauge; a payload with no service reading has no
`services` key, so host-only rollups are unchanged. A late sample rebuilds its minute, the minute
of the following sample, and marks every hour those minutes fall in pending.
Ingest rebuilds minutes only. A pending hour is rebuilt from its minutes
before any hourly read of that host and on every alarm, at most 1000 pending
hours per pass, so an hourly row equals a rebuild from its minutes whenever
it is read. Rebuilding the hour on every ingest instead parsed up to sixty
minute payloads per batch; on 2026-11-09 that was about two thirds of the
rows `host.ingest` read. A bucket with
less than 80% of its span covered by usable intervals is marked partial.

A Durable Object alarm finalizes pending hours and deletes expired rows in
batches of 1000 per tier. It never repairs or invents data.

History picks raw when the window starts within 48 hours and spans at most 12
hours, one-minute rollups within 7 days, and hourly rollups beyond, so a zoomed
window reads finer data than the preset range it came from. Windows longer than
12 hours use one-minute rollups even inside the raw retention, because raw
sampling would be downsampled to about the same resolution after the 900-point
cap. Results are downsampled to at most 900 points and carry a `stepMs`, with
fractions rounded to three decimals.

A preset range ends at the current 15-second raw step. While the Durable
Object stays alive it keeps each host's raw rows as computed chart points,
parsing a sample once and afterwards reading only that host's rows past the
highest `rowid` it has seen. A host's rows reach back as far as the longest
window asked of it since they were loaded and no further, so a host polled at
one hour keeps one hour; a request reaching further back, or arriving after
every kept row has aged out of its window, loads the window again. At most
16,000 rows are kept across hosts, with the least recently read host dropped
first. A late sample, which rewrites the next sample's delta,
drops its host's rows; a purge and an alarm that deleted rows drop all of
them, so the next read parses its window again. On top of that it keeps the
last four windows it served, keyed by the host's history version, and builds a
window's kinds as they are asked for, as typed columns rather than point
objects; a request serializes those columns, and the frame is not cached. The dashboard asks for all five kinds in
one batched history request on each refresh. Summary points carry `cpuCount` and
`uptimeMs`; the dashboard reads a fall in uptime as a reboot.

History responses carry an `ETag` derived from the last host ingest or the last
collector run, plus the requested window and kinds (a host's range window also
carries its resolved end and resolution) and the frame format
(`:stc1`), so a validator never matches a different representation. The match
is weak, so a `W/` prefix added by an intermediary still revalidates. The
dashboard sends `If-None-Match` and reuses its decoded history on `304` (retaining at most 32 entries and 8 MiB per history cache), so a
poll that finds no new source data returns before building history. The `304`
carries `ETag` and `Vary: Accept-Encoding`, never `Content-Encoding`.

### History frames

A history response is one binary frame with content type
`application/vnd.stats.history.v1`: a 16-byte header, a bounded JSON
descriptor, then little-endian numeric columns. Cloudflare's edge does not
compress custom content types, so the Worker compresses the frame itself: it
sets `Content-Encoding` to `br` when the request's `Accept-Encoding` allows it
(quality above zero, `*` included), else `gzip`, else leaves the body as is, and
adds `Vary: Accept-Encoding` to every `200` and `304`. The same rule covers
JSON reads of hosts, projects, services and observations. Responses to writes are never
compressed, because some carry a new token. The
Worker hands the runtime an uncompressed body with the header and the runtime
compresses on the wire (`encodeBody: "automatic"`, the default). Errors on
API routes stay uncompressed JSON. The security headers and
`Cache-Control: no-store` apply as to every API response.

Header: ASCII `STC1`; version `1` and flags `0` (u16 each); descriptor length
and total frame length (u32 each). The descriptor is
`{metadata, tables: [{name, rows, columns}]}`; a column is `{name, type,
nullable}` with `type` `f64`, `u64`, or `u8`, or `{name, type, ref}` when it
shares an earlier column's values (every kind of one host shares one `atMs`
axis where the axes match). Each table's data follows the descriptor, every
column padded to eight bytes: a validity bitmap (least-significant bit first,
set means present) when `nullable`, then the values, with zero in every absent
slot. An absent cell is missing, never zero. Unknown versions, flags, fields,
non-finite numbers, nonzero padding, and trailing bytes are rejected.

`metadata` is `{format: "stats-history", node}`. A node is one of:

- Host `summary`: `{form: "points", metadata, series: [{metadata: {}, table}]}`.
  `metadata` is `{hostId, range?, kind, fromMs, toMs, resolution, stepMs}`.
  Columns are the flattened point fields (`atMs`, `coverageMs`, `partial`,
  `cpu.user`, `mem.pressure.warnPct`, ...). An optional object such as `psi` or
  `cpu` is a `u8` presence column, 1 where present; its fields are `f64`
  columns present only where the object is. `partial` is `u8` 0 or 1. Field
  names are fixed per kind in `cloudflare/src/binary/history.ts`.
- Host `disks`, `nets`, `filesystems`, `block`: `{form: "series", metadata,
  series: [{metadata: {id, name?}, table}]}`, one table per device with its own
  `atMs`, so a device that appears or disappears has no cell for the rows it
  was absent.
- Project metric kinds: `{form: "metrics", metadata, table}` where `metadata`
  is `{projectId, range, kind, fromMs, toMs, stepMs}` and the table has one
  `f64` column per metric, named by the metric, row `i` at `fromMs + i *
  stepMs`.
- Project `collector`: `{form: "collector", value}` with the run list as JSON,
  since run details are text.
- A bundle: `{form: "bundle", metadata: {hostId} | {projectId}, entries:
  [{name, node}]}`, one entry per requested kind, in request order.

Floating-point values are exact binary64; host histories are rounded to three
decimals before they are written, as the JSON they replaced was. The dashboard
validates a whole frame once (`openHistory`) and reads columns directly; point
objects are never rebuilt. See [binary-history.md](binary-history.md) for limits,
measurements, and test coverage.

One object per installation keeps exactly-once storage and rollups in one
transactional store. Revisit it on measured per-object contention or the
Durable Object storage ceiling.

## Dashboard

The project routes load their implementation from the declared
`projectSource` capability. Native pages use the service catalog; Cloudflare
project and billing modules load only for that adapter. Disabling collection
does not change which catalog owns historical data.

The native overview reads the compact application summary and deployment
markers. It renders request traffic, failures, mean and maximum wall time,
current open issues and observed time by operation. Full event payloads load
when Requests opens; issue details and deployment comparisons load when their
sections open. Refresh keeps the last successful data visible and reports a
read failure; a changed time window clears data from the previous selection.

Application summary SQL combines whole-minute and whole-second cells from
`observe_application_rollups` with fractional boundary events from
`observe_application_projection`. The projection stores one scalar row per
canonical event. Canonical mutation triggers maintain the projection, whose
triggers maintain both rollup resolutions in the same transaction. Deleting a
raw event removes its projection row and its second cell but leaves the minute
cell, which expires by its own age. A window that starts at or before the newest
removed event widens to whole minutes and reports the widened bounds. Raw events
are immutable. The schema transaction creates and backfills this state once;
later activations skip the backfill. [Observe](observe.md) describes the cap and
the removal floor.

Scalars retain the original JSON expressions' nulls. HTTP status uses an internal
zero sentinel that reads convert to null. Operation keys distinguish null from
empty text. Canonical payloads, duplicate identity and complete summary responses
remain unchanged. Logical backups omit the projection, which an import rebuilds
through the insert trigger, and include the rollups and the
`observe_external_retention` row, which raw events can no longer rebuild.

`cloudflare/src/client/` is a Solid application built by Vite's client
environment and charted with uPlot. `api.ts` decodes every response once at the
boundary; request failures stay in the typed `ApiFailure` channel. A history
response is validated once and wrapped in tables (`columns.ts`, `history.ts`): a
time axis plus named numeric columns whose absent cells are `null`, converted to
chart arrays only for the columns a view reads. `state.ts` owns the range, zoom
stack, and live-refresh state; `chart-data.ts` aligns series onto a shared time
grid, passing through series that already share a gap-free axis. Host and fleet histories refresh every 15 seconds (fleet system metadata loads on mount, when a host enters the visible page, and on manual refresh);
a hidden tab does not refresh, and a tab that becomes visible at least 15 seconds
after the last refresh refreshes at once while live and unzoomed.
Project data, the project list and service health bars refresh every five
minutes to match the collector cron, while the manual Refresh button is immediate. Routes are `/`
for hosts, `#/projects`, `#/host/:hostId`, `#/project/:projectId`, `#/services`,
and `#/service/:name`. When `projectSource` is `services`, the primary
navigation has no Projects entry: `#/projects` and `#/project/:id` redirect to
`#/services` and `#/service/:id`, the services list orders services worst first with their probe time, work, results,
time and last deployment, and a service page has Overview, Resources
(health bars, then per-host cgroup CPU, memory and disk I/O), Deployments (release facts, marker
comparison, application work and open issues), Errors and Signals. Overview reads the
window's summary, then at most the newest events of that same window from `/external`, and
says how many of the window's events it holds. Its headline figures come from the summary; the plot, the
result chips and the operations table describe only the loaded events.
A host page whose agent reports cgroup services lists them with their CPU,
memory and I/O after the host charts. The
browser never sees a host token or an operator secret. Each route is its own lazy chunk. Chart code (uPlot) loads only when a chart
renders: the projects overview fetches it when a row first expands its trends,
and the project page fetches its errors, requests, trace, and modal views when a
section or modal first opens. On the Cloudflare adapter, health and issue counts
for the header pills stay eager. Its initial cost ledger already renders charts, so uPlot
is required there. During the completed frontend work, the owner set its payload
budget to 95% of the recorded baseline. Later accepted integration growth is
recorded in the [frontend measurements](https://github.com/joshuarli/stats/blob/e2985414/docs/frontend-efficiency.md#dashboard-integration-record).
Preserve the useful default ledger selection rather than reviving the obsolete
uPlot-exclusion gate. [Frontend measurements](https://github.com/joshuarli/stats/blob/e2985414/docs/frontend-efficiency.md) explain the
original budget and rejected deferral experiments.

Async loading keeps the existing `loadQuery` and `createUpdateEffect` helpers
with Solid's `createMemo` ownership and abort cleanup. A failed refresh retains
data only for the same query key; a change of subject, range, zoom or fleet page
must not show the previous query's data under the new label. Observation results
remain keyed to their subject. History caches are bounded to 32 entries and
8 MiB each, counting retained backing bytes and unaligned decode copies. A `304`
touches recency; a mismatched `304` ETag gets one unconditional retry. Only the
newest-started request may install a result, and finished requests leave no
per-path ordering state. These are in-memory, origin-scoped caches, not a
persistent global decoded-table cache.

Each fleet history loader uses a rolling four-worker pool, starting a replacement
as each request settles. Metadata is reused per mount and refreshed for new
visible hosts or manually; metric sorting can load histories for all matching
hosts. Charts use `setData` for values and `setScale` for view changes, rebuilding
only when construction fields change. Disposal releases plots, observers and
synchronization ownership. Preserve deep links and both deployment targets when
deferring initially absent views.

An observed project's selected cost-ledger route can open Requests with the
same full route label. Ledger figures use the settled cost window; Requests
uses the visible telemetry window and retained traces. If that exact label is
absent from the telemetry window, the explorer reports the missing match and
does not display other routes' traces as evidence. Non-observed projects and
ledger items without a route identity have no such navigation.

Each summary tile shows its latest value, where that value sits between the
metric's elevated and critical limits, and its peak; a tile past a limit gets a status-coloured edge and tint, and
the host's eight tiles share one row. The Hosts table draws every reporting host in
absolute units on one scale per column: CPU in cores with load beneath it, GPU
busy time as a share of that host's own GPU, memory in bytes, disk
read/write and network in/out as mirrored pairs, then free disk space. The shaded part of a CPU or
memory cell is that host's own capacity. A host that is not reporting is listed below the
table without a graph. Search, status filters and paging appear with more than ten hosts. Pressure panels share
one control for the kernel's 10 s, 1 min, or 5 min PSI average and show the
coverage-weighted mean and peak for the visible range. Chart cards are laid out in aligned
two-column rows so both cards in a row start at the same top edge; the host's
CPU, memory, OS, kernel, agent, and uptime facts live in a hover card beside
its name rather than on the page. A chart's axis fits its data, and an elevated limit is
drawn only once the data reaches half of it. Periods outside a chart's limits
get a tinted vertical band, and hovering one shows its peak, range, and
duration. On project pages the newest buckets, which the collector has not yet
settled (`PROJECT_SETTLE_MS` in `src/limits.ts`), are shaded as still arriving.
The project page displays one section at a time. An explicit URL `section`
selects it even when the URL retains a `deployment`, `issue`, or `route`.
Without `section`, those legacy detail links select their associated section;
the older `open` parameter is also supported. Selecting the current section
leaves it open, and hash navigation and browser history update the active
section. Deployment comparisons, issue occurrences, and the request explorer
load only while their sections are active. Long lists
show their first rows and a "Show more" control, so the page scrolls as one
page. Widgets collapse, and the choice persists in `localStorage`. `make preview` serves the
built client from the captured API fixtures with a frozen clock.

## Non-goals

Per-process profiling, continuous event streaming, eBPF-only observability,
OpenTelemetry, PromQL, Grafana, log search, traces beyond the 7-day
per-invocation records of the [observability product](observe.md), alert routing, arbitrary
queries or unbounded ranges, cgroup or guest semantics beyond the observed
host, and multi-tenant SaaS.
