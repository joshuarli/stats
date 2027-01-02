# Operations

Production runs on Node in the Threadripper guest behind Threadripper ingress.
See [production in the Threadripper guest](#production-in-the-threadripper-guest)
for deployment and recovery. Cloudflare collection, tail and cost sections
describe the provider adapter and historical data.

## Release build

`make agent-build` runs `agent/scripts/build-static.sh`. It requires Docker
and `curl`. It downloads the pinned
[llvm-prebuilt-musl](https://github.com/laputa-systems/llvm-prebuilt-musl/releases)
release `llvm-musl-23.1.5-c4f9b08` for each architecture into
`.work/llvm-agent-build/`, verifies its sha256, and builds each musl target
with `cargo build --locked` in a container of the matching architecture
(`agent/build/Dockerfile`: Alpine 3.23 by digest, `musl-dev` headers, rustup
by checksum, the Rust channel from `rust-toolchain.toml`). The packaged `clang`
is the linker and C compiler and `llvm-ar` the archiver. The non-native
architecture runs under emulation. The script copies
`stats-<version>-<target>` into `agent/dist/` and rewrites `SHA256SUMS` plus
an `.elf.txt` program-header dump per binary. Older artifacts are left in
place. `make agent-build AGENT_ARCH=x86_64` or `aarch64` builds only that one, as
`make add-host` does for its target. It fails if an ELF has `PT_INTERP` or `NEEDED`. Each container compiles
into `.work/llvm-agent-build/target-<arch>`, never `agent/target`.

## Deployment

[IaC's Stats inventory](https://github.com/joshuarli/iac/blob/master/inventory/services/stats.toml)
owns host placement and service configuration. For host-agent deployment,
`deploy/deploy-host.sh <key>` refuses an uncommitted tracked tree, reads the
Rust target for `<key>` from `deploy/hosts.json`, stages `agent/dist/stats-<version>-<target>`
as `stats` with a `REVISION` file holding HEAD, and runs `iac package` and
`iac deploy` for `stats:agent-<key>` (`iac` from `IAC_ROOT` or `PATH`). IaC installs
`/opt/stats-agent/releases/<release>`, switches `/opt/stats-agent/current`, owns
`/etc/init.d/stats`, restarts the service and checks that the running executable
is the new release. It preserves `/etc/stats/agent.json` and the token.

```sh
make worker-check          # build + deploy validation, no upload
make deploy                # preflight, tests, Node release, then host agents
make stats-deploy-check     # guest release configuration, service status, and health
make deploy-host-<key>     # one host from deploy/hosts.json through iac (stats:agent-<key>)
make deploy-hosts          # every host in the manifest
make rollback-host-<key>   # iac rollback stats:agent-<key> --yes
make observer-deploy       # the observer release through iac (stats:observer)
make recovery-deploy       # the recovery VM watchdog release through iac (stats:recovery)
make smoke-deployed        # read-only live check
make smoke-local           # the same check against the built Workers in local workerd
make agent-e2e             # the real agent binary against the built Worker in local workerd
make integration-local     # the offline local stack: collection, statsctl, and the dashboard
make dev                   # a persistent local stack; make reset-local clears it
```

`cloudflare/scripts/api.mjs <path>` reads the live API as JSON. From a tailnet
device it sends a GET to `/api/v1<path>` with no credential, and
decodes history frames back into the JSON-shaped history, so
`node cloudflare/scripts/api.mjs '/hosts/<id>/history?range=1h&kinds=summary' | jaq .`
works like the old JSON API. Errors print the status and body and exit 1.
`STATS_URL` overrides the origin.

`make add-host NAME=<label> SSH=<user@host>` provisions a host end to end. On
macOS it builds the native binary and installs a launchd user agent under the
login account. On Alpine it builds the static musl binary and installs the
OpenRC service as the `stats` user, using passwordless `doas` or `sudo`. In
both cases it creates the host when the label is new, rotates the token when
the server has the host but the target has no config, installs the binary,
config, token, and service unit, and waits for a fresh receipt. It needs a
tailnet device and SSH access to the target; `SSH=local`
installs on the machine running the command. With the `ephemeral` profile, on the
command line or registered, it refuses to rotate instead: a target without a config is
a new machine, so retire the host that has its name and rerun. A rerun updates only the binary,
config, or service unit that changed. `PROFILE=economical` registers that
[collection profile](architecture.md#collection-profiles) and writes the settings the
server resolved into the agent's config; a later run without `PROFILE` keeps the
registered one. The script stops if the server does not echo the profile, because an
older release ignores it. A Linux host also needs an entry in
`deploy/hosts.json` to receive `make deploy-hosts` updates.

With BusyBox `setpriv`, OpenRC starts the agent as `stats` with no new
privileges. Block-latency collection requires util-linux `setpriv` and tracefs.

`make stats-deploy` builds a Node release (`pnpm --dir cloudflare build:native`: the dashboard assets and the Node bundle, with no Cloudflare plugin or `workerd`, so it runs on the musl Threadripper host) and invokes
`iac stats-deploy` to install it in the Threadripper guest.
Observation storage ships with the Node
receiver. The activator checks the current release before changing the
selection and verifies that health reports the expected release after restart.
`make observe-sourcemap VERSION=...` uploads a source map from a tailnet device
with no credential.

A host deploy keeps three releases under `/opt/stats-agent/releases/`; the
previous one is the rollback target. `iac status stats:agent-<key>` shows the live
release, its health and recent activations. `make add-host` still installs
`/usr/local/bin/stats` for hosts that are not in `deploy/hosts.json`.

The independent observer accepts `--smolrunners http://127.0.0.1:8787/operationalz`
on the controller host. Its local evidence records the active and maximum VM
counts, failed sessions, VM verification and outstanding runner removals.
The `smolrunners` alert opens on lost or malformed responses, scheduler
snapshots older than 30 seconds, inconsistent lanes or degraded service.
Occupied capacity alone is healthy. Use the separate worker TCP check to
distinguish listener loss from a failed VM canary. Transitions stay local by default.

To deliver new `smolrunners` and `smolrunners-worker` transitions, set
`--runner-webhook-file /etc/stats-observer/runner-webhook`. Provision a
single HTTPS URL in this file (root:stats-observer, 0640) outside the
release. Restart after rotation. The receiver must accept JSON POST
with `id`, `at`, `condition`, `transition` (open or resolve) and `text`.
Keep job details in local evidence. The aggregate runner alert waits for
the first GitHub scans when all controller checks are healthy.

Delivery is ordered and at least once. Deduplicate on `Idempotency-Key`
(the event ID). Return 2xx after acceptance. Each attempt has eight
seconds. Redirects, other statuses and network errors keep that event
at the front of the queue for retry after 30 seconds. Observation continues
independently during network retries. A local receipt write failure stops
the observer so that supervision can restart it from durable state.
Preserve `alerts.jsonl` and `runner-delivered.jsonl` together
across restarts. Pending records without receipts resume at the configured
destination. Earlier unconfigured transitions stay local. Other Stats
conditions remain local under STA-130. Host loss stops delivery.

For independent GitHub demand checks, add `--runner-apps PATH`. The private
JSON file maps each owner to `client` (GitHub App client ID), `installation`
(installation ID), `key` (private key path) and `repositories` (full names).
Use dedicated Actions-read installations. The observer samples the controller
every ten seconds and keeps scanning its last known lanes during an outage.
A restart needs a valid controller sample to learn the lanes again.
Scans run every 40 seconds. An incomplete, failed or 55-second-old scan
makes that lane and the total unknown. A queued job with spare capacity
for a minute opens an alert. Optional `--runner-health-port PORT` exposes
only redacted health at loopback `/health`. Keep the port distinct from
the existing observer until cutover.

With `--incident-services NAME[,NAME...]` the observer runs `service check` for
each service every interval, in-process, and records `incident:NAME`,
`silent:NAME`, `coverage:NAME` and `cancelling:NAME` transitions in the same outbox,
with the failing operations and producer coverage in `evidence.jsonl`. A failed or
`unknown` read changes no condition. `silent` and `insufficient-coverage` open
their own condition and resolve nothing, because the producers that would show an
incident continuing may be the missing ones. Deploy the observer with the receiver:
an older `statsctl` rejects the `insufficient-coverage` state and reads it as a failed read.
These transitions stay local under STA-130. IaC passes
`stuff,stats` in the observer's arguments.

The observer and the recovery VM watchdog deploy the same way:
`deploy/observer/deploy.sh` runs `make build-statsctl` and stages `observer.mjs`, `runners.mjs`,
`statsctl.mjs`, a `statsctl` wrapper around the host's Node, `stuff-content.json`
and `REVISION` for `stats:observer`. The observer imports `statsctl.mjs` from the directory of its `--statsctl` path to run `check hosts` and `service check` in-process. `deploy/native/recovery-deploy.sh` stages
`stats-recovery-vm-watchdog` for `stats:recovery`. IaC holds the observer's
arguments in its unit and writes `/etc/init.d/stats-recovery-vm` and
`/etc/init.d/stats-recovery-vm-watchdog`. [Delegation](delegation.md) lists the environments.

## Ingest protocol upgrades

Ingest has no negotiation or JSON fallback. Deploy a compatible receiver before
updating agents, and include every host, not only `deploy/hosts.json`. Stage and
verify both Linux architectures and each macOS binary before stopping agents.
After deployment, run `make smoke-deployed` and check fresh receipts and retained
history for every host. A pause longer than the in-memory queue loses samples.

Roll back the receiver and affected agents together across a protocol break.
See [Node recovery](#production-in-the-threadripper-guest) for receiver rollback
and state recovery.
`make rollback-host-<key>` reactivates the previous retained host release.

## Measuring a deployment with statsctl

`statsctl` answers whether a deployed version used fewer resources for the same
work. It reads the production origin through the tailnet gateway, so run it from a
tailnet device; it sends no credential:

```sh
pnpm --dir cloudflare -s statsctl help workflow
pnpm --dir cloudflare -s statsctl service inspect --service stats --json   # producer package, cgroup reason per host
pnpm --dir cloudflare -s statsctl service update --service discover --health-url https://hq.17166969.xyz/healthz
pnpm --dir cloudflare -s statsctl service deployments --service stats --json
pnpm --dir cloudflare -s statsctl verify --service stats --deployment DEPLOYMENT_ID --window 1h --policy bench/policies/service-example.json --json
```

Native deployments use registered services and application events. See
[project telemetry](openorange.md#service-telemetry) for request and signal reads.
The retained Cloudflare adapter uses project histories instead:

```sh
pnpm --dir cloudflare -s statsctl health --project stats --json
pnpm --dir cloudflare -s statsctl deployments --project stats --json
pnpm --dir cloudflare -s statsctl verify --project stats --deployment DEPLOYMENT_ID --window 1h --policy bench/policies/example.json --safety-check-file .work/check-hosts.json --wait --timeout 2h --json
```

`statsctl help workflow` holds the full recipes and `statsctl help verify`
the policy fields; this page does not copy them. The same binary also runs as
`node --experimental-strip-types cloudflare/src/cli/statsctl.ts`. For Cloudflare
projects, run `health` first and resolve unhealthy sources before trusting a verdict.
That command judges provider collection and tail data, which are unavailable on
production Node deployment. Exit codes: 0 read
succeeded or improved, 2 usage, 3 authentication, 4 transport or contract
failure, 5 pending or insufficient data, 6 unchanged or confounded, 7
regressed, 8 `observe rollouts` found settled rollouts to look at. `--json` prints one `statsctl/1` document. Resumable verdict state
and snapshots live under `.work/statsctl/`. `https://stats.17166969.xyz` and loopback origins are the orange target, tailnet
names are Node origins, and any other origin needs `STATSCTL_TARGET`.

### Checking Cloudflare tail rollouts

```sh
pnpm --dir cloudflare -s statsctl observe rollouts --settle 3h --within 24h --json
pnpm --dir cloudflare -s statsctl observe rollouts --project nanoshop-storied
```

`observe rollouts` is read-only and stateless. For each rollout of an observed
service (or of `--project`) that started between `--within` ago (default 24h)
and `--settle` ago (default 3h), it reads the same impact report as
`observe deployment` and lists the rollout only when it has a new issue group, a
regression, a failure-rate change, or a route CPU change larger than twice its
combined standard error; the failure-rate spread is the same rule applied to the
difference of two proportions. Changes are reported in either direction. Each
finding carries the rollout id, service, introduced versions, the numbers, and
the commands to drill in. The `statsctl/1` payload is `{settle, within,
startedFromMs, startedToMs, checked, findings}`. Exit 0 means nothing to
report, 8 means findings, and 2, 3, and 4 are the usual usage, authentication,
and transport or contract failures. The command keeps no record of what it has
reported, so a rollout with findings is listed again on every run until it ages
past `--within`; choose `--within` to bound that repetition. Scheduling it (a
host timer or an agent routine) and the alert destination are not set up and
need a tailnet device.

Run `statsctl check hosts --hosts threadripper --max-age 2m --json` after deployment begins. Save the output as `.work/check-hosts.json` for the verification safety check. Every expected host must report a receipt after deployment begins.

Deploy order matters for measurement. `stats` publishes one `operation` message
per instrumented invocation, and `stats-observe` must already accept it,
so it deploys first. Never roll `stats-observe` back below the
version that accepts `operation` while `stats` still emits it. The older tail
rejects those invocations as `rejected-invalid`, and the operation tables stop
filling.

### The statsctl contract

Command definitions in `cloudflare/src/cli/commands/` own supported targets,
mutation access, flags and examples. Run `statsctl help workflow` and the
command's help before use. `--json` returns one `statsctl/1` envelope; diagnostics
go to stderr. Decoders reject incompatible schemas rather than guessing.

Read requests use gateway identity. Mutations that need host or service tokens
read protected credential files. Never put tokens in argv, snapshots or reports.
`cloudflare/src/cli/http.ts` owns request limits and read retries: a dropped
connection or a 502, 503 or 504 is retried twice, and a read that times out is
attempted once because the server may still be running it.
`cloudflare/src/cli/snapshot-store.ts` owns snapshot integrity and retention.

### Cost reports

`cloudflare/src/cost/` owns the versioned tariff table (`pricing.ts`), ledger
construction, plan bill and projection, coverage semantics, and
`buildCostReport`. The dashboard and `statsctl cost` both call it, and each adds
its own presentation. Modules in the CLI's import graph use explicit `.ts`
imports and erasable syntax only, and none imports Solid, uPlot, or
`src/client/pages/**` (`test/cost/boundary.test.ts`).

- **Tariffs.** Every price carries a source URL and a `verifiedOn` date, and the
  table carries `PRICING_REVISION`. A meter without a source is a type error.
  Prices are never fetched at runtime, and a baseline and a candidate are priced
  with the same revision.
- **Missing data is not free.** A line with no covered bucket is
  `uncollected/no-data`, and a meter with no source (Durable Object SQLite rows
  where no summary exists, R2 Class A and B) is `uncollected/no-source`. Neither
  is priced as zero.
- **Partial Worker costs.** Missing Worker request or CPU data is `null` in
  request usage and listed as `no-data` in excluded meters. Known Worker meters
  remain priced, and the total is qualified as partial. A route missing one of
  those fields is also partial. Monthly plan usage leaves a missing Worker meter
  `null`; `missingBilledMeters` and `missingProjectionMeters` identify the
  omitted inputs. Amounts with missing inputs are lower bounds only when they
  do not include the Durable Object duration proxy.
- **Partial D1 costs.** Missing rows-read or rows-written data is `null` in
  D1 and statement usage and excluded from priced meters. Known rows remain
  priced as a partial subtotal. Monthly D1 usage is also nullable, with omitted
  meters named in `missingBilledMeters` and `missingProjectionMeters`.
- **Partial Durable Object costs.** Missing aggregate request, wall-time, or
  CPU data is `null` in object usage. Missing request or wall-time meters are
  excluded from priced meters and from monthly usage; known costs remain
  partial, including method cost shares derived from the aggregate. Monthly
  omissions are named in `missingBilledMeters` and `missingProjectionMeters`.
- **Duration proxy.** `durationProxy.billed` and `durationProxy.projected`
  identify plan amounts that include summed Durable Object request wall time.
  This is an upper-bound proxy for billed duration, so those amounts are
  estimates and may overstate duration charges. A report with both missing
  meters and this proxy is partial, rather than a guaranteed minimum.
- **Scope is stated.** The plan bill is `isolated`: it subtracts the full account
  allowance for one project, and an account total exists only when every project
  in the account is covered. Months are UTC calendar months, labelled
  `utc-month`, never the billing cycle. Durable Object duration from summed wall
  time is an upper bound. Every total lists its priced meters, excluded meters,
  and residuals.
- **Sampled object methods.** When observation samples object invocations, method
  counts and latency describe retained invocations, and allocated method costs are
  estimates rather than upper bounds. The cost report includes an
  `object-method-sampled` warning for each sampled window; its counts cover the
  overlapping observation-count buckets. A method absent from a sampled comparison
  has an unknown baseline, not zero.
- **Compare like with like.** The ledger total and the comparator's cost per
  1,000 invocations share arithmetic but have different scopes, and each names its
  meter set.

### Verifying a candidate

Pre-register each experiment before its deploy: a hypothesis and a policy file in
`bench/policies/`. `statsctl help verify` documents the policy fields, the
guardrails, and the verdict precedence, and `docs/deployments.md` explains why
the operation-scoped comparison decides acceptance. The result is the saved
`verify --json` output and a commit body with the code SHA, deployment and
version ids, exact windows, counts, coverage state, absolute and relative
deltas, denominators, exclusions, cost basis, guardrails, and the keep, revert,
or pending decision. A change that did not move its metric is reverted or
re-diagnosed, not kept.

- **Scheduling.** The deploy-verify-keep or roll-back loop stays run by hand.
  Automation is only worth deciding after a candidate is measured on a
  representative workload, and that evidence does not exist yet. If the loop is
  ever scheduled, it uses a committed verification policy, restores the
  previously validated version on exit 7, and stops at an explicit spend
  ceiling.

- **Cost.** `verify` separates application cost (`stats`), observation cost (the
  `stats-observe` project: tail CPU, its Durable Object requests, duration, rows,
  and storage), and experiment overhead, which is the requests `statsctl` itself
  made, counted in the verify state. `stats-observe` never tails itself.
- **Polling.** `verify --wait` sleeps until the comparison window's ready time,
  then polls at most every 15 minutes with `If-None-Match`. A poll makes at most 7
  requests and a full verify at most 60.
- **Deploying.** `make stats-deploy` deploys the Node release; the Cloudflare
  path that redeployed `stats-observe` first is retired. Confirm a deployment id
  from `cf workers deployments list --worker NAME` or `statsctl deployments --project stats`,
  never from a log line alone, and inspect the active deployment before you retry
  or roll back a command that failed after the upload.
- **Windows.** A production verdict needs about 2.5 hours free of other
  deployments: an hour of stable baseline, an hour after, 5 to 10 minutes of
  warm-up, and 45 minutes of settlement. A verdict whose window another
  deployment overlaps is `confounded`. Reads of history (about tens an hour)
  fall under the 100-operation minimum at 1 hour, so verify those over 6 hours.
- **Instrumentation budget.** Operation summaries add no more than 1.0 observe
  row written per `stats` invocation over a baseline of 3.0, and keep the `stats`
  Worker's gzip bundle within 5 KiB of the previous release.

### Reducing cost

Stats is the instrument: a change ships only when the project page can show
whether it helped.

1. Open the project page for the range since the last deploy. Take the top row of
   the Estimated cost widget, then the top D1 statement or CPU route under it.
2. State the hypothesis in one line and name the metric that would move.
3. Reproduce with a failing test or a measured count (rows written, CPU per
   call), fix the cause, and run the narrowest checks.
4. Deploy, wait an hour of new data, and read the same metric over the hour after
   the deploy only. Earlier data predates the change and is not a baseline.
5. Put the before and after figures in the commit body.

Estimated cost is list price before included allowances. It ranks components and
is not the bill. Durable Object CPU is not a billed dimension (requests,
duration, and rows are), so work on it buys latency and headroom, not money. Stop
working a lane when its top item is under 10% of the project's list cost, or when
the last two fixes each moved their metric by less than one sample of noise. Do
not reduce retention, resolution, collection cadence, sample persistence, or
access-control coverage as an optimization.

## Local resource awareness

The agent starts its local awareness server with the collector when the runtime
socket directory is available (`$XDG_RUNTIME_DIR/stats` or
`$HOME/.local/state/stats`), or on the shared socket that the Linux service units
name. It survives upload failures and continues until
the agent stops; the runtime joins the service threads before exiting. Usage,
bounds and rollback are in [awareness.md](awareness.md).

```sh
stats status --json
stats ps --group-by agent
stats warnings --active --json
stats warnings --follow --after N
stats explain --pid PID
stats register --pid PID --run RUN --agent NAME --repo REPO
```

The server runs only on the local host and does not require the receiver,
Threadripper, a menu bar or a privileged helper. To roll back the awareness
surface, stop the viewer and hooks first, then deploy the previous agent binary;
the Unix socket and checkpoint beside it are private per-user state. Deleting
that state only loses local warning history, not host telemetry.

## Observability

`cloudflare.config.ts` enables Workers Logs and Workers traces, each at 10%
head sampling. Traces carry the platform's automatic spans, including one per
Durable Object SQLite statement with its query and row counts; the Worker adds
no custom spans. The Worker
writes a fixed JSON line for ingest rejections other than duplicates, alarm
failures, and the 500 catch-all, with `event`, `hostId` when known, and `code`.
The free plan includes 200,000 log events per day with three-day retention.
From 2026-12-01, logs and traces from every Worker on the account share one
ingestion allowance (0.5 GB per day on Free, where ingestion stops at the limit
until 00:00 UTC), and traces keep seven days.
Set a spend alarm before raising either `headSamplingRate` or the fleet size, and
lower the rate or move to Workers Paid when the allowance is close.

Capture a CPU profile of the `Installation` object with
`cf workers versions profile latest-deployed --worker-id stats --profile-type cpu
--namespace-id <namespace> --actor-id <object>`, listing both IDs with
`cf durable-objects namespaces list` and
`cf durable-objects namespaces objects list --id <namespace>`. The capture
fails with "no loaded isolate" when the object is idle, and the agents'
30-second ingests alone leave the profile empty, so drive requests at the
object before and throughout the capture. Read the output with
`go tool pprof -top`.

### Watch from outside Threadripper

`.github/workflows/outside-watch.yml` runs [`outside-watch.ts`](../.github/workflows/scripts/outside-watch.ts)
on a GitHub runner, so it still works when Threadripper is down. Two things start it:

- **Stuff's registry watch**, a cron job on Threadripper, reads the same public endpoints every two
  minutes and starts this workflow when one fails and again when all recover. See
  [alert on failed reads](https://github.com/laputa-systems/stuff/blob/main/docs/registry-failover.md#alert-on-failed-reads).
- **GitHub's schedule** is the only trigger left when Threadripper, its network or its cron is down.
  It asks for a run every 15 minutes, but GitHub starts them hours apart, so such an outage can go
  unnoticed for hours (STA-160).

It reads the Stuff overview (`llms.txt`), the public crates, npm and PyPI catalogs, the OCI ping and
the mirror's `SHA256SUMS`, all served from Threadripper, and checks each body. Keep these endpoints
and checks in step with the registry watch: a failure that only the registry watch sees opens no
issue. A response
marked `x-stuff-served-by: replica` counts as a failure: Cloudflare answered because Threadripper
did not. When one endpoint fails three times in a row it opens an issue labelled `outside-watch` that names the owner, and that run fails. GitHub
sends the notifications. Later runs add nothing while the issue is open, and the first healthy run
closes it. Closing the issue by hand during an outage opens a new one.

Stats' own address is tailnet-only, so a GitHub runner cannot reach it. The watch therefore notices
a lost host or tunnel, but not Stats failing alone, an incident or silent producer that Stats
records, or a stopped observer. GitHub may start scheduled runs late or skip them, and disables the schedule after
60 days without a commit.

## Project collection

The cron (`*/5 * * * *`) and the `ANALYTICS_SQL` and `PROJECTS` bindings are
declared in `cloudflare.config.ts`. The binding reads the whole account's
analytics, which is a wider permission than the host ingest path needs; only the
fixed queries in `cloudflare/src/projects/queries.ts` ever run. Change the
project list by editing `PROJECTS` there and redeploying.

Check a deployment from your machine:

- `node cloudflare/scripts/check-parity.mjs` compares every settled stored Worker bucket of the last 24 hours with `cf sql query` and fails above 5% total error; it needs a tailnet device and a `cf` session for the account query.
- `node cloudflare/scripts/check-analytics-sql.mjs` runs the five queries
  read-only against the live account through `cf sql query` and fails on a
  non-200 response or a row the parser rejects.
- After the first cron run, `GET /api/v1/projects` shows `collector.lastSuccessAtMs`
  and `stale: false`. If there is no run, apply schedules with
  `cf workers triggers deploy`.

Budgets, measured on the test object with fixture-shaped data (the live account
has not run the collector yet):

| Measure | Result | Target |
| --- | --- | --- |
| Binding queries per project per run | 5 at most (Worker, routes, Durable Objects, R2 operations, R2 storage) | at most 6 |
| Rows written per run, steady state | 49 average, 74 at most | 60 |
| Rows written, first run or recovery after an outage | 258 to 414, once | no target |
| Rows written, identical second run | 0 | 0 |
| Projected daily writes at the average | about 14,000 | under 15,000 |
| Rows read per query, live | Worker 4.0 M, R2 operations 2.5 M, R2 storage 1.6 M | recorded |

The two expiry indexes double the cost of each new bucket; dropping them would
cut a first run to about 130 rows but would make retention scan whole tables.
The free-plan allowance is 100,000 rows written a day, shared with host ingest.
Live runs took 0.5 to 2.1 s of wall time.

## Cloudflare adapter deployment reference

The default deployment targets install Node. The retained Cloudflare
build uses `cloudflare/cloudflare.config.ts` and the generated Build Output.
`make worker-check` validates that output without uploading it.

A provider deployment needs its Analytics SQL and service bindings plus a private
gateway that supplies the secret and asserted tailnet identity required by
`cloudflare/src/cloudflare/gateway.ts`. The former Access JWT setup is not the
current authorization contract. Keep data recovery and host protocol compatibility
separate from provider activation; see [architecture](architecture.md#worker).

## Run on Node

The Node server serves the same API, ingest route, and dashboard as the
Worker for supported routes. It includes service markers and application
events/issues, but no Cloudflare project collector, tail consumer or deployment
poll. Observation stores and their cleanup schedules belong to individual
services; see [Node architecture](architecture.md#node-server). It needs the
pinned Node, installed dependencies and the built dashboard, and runs from the
repository:

```sh
pnpm install --frozen-lockfile
make worker-bundle
mkdir -p "$HOME/.local/share/stats-node"
cd cloudflare && \
  STATS_DATA_DIR="$HOME/.local/share/stats-node" \
  node --experimental-strip-types src/node/main.ts
```

| Variable | Meaning |
| --- | --- |
| `STATS_DATA_DIR` | Required. An existing directory; the database is `stats.sqlite` inside it. Only one server may use it at a time: the server holds an exclusive SQLite lock, and a second one exits 2 with `stats: STATS_DATA_DIR ... is in use by another server`. |
| `STATS_SOURCE_COMMIT` | Optional lowercase hexadecimal source commit identifier, exposed in startup identity and the authenticated runtime snapshot. |
| `APPLICATION_EVENTS_RELEASE` | Enables Node application observations when set to a valid release identifier. Events are buffered in process and written to the `stats` observation store. |
| `STATS_AUTH` | Required: `tailscale` or `gateway`; there is no default, so a unit that loses the setting fails to start instead of trusting identity headers. Gateway mode requires the trusted proxy to strip identity headers and assert its secret and tailnet identity. |
| `STATS_GATEWAY_SECRET_FILE` | In gateway mode, path to a readable file containing the shared single-line secret. |
| `STATS_LISTEN` | `IPV4:PORT`, `[IPV6]:PORT`, or `unix:/absolute/path.sock`. Default `127.0.0.1:18791`; port `0` picks a free one. A socket's directory must exist; a stale socket file is replaced, a live one stops startup with exit 2, and the socket is `0600` and removed on shutdown. |

A missing or invalid value stops startup with exit code 2 and a
`stats: <variable> ...` line on stderr. Once listening, the server prints
`{"event":"listening","host":...,"port":...}` and logs the loaded release, source commit, Node version and known schema versions. The authenticated runtime snapshot exposes the same identity; observation database schema version is unavailable because that store has no version marker. On SIGTERM or SIGINT it
stops accepting connections, drains requests, stops sampling, cancels and joins active probes, flushes observations, and closes the databases. It closes remaining connections after eight seconds and enforces a ten-second shutdown deadline.

All file-backed Node databases use WAL with exclusive locking, `synchronous=FULL`, a 1-second busy timeout, and a truncating checkpoint every 60 seconds. Checkpoint results appear in the runtime snapshot.

Back up the whole `STATS_DATA_DIR` while the server is stopped. Include
`stats.sqlite`, the `stats.sqlite.observe` directory, and the `stats.sqlite.metrics` directory. The observation directory contains one database per observation service. Preserve the original observation tables
in `stats.sqlite` when inspecting ambiguous legacy data. Migration copies only
rows whose service ownership is known, preserves issue resolution, and records
completion in each destination transaction. Restart resumes an interrupted copy.

Deployment starts an isolated candidate and checks health before stopping the
current container. It retains the previous container until the replacement
passes health, and restores it if
the replacement fails. Preflight uses an empty database and cannot prove a
production data migration. Take the stopped backup before an upgrade.

On Node, `statsctl backup objects` lists only the `installation` object; `statsctl backup export --out DIR` exports it.
Observation stores (`stats.sqlite.observe/`) and the metrics store
(`stats.sqlite.metrics/`) are not part of the logical backup, and their object
routes answer 404. A complete Node backup is a copy of the whole data
directory taken with `stats-node.main` stopped.

In the default `tailscale` mode, every path other than `/health` and ingest needs a
`Tailscale-User-Login` header, which `tailscale serve` adds for tailnet users,
and a loopback TCP peer. A connection on a Unix socket has no TCP peer and is
trusted as transport, because only the owning user and root can open it; it
still needs the header:

```sh
tailscale serve --bg --http=18790 http://127.0.0.1:18791
```

In `gateway` mode, the trusted proxy instead supplies `Stats-Gateway-Secret` and
`Stats-Tailnet-Identity`. Protect the secret file and restrict access to the
Node listener; the proxy must remove client-supplied identity headers before
adding its own.

Because `tailscale serve` attaches the identity to every request from a
user's device, a page on another site could otherwise drive writes. Every
`/api/v1` request that is not `GET`, `HEAD`, or `OPTIONS` is rejected with
`403 forbidden` when its `Origin` differs from the request's own origin
(`Host`, with `X-Forwarded-Proto: https` for TLS) or its `Sec-Fetch-Site` is
`cross-site`. Clients that send neither header, such as `curl` and
`statsctl`, are unaffected. `POST /api/v1/admin/hosts` also requires
`Content-Type: application/json` and answers `415 unsupported_media_type`
otherwise. The Worker applies the same rule behind the gateway.

### Production in the Threadripper guest

Threadripper terminates HTTPS for `stats.17166969.xyz` on its Tailscale address.
Caddy uses the identity sidecar and forwards authenticated traffic with
`Stats-Gateway-Secret` to `127.0.0.1:18489`. The local SSH forward reaches
`127.0.0.1:8080` in `stats-recovery-vm`. The guest runs `stats-node.main`
and owns the SQLite data. The same hostname on port 18467 accepts only
signed application-event and deployment-marker POSTs. The IaC stats-edge
unit translates the source of local container traffic to that port on
Threadripper's tailnet address. The gateway verifies identity and Stats
still checks each service token. Port 443 has no such translation.

Production moved to Node on 2026-11-26.
On 2026-11-26 at 15:53 UTC the OpenOrange units, the stats-infra-collector,
the Engine container, Docker and all their data were deleted from the guest;
its root filesystem went from 92% to 7% used. There is no OpenOrange rollback.

Lisa's shared edge and its applications moved to standalone services on
November 29. Runtime retirement closed November 30 after restart, ingress,
producer and replica checks. See the [retirement record](https://github.com/joshuarli/stats/blob/e3102e564/campaign-no-oo.md)
for release identities, guest journal stalls and the confirmed recovery checks.

On 2026-11-27 around 04:21 UTC the host's
`~/.local/share/stats-live-recovery/20261118/` was removed while QEMU still held
the qcow2 open, so the installation kept serving until Threadripper rebooted on
2026-11-28; with no disk or seed ISO the VM could not start and the public
origin returned 502. The guest was rebuilt fresh at 21:07 UTC from the Alpine
3.24 cloud base at the same path: Node 26.13.1 in `/opt/node`, release
`2d848e680d70`, and an empty installation with no host or service registrations.
All telemetry before 2026-11-28 21:09 UTC is gone. At 21:25 UTC the four
remote producers (`threadripper`, `lisa`, `tim`, `m1-max`) were re-registered
with `deploy/node/restore-registrations.mjs` from SHA-256 verifiers computed on
each host. `sentry` is this Mac: its host and the nine services in
`~/.config/stats/services/` were restored at 21:37 UTC from their own token
verifiers, with `statsctl check hosts --hosts lisa,threadripper,sentry,tim,m1-max` passing for all five expected hosts. The
stale 19.2 GiB Nov 18 guest backup was deleted. The new guest
has a new SSH host key: Lisa's and the host's `known_hosts` entries for
`stats-native-rehearsal` were replaced to match, and the guest's
`/etc/ssh/sshd_config.d/01-rehearsal-forward.conf` permits the loopback forward
to 8080. The overlay disk now names the copied `base.qcow2` beside it in the
recovery directory, so it no longer depends on the build tree. The rebase was
done during a planned guest stop at 21:28 UTC; the Node unit came back without
intervention and public health stayed 200.

The default OpenRC runlevel starts `stats-recovery-vm` and its watchdog,
`stats-local-tunnel`, `stats-edge-identity`, and `stats-edge` on Threadripper.
The guest starts `stats-node.main`. The VM unit fails loudly if its disk
or seed ISO is missing, and the Node unit retries without limit. On 2026-11-28
each entry's runlevel link and started status were verified without a host
reboot; no reboot was performed as part of the repair. Durable roots are
declared in `/etc/conf.d/stats-recovery-vm`; never remove the recovery
directory while QEMU holds its disk or a backing file. Run
`deploy/native/cleanup-guard.sh DIR [CONFIG]` first: it refuses when the
unit's `recovery_dir`, a QEMU process's cwd/command line, or an open file
still points into that directory.

On 2026-12-05 the recovery directory was missing again. QEMU still held the
unlinked disk and seed ISO open, so they were preserved through a graceful
shutdown and recovered to `/var/lib/stats-recovery-vm`. The guest restarted
with its original SQLite data and release; no backup rollback was needed.

The guest has 2 GiB and a virtio balloon with free page reporting
(the `stats:recovery` unit in IaC); its cgroup
reserves `memory.min 1G`. Until 2026-11-26 it had 4 GiB and a 5 GiB
reservation, and QEMU kept every page the guest had touched, so the host
showed about 4.1 GiB resident while Stats used under 300 MiB (mostly page
cache). After the change the host shows about 640 MiB and the guest 180 MiB
used.

| Piece | Location |
| --- | --- |
| Unit | `/etc/init.d/stats-node` ([source](../deploy/node/stats-node.openrc)), instance `stats-node.main`, user `stats-node` |
| Release | `/opt/stats-node/releases/<commit12>/cloudflare/src/node/main.mjs`, the built assets beside it and `REVISION`; `/opt/stats-node/current` links to the active release |
| Configuration | `/etc/conf.d/stats-node.main` (`stats_data`, `stats_listen`) |
| Secrets | `/etc/stats-node/gateway-secret`, `/etc/stats-node/verifiers.env` (`INFRA_METRICS_TOKEN_SHA256`; its `PLATFORM_BRIDGE_TOKEN_SHA256` is read only by the Cloudflare adapter), root:stats-node 0640 |
| Data | `/var/lib/stats-node/main/`: `stats.sqlite`, `stats.sqlite.observe/`, `stats.sqlite.metrics/`, `RESET.json` |

OpenRC creates a cgroup for each instance. The startup hook gives group
`stats` read and traversal access on the instance cgroup so the host agent
can collect CPU, memory and I/O counters after each restart.

The server runs with `STATS_AUTH=gateway` and the guest's ordinary network, so
service probes reach their health URLs. The authoritative deployment command is
`make stats-deploy` ([source](../deploy/native/deploy.sh)): it refuses an
uncommitted tree, builds a release tree and hands it to `iac package stats:production`
and `iac deploy stats:production` (see [delegation](delegation.md)). IaC reaches the
guest through Threadripper's guest SSH route, installs and verifies the
release, switches `/opt/stats-node/current`, restarts `stats-node.main` and
requires `/health` to report `stats-node-<release>` with status `ok` or
`degraded`. A failed restart or probe restores the previous link and
configuration; an interrupted deploy is settled by the next `iac deploy` or
`iac rollback`. After a successful activation the script records a deployment
marker for the service `stats`: version `stats-node-<commit12>` (the
release the health body reports), marker id
`production:threadripper:<UTC timestamp>-<commit8>`, message
`iac deploy <commit12>`, using `STATS_DEPLOY_TOKEN_FILE` (default
`~/.config/stats/services/stats.json`). A marker failure exits nonzero after
reporting the manual command and leaves the healthy activation in place without
rolling it back. Keep the existing SQLite data and verify guest-local and
canonical health.

#### Rolling back the receiver

`make stats-rollback` (`deploy/native/deploy.sh --rollback [RELEASE]`; `make stats-rollback RELEASE=<release>` names one) first reads `iac status stats:production --json` and changes nothing until it passes four checks. The target is the named release or `rollback_to`, with an optional `stats-node-` prefix removed, and must be 12 lowercase hex characters, which is how iac names a release. It must also appear in `recorded_releases`, differ from the live release, and the status must report no `in_progress` run (settle one with `iac settle stats:production` first). Then it runs `iac rollback stats:production <release> --yes`.

A target that predates frame digests (commit 722d6e1, first deployed in `stats-node-5ca0b420ddce`) needs one step before that, because the store keeps the digest table and both triggers, the older release keeps writing digest rows into them, and it rejects a snapshot that includes the table. When the repository cannot show that the target contains 722d6e1, the script stops `stats-node.main` in the guest and runs [`drop-frame-digests.mjs`](../deploy/native/drop-frame-digests.mjs) through `guest-ssh.sh` as `stats-node`. The script opens `stats.sqlite` and every `stats.sqlite.observe/*.sqlite` in turn and takes each store's exclusive lock first, so a store still in use changes nothing and the script exits 2. It then drops `observe_frame_digest_insert`, `observe_frame_digest_delete` and `observe_frame_digests` with one transaction per store, committed one store after another. A crash between commits leaves some stores dropped and some not, which is safe: the drop is idempotent, so rerun the command. An unknown or unresolvable target counts as older, and dropping the digests for a target that has them is harmless because the current release rebuilds them from the stored frames at its first open. A target that contains 722d6e1 leaves the stores alone.

If the drop fails, `iac rollback` never ran, so the script starts `stats-node.main` again at once. If `iac rollback` exits non-zero after the receiver was stopped, the script prints `checking iac status (up to ~5 min)` and reads `iac status` again, which waits on the readiness probe, so do not interrupt it. It starts the receiver (a no-op when it is running) unless iac reports an interrupted run, then exits with iac's status. With an interrupted run or an unreadable status it prints the recovery instead (`iac settle stats:production`, then rerun or start the receiver with `sh deploy/native/guest-ssh.sh 'rc-service stats-node.main start'`). The [rollback caveats](roadmap.md#stuff-production-qualification-2026-12-20) about the retention cap still apply.

#### Draining observation stores offline

`main.mjs drain` opens every observation store under `STATS_DATA_DIR`, runs
cleanup until no store reports more work, and exits with one
`observe_drained` line per run. It holds the stores' exclusive locks, so it
refuses to run while the server is up (`STATS_DATA_DIR ... is in use`). It
commits every 50 passes with `synchronous = NORMAL` and checkpoints after each
commit. An interrupted drain keeps what it committed and the next run continues.
The server keeps `synchronous = FULL`.

Use it when a release would otherwise start with a large cleanup backlog on the
event loop, such as SIG-1A's first eviction of `stuff`: 2.1 million events, a
backlog that took 8,342 passes. Run it in the deploy window with the new release's bundle:

```sh
du -sk /var/lib/stats-node/main; df -k /var/lib/stats-node   # preflight: free must exceed twice the data directory
rc-service stats-node.main stop
cp -a /var/lib/stats-node/main /var/lib/stats-node/pre-drain   # fresh backup, about 15 s for 3.8 GB
doas -u stats-node env STATS_DATA_DIR=/var/lib/stats-node/main node /var/tmp/stats-drain/main.mjs drain
```

The free space covers the backup, which is as large as the data directory,
plus the drain's WAL (300 MB at its peak on the production copy) and SQLite's
temporary files during the first open's migration. The drain does not shrink
the file: it ends about 3.2 GB, 98% free pages that later writes reuse.

**Interrupted drain.** Killing the drain (SIGKILL at a commit on the production
copy) leaves a store that passes `pragma quick_check`; a rerun continues from the
last commit. If the window closes before the drain finishes, either rerun it or
start the new release on the partly drained store, whose bounded cleanup finishes
the rest at the cost of the event-loop stalls the drain exists to avoid.

**Restore instead.** To abandon the deploy, replace the data directory with the
backup and start the previous release:

```sh
rc-service stats-node.main stop
mv /var/lib/stats-node/main /var/lib/stats-node/failed-drain
cp -a /var/lib/stats-node/pre-drain /var/lib/stats-node/main
rc-service stats-node.main start
```

If `make stats-deploy` already activated the new release, run
`iac rollback stats:production --yes` after the copy instead of starting the service.

The backup is the pre-migration store, which only the previous release opens.
On the production copy (2026-12-20), the previous release opened a backup restored this way in 4 s, with health checks ok, read routes answering, unchanged schemas and `pragma quick_check` passing on every store.
A restore loses whatever was ingested after the stop: nothing, if the service
stayed stopped.

Then deploy as usual with `make stats-deploy`, which starts the service. Ingest
is down from the stop until the new release listens. Producers queue at most
256 events and drop the oldest past that, reporting the drop in their delivery
counters. At `stuff`'s average of about 3.6 events a second, each minute of
downtime loses about 220 of its events once its queue is full.

`make stats-deploy-check` is the read-only form: `iac status stats:production` prints the
live release, its health, the rollback target and recent activations. A restart takes about
one second to readiness (ten cycles measured 0.66–1.03 s). The Cloudflare
compatibility lane is `make worker-check`.

The cutover started a fresh installation: the OpenOrange installation answered
503 on its admin and host routes, so no logical export was possible. Host IDs,
names and token verifiers and service registrations were rebuilt from each
producer's own configuration with
[`restore-registrations.mjs`](../deploy/node/restore-registrations.mjs). Its
input holds only SHA-256 verifiers (`tokenSha256`, `deployTokenSha256`,
`ingestTokenSha256`) computed on each producer, so no plaintext token is
copied to the guest. It does
not restore collection profiles or service lifecycles; set those again afterwards. It
writes `RESET.json` with the restored names and any service left without a
usable token (`agentctl-node`, `oo-platform`, `oo-tunnel`, the ingest token
of `stats` and the deploy token of `tansu`). Telemetry before 2026-11-26
04:57 UTC is not in this installation.

The rebuild missed `m1-max`, whose agent was not among the configurations
read; it was registered at 09:30 UTC from its own `hostId` and token
verifier, so the agent kept its credential. At 09:35 UTC each token named in
`RESET.json` was rotated with `statsctl service token rotate --service NAME --credential-file FILE` into
`~/.config/stats/services/NAME.json` on sentry. Each new ingest token was
confirmed with a non-JSON batch (415 rather than 401) and each deploy token
with an empty marker (400 rather than 401), so nothing was written. No
producer reads the `agentctl-node`, `oo-tunnel` or `stats` tokens.
Lisa's old platform producer retired with OpenOrange. The November 29
retirement checks confirmed agentctl events reached the scoped Stats receiver. Tansu reads its deploy token through
`STATS_DEPLOY_TOKEN_FILE`; point it at `~/.config/stats/services/tansu.json`.

### The Node origin

The Vite SSR build bundles its runtime dependencies. The packaging regression
stages only that bundle and its assets, then denies workspace reads.

`tailscale serve` attaches the caller's identity to every tailnet request, so
`deploy/deployed-smoke.sh` reports its no-credentials check as a failure against
the tailnet origin; the rejection paths are covered by `make node-e2e`.

Provision a host through the tailnet origin as on the Worker, with
`POST /api/v1/admin/hosts` and `{"name": "<label>"}`; the token is shown once. Set or
change a profile with `PATCH /api/v1/admin/hosts/<id>` and
`{"collection": {"profile": "economical"}}`, and change the agent's config to match. Register a virtual machine under the machine it runs on with
`PATCH /api/v1/admin/hosts/<id>` and `{"guestOf": "<machine id>"}`, so the Hosts page does not count
its hardware twice; [guests](architecture.md#guests) has the rules. Schema version 16 adds that
field. The release before it ignores the field and lists guests as ordinary hosts.

Schema version 14 adds the profile and the service lifecycle. The release before it
(`4ec18abadc83`) opens such a database and ignores both: every host goes back to the
45-second rule, so an economical host reads offline between uploads, and a finite service
without a health URL reads `missing`. The registrations are still there after rolling
forward again.

Retire a machine that is gone for good, by ID because names repeat:

```sh
statsctl hosts --json
statsctl host retire --host h_... --reason worker-destroyed
statsctl hosts --retired --json
```

[Host retirement](architecture.md#host-retirement) says what that keeps and refuses. Schema
version 15 adds it. Release `4ec18abadc83` opens such a database, lists retired hosts as
revoked and refuses their tokens. If that release rotates such a token, the token works until
the newer release runs again, which refuses it.
`make node-e2e` runs `deploy/deployed-smoke.sh` and the real agent against a
local instance.

`statsctl` picks its target from the origin. A host ending in `.ts.net`, or a
bare name with no dot, is a Node origin: statsctl sends no credential, because
`tailscale serve` adds the identity. Service administration, inspection, checks,
markers and deployments work there, as do `observe application`, `check hosts`
and `verify --service`. Project/Cloudflare-only commands exit 2 with
`unsupported_on_target` before a request. Command help lists the supported
targets.

Verify the expected online roster with an authenticated read from the
service that accepts production ingest.

```sh
pnpm --dir cloudflare -s statsctl check hosts --hosts threadripper --max-age 2m --json
```

Exit 7 means at least one expected host is missing, ambiguous, revoked,
retired, or stale. Take a retired host out of the expected list. The check uses the server receipt timestamp, so a dashboard
snapshot can return HTTP 200 while this check fails. A host with a
[collection profile](architecture.md#collection-profiles) is judged by its registered
interval, and can also be `offline`, `awaiting-first-observation` or `unknown`. An explicit
`--max-age` applies to every host, so leave it out when the list has an economical
host. A `statsctl` older than the profiles always uses its own age; give it
`--max-age 8m` for such a host. Repeat across two
reporting intervals during recovery and verify history for the affected
range separately.

### What the compute hosts did

These commands answer questions about a service of finite work, here `boxes`. Each answer states its window, units,
warnings, what each value is (`payload.values`) and what cannot be known (`payload.cannotKnow`).
Counts are of received events: undelivered work is not included, and on a Boxes host
`boxes receipts ls` shows what is pending, rejected or expired.

| Question | Command after `statsctl` | What it cannot say |
| --- | --- | --- |
| Which hosts are available? | `hosts --json` | Whether a host accepts more work |
| Which are permanent, economical or ephemeral? | `hosts --json` (`profile`; `default` means none was registered) | |
| How many workloads ran on each host? | `observe application --service boxes --by host --backend any` | Work that was not delivered; the host ID is a claim |
| Which succeeded, failed, timed out, were cancelled or lost? | the same with `--by outcome` | Boxes has no `timed_out`: a timeout inside a job is `failed` |
| How long did they take? | the same with `--by operation` or `--by backend` | The duration of lost work |
| Where are the bottlenecks? | `hosts --window 24h` (`use.constraints` by `constraintRule`) | Whether the network was one, or what a workload used |
| Which backend is more efficient? | the same with `--by backend`, then `hosts --window 24h` | Work per CPU-second: no job is accounted for on its own |
| How does the release compare with the previous one? | the same with `--by release` | Whether both ran the same work |
| Which instances are missing telemetry? | `hosts --json`, then `--by host` (`hostsWithoutEvents`) | Machines that were never registered |
| What useful work do I get? | `--by host`, then `hosts --window 24h` | Whether the work was useful |

## Services and deploy markers

A service names the hosts a deployable runs on. A deploy script records each
release with a marker, authenticated by the service's deploy token. Routes,
rules, and responses are in `docs/architecture.md`
([Services and deploy markers](architecture.md#services-and-deploy-markers)).
The statsctl commands `deploy mark`, `services`, and `service deployments`
record and read markers.

Create a service once with a human credential. The 201 response is the only
place the deploy token appears, so write it straight to an owner-only file.
From a tailnet device the gateway asserts identity, so the request carries no
credential:

```sh
umask 077
mkdir -p .work/credentials
curl -sS https://stats.17166969.xyz/api/v1/admin/services \
  -H 'Content-Type: application/json' \
  -d '{"name":"web","hostIds":["h_..."],"healthUrl":"https://web.example.com/health","unit":"web.service"}' \
  > .work/credentials/web-deploy.json
```

On Node, `tailscale serve` adds the identity, so the request carries no
credential:

```sh
umask 077
mkdir -p .work/credentials
curl -sS http://threadripper.tailcf741.ts.net:18790/api/v1/admin/services \
  -H 'Content-Type: application/json' \
  -d '{"name":"stats-node","hostIds":["h_..."],"healthUrl":"https://stats-node.example.com/health"}' \
  > .work/credentials/stats-node-deploy.json
```

Record a deploy after it succeeds. The token file is the creation response
saved above. `statsctl` checks its mode is 0600 and its `name` equals `--service`,
sends the token only in the `Authorization` header, and sends no other
credential on either target. `--host` defaults to the service's `hostIds` from
the file, and `--marker-id` defaults to `v-<version>`, so repeating a deploy is
idempotent:

```sh
pnpm --dir cloudflare -s statsctl deploy mark --service stats-node --version COMMIT --message release --token-file .work/credentials/stats-node-deploy.json --origin http://threadripper.tailcf741.ts.net:18790
pnpm --dir cloudflare -s statsctl service deployments --service stats-node --origin http://threadripper.tailcf741.ts.net:18790
```

Replace `COMMIT` with the version, such as `git rev-parse --short=12 HEAD`.
Give each deploy its own `--marker-id`, such as `d-<commit>-<UTC deploy time>`, so a
later rollback to an already-marked commit still shows on the timeline. With the
`v-<version>` default, that repeat would be a no-op.

A new marker answers 201. Sending the same marker again answers 200 with the
stored one, so a retry is safe; `deploy mark` exits 0 for both. Pass
`--at-ms` with the recorded activation time to make a delayed retry keep it;
without it the server stamps the receive time. The same
`markerId` with a different version, message, host set, or `--at-ms` answers
409, which
`deploy mark` reports as `marker_conflict` with exit 2. A 401 or 403 exits 3,
and so does a redirect or login page (`access_challenge`).

The marker `POST` goes to `/ingest/services/NAME/deployments` and ignores
gateway and Tailscale identity, so any process that can reach the origin can
mark with the token; the readback stays on `/api/v1` and needs identity.

### Comparing a service's deployments

Once a service has two markers more than the window apart and its hosts have
reported across both, the dashboard's Services page and `statsctl verify` compare
them. The Services page is `#/services`. It lists each service once, worst first; use on each
host is under the service's Resources. A service page is `#/service/NAME`, with
the deployments timeline and the before and after table. A source the service
lacks (no health URL, no host data in a window) shows as unavailable, never zero.

```sh
pnpm --dir cloudflare -s statsctl verify --service stats-node --deployment latest --policy bench/policies/service-example.json --origin http://threadripper.tailcf741.ts.net:18790 --json
```

The policy is strict JSON, schema `statsctl-policy/1`, with `id`, `hypothesis`,
`service`, `metric`, `operation`, `work`, `direction`, `minChangePercent`,
`floor`, and `window`. `metric` is one of the level metrics or application
metrics in [Service comparison](architecture.md#service-comparison). A level
metric rejects `operation` and `work`; `application.duration` and
`application.failure` require `operation`; the per-work metrics require
`operation` and `work`. There are no guardrails and no waiting. It makes one
read. Exit 0 improved, 5 pending (the after window has not settled; run it
again), insufficient-data (a source or counter is unavailable) or
insufficient-coverage (fewer producers reported than
[expected](integration.md#producer-coverage)), 6 unchanged
or confounded, 7 regressed. Every output states that resource levels and
per-work ratios are descriptive, not causal. A per-work ratio is unavailable,
with the reason, when the operation's counter is incomplete or the service
cgroup is shared by more than one operation. Service CPU and I/O per work are
per observed work, and the verdict says so: Stats does not record producer
drops, rejected batches or sequence gaps. A truncated or failed application read
makes every application metric `insufficient-data` with reason code
`application-truncated` or `application-unavailable`, and a five-minute bucket
with no events while the service was up does the same for CPU and I/O per work
with `application-gap`. Host metrics include every process
on the hosts the marker names; when the agents on those hosts report the
service's cgroup in both windows, `service.cpu`, `service.memory`, and
`service.io` supersede `host.cpu`, `host.memory`, and `host.disk`. The host rows
stay in the response after the rest, marked `supersededBy`, so a policy on a
host metric is still judged and carries a reason naming the better measure.

The Node server probes each service's `healthUrl` every 60 seconds. Configure a
reachable endpoint for every service. A container without access to an
endpoint records the probe as down.

## Verified environments

Historical validation, superseded as production status by the 2026-11-14
[OpenOrange cutover](openorange.md#cutover-record-2026-11-14).

Recorded 2026-10-31:

- **Cloud:** live ingest, exact-replay dedupe, latest and 1 h history, the
  dashboard with CSP and frame protections, rotation, and revocation at
  `https://stats.17166969.xyz`, on the account's free plan.
- **x86_64 hosts:** Ubuntu 24.04.4 LTS under systemd and Alpine edge under
  OpenRC uploaded live samples; the sequence continued across restarts, a
  stopped host became offline after 45 s, and Alpine reported PSI as
  unavailable.
- **aarch64, container-scoped:** the static binary ran `--version`, `--once`,
  `--bench`, and a full agent run against a local HTTPS ingest in
  `debian:13-slim` (under `contrib/supervise.sh`) and `alpine:edge` (under
  OpenRC, started with `rc-service -D` because container networking cannot
  satisfy `need net`) on OrbStack. This does not cover kernel behavior,
  systemd boot, reboot persistence, or block telemetry.
- **Performance and BPF:** see [`bench/README.md`](../bench/README.md) and
  [README](../README.md) (agent config, opt-in `block-latency` feature).

Not yet verified:

- Project collection on the live account, checked on 2026-11-01 after an
  Access login. The Worker (version `8390a8f6`) was deployed; the cron reached
  the Durable Object about eight minutes later and then every five minutes, and
  every recorded run was `ok`. Runs took 0.5 to 2.1 s and read about 8 M rows
  each. The binding accepts `logs.workersLogs` despite its docs, and all four
  probes reported up from the edge (`site` was down in one of the first five
  runs, 200 on every check afterwards).
- Parity with `cf sql query` did not meet the 5% gate at first. Across 14
  five-minute buckets, 11 matched and three differed: 16:05 UTC stored 12,064
  against 13,424 (-10%), 17:05 stored 8,864 against 7,344 (+21%), and 17:15
  stored 4,032 against 4,016. A temporary route that returned the raw binding
  rows for the collector's exact query (since removed) matched the CLI row for
  row at 17:48, and the store was shown to overwrite a higher value with a lower
  one. The 17:05 and 17:15 buckets then converged to the CLI values on the 17:50
  run, so the binding's view of a bucket can trail the CLI's by 10 minutes or
  more, and a bucket keeps whatever the last run inside its 90 minute window
  saw. The 16:05 bucket left that window still stale and stays 10% low. The
  cause of the lag is unknown (a deploy at about 17:46 also fell between the
  stale and the corrected runs, so a binding-side result cache is possible).
  The open choices are a longer collection window, which reads more rows per
  run, or accepting an error of about 10% on the largest buckets.
- Parity re-run on 2026-11-06 at about 04:50 UTC, with the Worker `stuff`: 279
  settled buckets compared, 275 exact. Four differed, all on 2026-11-05: 11:10 stored 44 against 8,
  15:25 stored 12 against 16, 16:25 stored 284 against 296, and 16:40 stored 200
  against 204. Total stored 14,624 against 14,608, an error of +0.1% against the
  5% gate. The 11:10 bucket stores more than the CLI returns, which the lag
  explanation above does not cover; it is a single bucket and unexplained.
- Cron delivery seen from 2026-11-04 01:00 to 2026-11-06 05:00 UTC: 620
  five-minute slots, 618 scheduled invocations reached the tail. Three slots had
  no on-time run, all in one event on 2026-11-05: 09:35 and 09:40 never started
  and 09:30 started at 10:31:36, 61 minutes late. That is 0.5% of slots; eight
  more invocations (1.3%) ended in an exception.
- Source retention seen on 2026-11-01: `logs.workersLogs` served from 04:58
  UTC that day, `events.r2CombinedOperations` served the full 7 days queried,
  and `states.r2CombinedStorage` could not be probed (state datasets allow only
  `MAX`).
- Ingestion lag seen on 2026-11-01: the newest Worker event was 6.7 minutes old
  during steady traffic and 22 minutes old in a quiet period, so the 45 minute
  settle time has margin; keep it until several days of samples exist.
- aarch64 on a bare host: kernel, init, and reboot persistence.
- Workers Paid limits, spend alarms, and overage behavior at fleet scale.
- The Niceforge runner deep link on a live runner host.

## Historical ingest cutover

2026-11-04: deployed `stats` version
`2f38a11c-a42e-4cb4-8101-2cfe16c4d865` and `stats-observe` version
`eff00be4-1139-4790-9dc5-54487d41285e`, replacing `stats` version
`3a4ea033-34f4-492c-99a7-7899874fd227`. Updated `threadripper` (x86_64,
`deploy/hosts.json`), `sentry` (macOS arm64, local), and `m1-max` (macOS
arm64, `make add-host`). All three reported fresh receipts, and 24-hour,
7-day, and 30-day history still returned points from before the cutover.
