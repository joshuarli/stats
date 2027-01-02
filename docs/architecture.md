# Architecture

The Rust agent posts STB2 batches over HTTPS. The XSH server process in
`packages/xsh-server` receives them, stores host telemetry and observations and
serves the JSON API, binary history frames, dashboard pages and assets behind
the [tailnet gateway](operations.md#production-in-the-threadripper-guest). The
[wire protocol](protocol.md) defines both frame formats.

## Source layout

- `packages/xsh-server/` is the process: `server.xsh` binds the listener, runs
  16 request workers and one scheduler and handles startup and shutdown,
  `config.xsh` reads the environment, `http.xsh` reads and writes HTTP/1.1,
  `dispatch.xsh` authorizes requests and routes them to the receiver,
  observation, page and asset handlers, `assets.xsh` serves dashboard files,
  `schedule.xsh` runs the periodic jobs, `observations.xsh` owns the per-service
  SQLite stores beside the installation database, and `worker_state.xsh` keeps
  the shared worker counters and the runtime snapshot.
- `packages/xsh-receiver/` is the installation: `schema.xsh` creates and
  migrates the tables, `wire.xsh` and the `*_record.xsh` and `*_metrics.xsh`
  modules decode STB2 and hold each sample group's rules, `storage.xsh` writes
  samples and duplicate handling, `rollups.xsh` and `hour.xsh` build minute and
  hour rows, `history_window.xsh`, `history_rows.xsh`, `history_series.xsh`,
  `history_frame.xsh` and the per-kind history modules serve STC1 frames,
  `host_admin.xsh`, `host_list.xsh`, `host_details.xsh` and `host_usage.xsh`
  own host registration and reads, `services_admin.xsh`, `service_list.xsh`,
  `service_detail.xsh` and `probes.xsh` own services and health, `comparison.xsh`
  and `comparison_application.xsh` own deployment comparison, `jobs.xsh` and
  `maintenance.xsh` own retention and the maintenance fence, `snapshot.xsh`
  exports and imports the installation logical backup, `routes.xsh` is the
  `/api/v1/` and ingest routing table, `health_check.xsh`, `metrics_store.xsh`
  and `runtime.xsh` serve health and runtime measurements.
- `packages/xsh-observe/` is the observation store: `observe_codec.xsh` and
  `observe_model.xsh` validate and encode events and interval frames,
  `observe_grouping.xsh` and `observe_failures.xsh` group failures,
  `observe_frames.xsh` evaluates log4/1 histograms and frame coverage,
  `observe_schema.xsh` with `observe_schema_sql.xsh` owns the store schema,
  `observe_store.xsh` and `observe_retention.xsh` own ingest and cleanup,
  `observe_telemetry.xsh`, `observe_workloads.xsh` and `observe_incident.xsh`
  own reads, `observe_routes.xsh` is its route entry and `observe_http.xsh`
  holds the path and body rules the server shares.
- `packages/xsh-dashboard/` renders the dashboard from API responses:
  `pages.xsh` is the shared page interface, `model.xsh`, `history_decode.xsh`,
  `metrics.xsh`, `hostdata.xsh`, `service_data.xsh` and `format.xsh` decode and
  derive values, `render_common.xsh`, `render_fleet.xsh`, `render_host.xsh`,
  `render_services.xsh`, `render_service.xsh`, `charts.xsh` and `html.xsh`
  build the HTML, and `packages/xsh-dashboard/assets/` holds the stylesheet, `app.js`, `llms.txt`,
  the favicon and the icons.
- `packages/xsh-statsctl/` is the CLI, run as
  `packages/xsh-statsctl/statsctl.xsh`.
- `packages/xsh-wire/` is the pilot XSH agent and its STB2 and STA2 codecs.
- `packages/xsh-producer/stats_producer.xsh` is the XSH application-event
  producer; `packages/stats-producer/` is the Rust one.
- `agent/` is the Rust host agent; `menu-bar/` is the macOS viewer; `deploy/`,
  `tools/` and `tasks.xsh` hold deployment, tooling and the task entry point.

## Agent

`agent/src/main.rs` parses the command line, `config.rs` loads and validates
the config and token, `linux.rs` samples, `runtime.rs` runs the sampling and
upload threads (each sleeps in `poll(2)` on a pipe the signal handler writes,
so the agent wakes only to sample, upload or stop), `queue.rs` holds unsent
samples, `wire.rs` encodes STB2 request frames and decodes STA2
acknowledgments, and `transport.rs` posts with `h12tiny-client-sync` and
Rustls (Graviola) against the system trust roots. Samples hold native integers
(`model.rs`): counters as `u64`, load averages as thousandths, PSI averages as
hundredths. The JSON form exists only for `--once` and the fixture sources.
The runtime asks the transport to prepare a batch, which encodes the samples
once in order and keeps the longest prefix that fits 65,536 bytes; the samples
after it go back to the front of the queue in order and start the next frame.

A failed upload is logged to stderr with its class and message, rate-limited
to one line a minute while it repeats. A 401 or 403 keeps the batch, backs off
at the 60 s cap, and rereads the token file before each retry; a token
rotation needs only a file replace. Agent-side drops are counted separately
from rejections the server reports.

Sampling sources and filters:

- CPU from the `/proc/stat` aggregate; no per-core series.
- Memory from `/proc/meminfo` `MemAvailable`; swap activity from the
  `pswpin` and `pswpout` counters in `/proc/vmstat`, converted to bytes; load,
  uptime, and CPU count from `sysinfo(2)`.
- Disks from `/proc/diskstats`, whole devices listed in `/sys/block`,
  excluding `loop*`, `ram*`, `zram*`, and `fd*`. Beyond throughput and busy
  time it reads read and write milliseconds, weighted I/O milliseconds, and
  the in-flight count, from which the receiver derives mean read and write
  latency and average queue depth per interval.
- Network from `/sys/class/net/<if>/statistics` 64-bit counters, excluding
  `lo` and, unless `includeVirtualInterfaces` is set, every interface without
  a sysfs `device` link (veth, bridges, tunnels). Sysfs exposes the same
  `rtnl_link_stats64` counters as rtnetlink without hand-built netlink packets
  or an async netlink crate.
- PSI from `/proc/pressure/{cpu,memory,io}`, kept separate from iowait.
- Filesystems from `/proc/self/mounts` plus `statfs(2)`, one entry per block
  device (the shortest mount path wins, so bind mounts and btrfs subvolumes
  are not repeated), limited to the allow-list in `agent/src/parse.rs`, at
  most 16. `tmpfs` and `overlay` mounts are skipped unless
  `includeVirtualFilesystems` is set.

Procfs files are reopened each sample into bounded buffers. The baseline agent
has no per-process polling, async runtime, BPF, web server, or dynamic
libraries.

`seq` is `floor(monoMs / 1000)` and the boot id comes from the kernel, so a
process restart within a boot continues the sequence without a state file.
`sampleIntervalMs` has a 15,000 ms minimum, which matches the raw history step
and keeps `seq` unique.

## Collection profiles

A host's registration may hold a collection profile. `host_admin.xsh` in
`packages/xsh-receiver` defines the profiles, their bounds and the overrides;
`collection.xsh` validates stored settings and the 80% coverage rule;
`host_list.xsh` applies the freshness limits;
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
it with `null`. The upload interval must be at least 5 s above the sample
interval, and the queue must hold one upload interval. `families` is a distinct
list from the names in `collection.xsh` with at least one of `cpu`, `load`,
`mem` and `uptime`. The answer and `GET /api/v1/hosts` carry the resolved
settings.

A host without a profile keeps the plain 45-second rule: online for 45 s after
a receipt, and no `collection`, `freshness` or `staleAfterMs` field. A host
with one is judged by the receiver's clock only. It is stale after its upload
interval plus a tolerance (the largest of 15 s, one sample interval and half an
upload interval, at most 5 minutes) and offline after three upload intervals
plus that tolerance. `freshness.state` is `reporting`, `stale`, `offline`,
`awaiting-first-observation`, or `unknown`: an overdue host whose newest upload
was refused, for example because its clock is too far off, or a revoked host.
`online` is true only while it is reporting.

The registration decides, not the upload. An agent that runs at another pace is
still judged by the registered interval: one that uploads less often reads stale
between uploads, one that uploads more often stays reporting.
`observedSampleIntervalMs`, the median of recent samples, shows the difference,
and `statsctl check hosts` warns `cadence_mismatch`.

History uses the larger of the storage tier's step and the host's sample
interval (`history.xsh`). Coverage is counted against that interval, so one
sample a minute is full coverage for an economical host, and a wider gap stays
a gap. After a profile change the new interval applies to the whole window,
while stored rollups keep the coverage they were written with. A window that
spans the change can therefore show too little coverage, or gaps, on one side
of it.

## Guests

A virtual machine registered as a host shares its machine's hardware.
`PATCH /api/v1/admin/hosts/:id` with `{ "guestOf": "<host id>" }` records the
machine it runs on, and `null` clears it; a request carries `collection` or
`guestOf`, not both (`host_admin.xsh`). The machine must be registered, not
retired and not a guest itself, a host cannot be its own guest, and a host with
guests cannot become one. Hosts and `GET /api/v1/hosts` carry `guestOf` when it
is set. Purging the machine clears it. The Hosts page folds guests under their
machine and leaves them out of the totals; freshness, history and `statsctl`
treat them like any other host.

## Host retirement

A registration is one machine's life. A reboot keeps it; a new machine gets a
new registration, also when it reuses a name, so the host ID is the identity.

`POST /api/v1/admin/hosts/:id/retire` with `{ "reason": ... }` (1 to 200
printable characters) ends it. It needs the same authorization as the other
host administration, so a host's own token cannot retire it, and Stats never
retires a host by itself, however long it is silent.

- The token is refused from then on. Uploads still queued on the host are lost,
  so retire it after its last upload.
- The host leaves `GET /api/v1/hosts`, which then carries `retiredHosts`, the
  number it leaves out. `GET /api/v1/hosts/retired?name=&limit=&before=` pages
  the retired ones, newest first, up to 500 at a time; `next` is the `before`
  of the next page.
- `GET /api/v1/hosts/:id` and the host's latest, system and history reads keep
  working.
- Retirement is final. Rotating the token or changing the profile answers
  `409`. A repeated retirement answers the first time and reason, so it is
  safe to retry.
- A service keeps a retired host it already lists and cannot gain one. Retired
  hosts do not count towards its 64, but the whole list holds at most 200,
  which fits one 8 KiB update. A deploy marker cannot name a retired host.

### Host use

`GET /api/v1/hosts/:id/usage?fromMs=&toMs=` (`host_usage.xsh`) summarizes one
host over a window: mean and peak of CPU, memory, pressure, and its busiest
disk, filesystem and network interface. It reads every stored rollup, minutes
for up to a day and hours for more, because `/history` leaves points out to
fit a chart. `coveredMs` of `expectedMs` says how much samples cover while the
host was registered and not retired. A level that no sample carried is null
and listed in `unavailable`. These are the whole machine's levels, never one
workload's.

### Reconciling registrations

A controller reconciles after a crash or a lost answer by reading
`GET /api/v1/hosts` and retiring each of its own hosts that its records do not
hold as running. That includes a registration whose creation answer it never
received.

A retired host's samples and rollups expire by the same windows as any other
host's. What stays is its registration, its last system facts and its history
version, under 1 KB in total, until someone purges it.

## Receiver

`dispatch.xsh` in `packages/xsh-server` authorizes and routes every request,
then hands the API and ingest paths to `routes.xsh` in `packages/xsh-receiver`.
`/health` is public. `POST /ingest/v2/batches` with a token-shaped bearer, the
STB2 media type, no content encoding, and a declared length within the cap is
read as bounded bytes, decoded (`wire.xsh` and the group modules),
authenticated against the host's verifier, validated per sample and normalized
to the stored JSON shape (`wire.xsh`, `sample_record.xsh`), and answered with
an STA2 acknowledgment (`wire.xsh`). Any request to `/ingest/v1/batches`
answers `410 Gone`.

Every other path that serves assets or data first passes the auth decision, so
a cache hit cannot bypass authorization. Methods other than GET and HEAD on
non-API paths are rejected before routing. `/api/observe/<service>/*` passes
the same check and answers `404` for a name that is not a registered service.
Its only write is an issue's resolve or reopen, which must be same-origin
(`dispatch.xsh`). Observation routes go through `observe_routes.xsh` in
`packages/xsh-observe`.

`packages/xsh-dashboard/assets/llms.txt` is an ordinary asset, so it passes the
auth gate; it tells an agent how to read the API. No other doc is served.

The `/api/v1/` routes are defined in `routes.xsh`. History routes return
[history frames](#history-frames); other responses use JSON.

Authorization boundaries:

- **Humans and tagged machines** reach Stats only through the tailnet. In
  `gateway` mode the gateway strips client-supplied identity headers, resolves
  the peer with tailscaled `whois`, and forwards `Stats-Gateway-Secret` with
  `Stats-Tailnet-Identity: user:<login>` or `tags:<tag:a,tag:b>`. The receiver
  compares the secret in constant time and validates the identity shape and
  length. The tailnet policy decides which devices reach the gateway; there is
  no login allowlist.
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

Responses carry a self-only CSP with `frame-ancestors 'none'`, `nosniff`, and
`no-referrer` (`finish` in `dispatch.xsh`).

## XSH server

`server.xsh` serves `dispatch.handle` over its own HTTP/1.1 implementation
(`http.xsh`):

- **Storage.** The installation database is
  `$STATS_DATA_DIR/stats.sqlite` (`schema.xsh`, schema version 16). Each
  observation service owns `stats.sqlite.observe/<service>.sqlite`
  (`observations.xsh`). Runtime metrics use
  `stats.sqlite.metrics/stats-infra.sqlite` (`metrics_store.xsh`). Every
  request worker opens its own connections to `stats.sqlite` and the metrics
  database; both use WAL, `synchronous=FULL`, immediate write transactions and
  a 5-second busy timeout. A writer that waits out the timeout makes the
  request fail with 500 and the client retries. A lock on `STATS_DATA_DIR`
  (`fs.lock`) keeps a second server or a `drain` run out. The scheduler
  truncates the WAL every 60 seconds and records the checkpoint for the
  runtime snapshot. Shutdown stops the listener after draining admission and
  waits for active requests.
- **Auth.** In the default `tailscale` mode, the server accepts a non-ingest,
  non-health request from a loopback TCP peer or the configured Unix socket
  only when it carries `Tailscale-User-Login`; only a loopback or Unix
  listener is trusted, because XSH does not expose the peer address. In
  `gateway` mode it verifies the file-backed secret and asserted tailnet
  identity. Both modes authenticate ingest separately by bearer token. A
  non-GET, non-HEAD, non-OPTIONS `/api/v1` request is
  rejected with `403 forbidden` when its `Origin` is not its own origin or
  its `Sec-Fetch-Site` is `cross-site`; the server derives its own origin
  from `Host` and `X-Forwarded-Proto`. Admin writes and patches require
  `Content-Type: application/json` and answer `415 unsupported_media_type`
  otherwise.
- **HTTP.** A connection occupies a worker. It has 0.5 seconds to send its
  first byte, 2 seconds for the request head and 5 seconds for the body; an
  authorized installation import has 60. Heads are limited to 16 KiB and bodies
  to 65,536 bytes, except the authorized import routes (`dispatch.xsh`).
  Requests must be HTTP/1.1 with CRLF line endings; a bare LF is refused
  because a proxy can forward one inside a header value. Every response closes
  the connection. There is no keep-alive.
- **Assets.** `assets.xsh` serves `llms.txt` and files under `/assets/` from
  `packages/xsh-dashboard/assets`, with no path outside that directory. Asset
  URLs carry no version, so browsers revalidate them against their ETag;
  responses are `Cache-Control: private, no-cache`. Everything else is
  `no-store`.
- **Encoding.** A `GET` response offers gzip only. History frames, JSON and
  HTML are compressed when the client allows gzip, with
  `Vary: Accept-Encoding` on every `200` and `304`; there is no Brotli.
  Responses to writes are never compressed. Text assets (HTML, JavaScript,
  CSS, JSON, source maps, Markdown, text and SVG) use the same negotiation;
  images are sent as stored.
- **Runtime.** The scheduler samples the runtime every 10 seconds into the
  native metrics store (`runtime.xsh`, `metrics_store.xsh`), which keeps it
  for one day and at most 8,640 rows. The authenticated `/api/v1/runtime`
  route reads the current snapshot from the shared worker state.
- **Supervision.** `SIGTERM` and `SIGINT` stop admission, finish active
  requests and exit 0; a request still running after 9 seconds makes the
  server exit 1. An XSH runtime fault, such as an out-of-range index, ends the
  whole server process; `supervise-daemon` in the OpenRC unit restarts it
  after 3 seconds.

Service-health probes run every 60 seconds (`schedule.xsh`, `probes.xsh`).

## Services and deploy markers

A service is a named set of agent hosts that deploy scripts report releases
for. Services are rows in the installation database, created through the admin
API, so adding one needs no redeploy. The rules live in
`packages/xsh-receiver/services_admin.xsh`; `routes.xsh` dispatches the routes
and `service_list.xsh` and `service_detail.xsh` render the reads. The
cross-repository contract for service identity, credentials, health, telemetry,
rollback, and correlation is [the integration contract](integration.md).

`POST /api/v1/admin/services` takes `{ name, hostIds, healthUrl, unit?, expectedProducers?, lifecycle? }`
as `application/json`, at most 8 KiB, and needs the target's human auth:

| Field | Rule |
| --- | --- |
| `name` | The project id charset: `^[a-z][a-z0-9-]{0,31}$`. `stats-infra` is reserved and a taken name answers `409 conflict`. |
| `hostIds` | 1 to 200 distinct ids; at most 64 of the hosts that are not [retired](#host-retirement) may be listed in one service, and every id must be an existing host that is neither revoked nor retired. Stored sorted. |
| `lifecycle` | Optional: `continuous` (the default) or `finite`, for work that runs to an end. See [finite services](integration.md#finite-services). |
| `healthUrl` | Required for a continuous service. See the [health contract](integration.md#4-health-semantics) for URL and response rules. |
| `unit` | Optional. A systemd unit or container name: `^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$`. |
| `expectedProducers` | Optional, 1 to 256. Not allowed on a finite service. |

It answers `201` with the service, `deployToken`, and `ingestToken`. Both
tokens are in that response only. The server keeps their SHA-256 verifiers in
`services.token_hash` and `services.ingest_token_hash`, and neither can be read
back. `POST /api/v1/admin/services/:name/rotate` returns `{ "name", "deployToken" }`;
`POST /api/v1/admin/services/:name/token/rotate` returns `{ "name", "ingestToken" }`;
`DELETE /api/v1/admin/services/:name` removes the service, both verifiers, its
markers and its probe state. `PATCH /api/v1/admin/services/:name` takes
`application/json` with any of `hostIds`, `healthUrl`, `unit`,
`expectedProducers` and `lifecycle` under the creation rules; `null` clears
`unit`, `expectedProducers` and a finite service's `healthUrl`. Omitted fields
keep their stored values. Credentials and markers are unchanged. Changing the
health URL clears the recorded probe result and transitions. `statsctl service
update` sends this request. Each token authenticates only its own route.
`GET /api/v1/services` answers `{ "services": [...] }`, and
`GET /api/v1/services/:name` answers one service; neither carries a token.
Both expose the latest recorded health result; a continuous service without a
URL reports `missing`, a finite service without one reports `unprobed`, and a
service without a completed probe reports `unprobed`.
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
retained window starts. The oldest row is the oldest kept, not necessarily a
change. Changing a service's health URL or deleting it clears them. The table (`service_probe_transitions`, schema version 12) joins
the installation export, so an export from an earlier release does not import into
this one: take an export before the first start of the newer release.
`statsctl service check` prints them.
Each entry of `GET /api/v1/services` carries an optional `latestDeployment`
with the latest retained deployment summary. It is `{ status: "none" }` when no retained
deployment exists, `{ status: "unavailable" }` when the summary could not be
computed, or `{ status: "available", deployment, versions }` with the
deployment the history reader would return first and only the version metadata
it references. A summary failure never fails the list.

`POST /ingest/services/:name/deployments` records a deploy marker. Its only
credential is `Authorization: Bearer <deploy token>`. It skips gateway and
Tailscale identity checks, so a deploy script on any tailnet host can reach it,
as an agent reaches ingest, while `GET /api/v1/services/:name/deployments`
needs identity. A `POST` to that `/api/v1` path answers `405`. Rejections, all
before any write:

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
- `message` is at most 1000 characters; control characters become spaces.
- `hostIds` is a non-empty subset of the service's hosts.
- `atMs` is the activation time, epoch milliseconds. It must fall within the
  30-day marker retention and no more than 5 minutes in the future. When
  absent, the server stamps the receive time.

A new marker answers `201` with
`{ service, markerId, hostIds, deployment }`. `deployment` is:

- `id` is a UUID derived from SHA-256 of the service name and `markerId`;
- `atMs` is the request's `atMs` when present, else the server receive time;
- `source` is `"marker"`;
- `message` is the normalized message;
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
Deployments are newest first by the time the marker was received, at most 1000
from the last 30 days. Ties at the same millisecond list the later-recorded
first. The retention job deletes markers received more than 30 days ago in
batches of 1000 (`jobs.xsh`).

The service history accepts marker versions such as a commit, not only UUID
version ids.

### Service comparison

`GET /api/v1/services/:name/deployments/:id/comparison?window=1h|6h|24h`
(default `1h`) compares one marker with the marker before it, with the project
comparison's windows, settling, and baseline rules (`comparison.xsh`). The
before window ends at the bucket the marker landed in, the after window starts
one full bucket later, and a marker with no earlier marker at least one window
before it, a split or overlapping deploy, or an after window not yet settled
withholds a verdict with a reason code. The service settle time is 15 minutes
(`SERVICE_SETTLE_MS`), because agents report continuously and no collector has
to catch up; buckets are five minutes (`DEPLOYMENT_BUCKET_MS`) and each needs
150 s of coverage (`MIN_BUCKET_COVERAGE_MS`). `comparison_application.xsh`
supplies the application telemetry. The response is a project
`DeploymentComparison` (invocation counts are `null` and
`analyticsInvocations` is empty) plus:

- `hostIds`, the hosts named in the marker, which are the hosts compared;
- `sources`, `[{ source: "hosts" | "cgroup" | "probe" | "application", status: "available" | "unavailable", detail }]`,
  always in that order; an available `cgroup` names the metrics it supplied,
  and an available `application` names the successful event count and
  operation count and says the ratios are per observed work. An unavailable
  `hosts`, `cgroup` or `probe` names the window it lacks: reported before the
  marker only, after it only (no baseline), or neither, and while the after
  window is still open it gives the time it closes;
- `applicationSuppression`, `null` or `{ code, detail }` with `code`
  `application-truncated` (the event read for both windows reached its
  5,000-event limit, `APPLICATION_EVENT_READ_LIMIT`, or starts at or before the
  newest raw event removed by age or the cap) or
  `application-unavailable` (the observe store did not answer). Either one
  withholds every application-derived value: `work` is empty, no
  `application.*` metric is returned, and `application` is `unavailable`. A
  policy on an application metric is then `insufficient-data` with that code
  as its reason. Host, cgroup and probe levels are unaffected;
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
stream, read through the observe store for the two windows:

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
host metric stays unmarked and the cgroup metric is left out, so an agent
rolled out between the windows never yields a cgroup comparison against
nothing. A cgroup bucket also needs 150 s of cgroup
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

The scheduler probes every service with a health URL once a minute, on the
bucket boundary (`schedule.xsh`, `probes.xsh`), up to eight at once.
`probes.xsh` writes `probe.health.up`, `probe.health.ms` and
`probe.health.degraded` to `project_samples` under the owner
`service:<name>` and keeps hourly rollups in `project_hours`.

## Storage and rollups

One SQLite database per data directory holds the host tables below, created
with `CREATE TABLE IF NOT EXISTS` in `packages/xsh-receiver/schema.xsh`:

- `hosts`: credentials, revocation, retirement (`retired_at_ms`,
  `retired_reason`), the machine a guest runs on, collection settings, last
  receipt and the rate-limit window.
- `host_history_versions`: a per-host version advanced by ingest and when retention removes rows of that host,
  used for history ETags.
- `host_system`: the latest `system` object per host and when it arrived.
- `samples`: raw samples for 48 hours, unique on `(hostId, bootId, seq)`. The
  payload is the sample's canonical JSON (decimal-string counters, sorted
  keys), the same text the v1 JSON protocol stored; the binary ingest format
  does not reach storage, and duplicates compare this text. Each row also
  stores the interval delta from its predecessor.
- `rollups`: keyed by `(hostId, resolution, bucket)`; one-minute buckets for
  7 days and hourly buckets for 30 days.
- `rollup_pending_hours`: `(hostId, hour)` pairs whose hourly rollup lags its
  minutes.
- `services`: one row per service, with its deploy and ingest token verifiers
  and its host ids as a sorted JSON array.
- `service_deployments`: deploy markers keyed by `(service, markerId)`, with
  the `Deployment` JSON and the marker's host ids, for 30 days.
- `service_probe_results` and `service_probe_transitions`, and the
  `project_samples` and `project_hours` tables the probes write.
- `stats_maintenance` and `stats_import` for the maintenance fence and import
  bookkeeping.

Rollups store counter delta sums with the interval each device covered and
gauge sums with counts; they never average counters. A device rate divides by
its own covered interval, so a missing sample is a gap rather than a lower
rate; swap in and out sums carry their own covered interval the same way, and
GPU energy carries the interval it covers. GPU residency and system power
readings sum as plain deltas. Block histograms sum bucket counts and totals
and keep the observed minimum and maximum; percentiles come from bucket upper
bounds and are not exact. A service's cgroup counters (`services` in a sample) roll up per service
name: `cpuUsec` and the io byte sums each carry the interval they covered, and
`memoryCurrent` is a gauge; a payload with no service reading has no
`services` key, so host-only rollups are unchanged. A late sample rebuilds its minute, the minute
of the following sample, and marks every hour those minutes fall in pending.
Ingest rebuilds minutes only. A pending hour is rebuilt from its minutes
before any hourly read of that host and in the retention job, at most 1000
pending hours per pass, so an hourly row equals a rebuild from its minutes
whenever it is read. A bucket with
less than 80% of its span covered by usable intervals is marked partial.

The retention job (`jobs.xsh`) runs on the scheduler: it finalizes pending
hours and deletes expired rows in batches of 1000 per tier, plus expired probe
transitions and deployment markers. It never repairs or invents data.

History picks raw when the window starts within 48 hours and spans at most 12
hours, one-minute rollups within 7 days, and hourly rollups beyond, so a zoomed
window reads finer data than the preset range it came from. Windows longer than
12 hours use one-minute rollups even inside the raw retention, because raw
sampling would be downsampled to about the same resolution after the 900-point
cap. Results are downsampled to at most 900 points and carry a `stepMs`, with
fractions rounded to three decimals. `history_window.xsh` owns the window and
resolution choice; `history_rows.xsh` reads all requested series from one
SQLite snapshot; `history_series.xsh` sets the step per family.

A preset range ends at the current 15-second raw step. Each request reads its
window from the database; there is no in-process row cache.

History responses carry an `ETag` derived from the host's history version,
the requested window and kinds and the frame format (`:stc1`), so a validator
never matches a different representation. The match is weak, so a `W/` prefix
added by an intermediary still revalidates. A matching `If-None-Match`
answers `304` before building history, carrying `ETag` and `Vary:
Accept-Encoding`, never `Content-Encoding`.

### History frames

A history response is one binary frame with content type
`application/vnd.stats.history.v1`: a 16-byte header, a bounded JSON
descriptor, then little-endian numeric columns. The server compresses the frame
itself with gzip when the request's `Accept-Encoding` allows it (quality above
zero, `*` included), and adds `Vary: Accept-Encoding` to every `200` and
`304`. The same rule covers JSON reads of hosts, services and observations.
Responses to writes are never compressed, because some carry a new token.
Errors on API routes stay uncompressed JSON. The security headers and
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
`history_frame.xsh` encodes the frame and `history_decode.xsh` in
`packages/xsh-dashboard` decodes and validates it.

`metadata` is `{format: "stats-history", node}`. A node is one of:

- Host `summary`: `{form: "points", metadata, series: [{metadata: {}, table}]}`.
  `metadata` is `{hostId, range?, kind, fromMs, toMs, resolution, stepMs}`.
  Columns are the flattened point fields (`atMs`, `coverageMs`, `partial`,
  `cpu.user`, `mem.pressure.warnPct`, ...). An optional object such as `psi` or
  `cpu` is a `u8` presence column, 1 where present; its fields are `f64`
  columns present only where the object is. `partial` is `u8` 0 or 1. Field
  names are fixed per kind in `history.xsh`, `pressure_history.xsh`,
  `energy_history.xsh` and `rolled_summary.xsh`.
- Host `disks`, `nets`, `filesystems`, `block`: `{form: "series", metadata,
  series: [{metadata: {id, name?}, table}]}`, one table per device with its own
  `atMs`, so a device that appears or disappears has no cell for the rows it
  was absent.
- A bundle: `{form: "bundle", metadata: {hostId, volume?}, entries:
  [{name, node}]}`, one entry per requested kind, in request order. With
  `volume=1`, `volume` carries `window` and `sinceBoot` byte totals and the
  latest reported `uptimeMs` as decimal strings, and `boundaryLimited` when
  the finest retained tier could not resolve an edge.

Floating-point values are exact binary64; host histories are rounded to three
decimals before they are written. The dashboard validates a whole frame once
(`openHistory`) and reads columns directly; point objects are never rebuilt.
See [binary-history.md](binary-history.md) for limits, measurements, and test
coverage.

## Dashboard

`packages/xsh-dashboard/pages.xsh` renders every page from API responses the
server fetches itself: `needs` and `needs_after` name the same-origin API GETs
a page starts with, and `render` returns the page's status, media type and
bytes. Supported targets are `/`, `/host/ID`, `/services`, `/service/NAME` and
the query parameters for range, zoom, section, sort, direction, pagination and
filters; unknown paths render a 404 page.

- The fleet page lists reporting hosts in absolute units on one scale per
  column: CPU in cores with load beneath it, memory in bytes, disk read/write
  and network in/out as mirrored pairs, then free disk space. It folds
  [guests](#guests) under their machine and leaves them out of the totals. A
  host that is not reporting is listed below without a graph.
- A host page shows its charts, an optional service list with CPU, memory and
  I/O, and its system facts. Summary points carry `cpuCount` and `uptimeMs`;
  the dashboard reads a fall in uptime as a reboot.
- Services and service pages show health, latest deployment, resources and
  application work from the reads described above. The open issue list links
  to issue resolution.
- `charts.xsh` downsamples charts on the server to at most 160 points and
  sparklines to at most 80 points, preserving gaps. Every chart has an
  accessible summary label and a data table with the plotted values;
  crosshair values are read from that table.
- `html.xsh` escapes all dynamic text. No inline scripts, inline event
  handlers or inline style attributes are emitted, so the strict CSP in
  `dispatch.xsh` applies without exceptions. SVG geometry carries numbers in
  attributes rather than style declarations.
- A failed read shows its error next to sections that still rendered.
- Times are rendered in UTC for deterministic server output.
- `packages/xsh-dashboard/assets/app.js` is plain JavaScript with no build step and at most 300 lines.
  It refreshes page content every 15 seconds while the tab is visible, live
  and unzoomed without losing scroll or focus; moves a chart crosshair from
  the chart's data table; navigates to a zoom query when a plot is dragged
  (respecting the server-provided minimum span); remembers the light/dark
  theme; and posts issue resolve/reopen writes, showing failures in the
  feedback region. Without the script every page still renders and all links
  work.

`fixtures/` holds the recorded API captures and golden HTML;
`preview.xsh` writes a browsable directory tree for review with the harness
clocks frozen.

## Non-goals

Per-process profiling, continuous event streaming, eBPF-only observability,
OpenTelemetry, PromQL, Grafana, log search, alert routing, arbitrary
queries or unbounded ranges, cgroup or guest semantics beyond the observed
host, and multi-tenant SaaS.
