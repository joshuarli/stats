# Testing

Run the narrowest target while iterating, `make test` for every local suite, and `make check` before release.

| Command | Covers |
| --- | --- |
| `make test` | Fixtures, agent, Worker, dashboard, both end-to-end flows, local smoke, profile, and the offline stack on macOS and Linux. It does not run `make integration-producer` |
| `make fixtures` | Ingest corpus manifest, size budgets, cross-file constants, and byte/row accounting |
| `make agent-test` | Rust unit tests, golden-frame reproduction, annotated vectors, acknowledgment decoding, seeded prefix properties |
| `make agent-e2e` | The built agent binary sampling this host and delivering through the built Worker and Durable Object |
| `make smoke-local` | `deploy/deployed-smoke.sh` against the built `stats` and `stats-observe` Workers in local workerd |
| `make integration-local` | Local tests, the local-stack browser spec and the canonical development-loop regression under `scripts/offline-run.sh`, which denies non-loopback network on macOS and Linux; fails on any undeclared outbound request or `cf` call |
| `make integration-producer` | `test/producer/` under `scripts/offline-run.sh`: a checkout through the recorded Nanoshop producer export with Nanoshop's Stripe simulator and mailbox, read back by a real `statsctl`; needs `NANOSHOP_DIR`, so `make test` and `make check` do not run it |
| `make dev` | An offline UI with frontend HMR, automatic backend rebuild/reload, owned loopback ports and persistent state. see [development](development.md) |
| `make node-e2e` | `deploy/deployed-smoke.sh` and the `agent-e2e` flow against the Node server on a scratch data directory, plus its SIGTERM drain and startup checks |
| `make bench-local` | Row, statement, and byte counts for ingest and collection on the local stack (see `bench/README.md`) |
| `make profile-local` | `cloudflare/scripts/profile.mjs` against a `cf`-built Worker output directory: hosts it beside the local stack, drives a workload, and prints per-operation CPU, wall, SQLite rows, R2 operations, and projected cost (see [profiling.md](profiling.md)) |
| `make profile-test` | `test/profile/`: hosts the checked-in fixture producer, drives exact counts, and reads the profile back; its files end in `.node.ts` so the Workers-runtime vitest run does not collect them |
| `make ingest-bench` | Encoder, decoder, and end-to-end ingest timings (see `docs/binary-ingest.md`) |
| `pnpm --dir cloudflare test:scripts` | `deploy/*.sh` and `capture-project.sh` under stubbed `ssh`, `curl`, and `cf` with no network: SIGHUP, SIGINT, and SIGTERM run one cleanup and then re-raise the signal, so the script dies by it and a calling shell or `make` loop stops too; and a deploy reports success only on a receipt that arrives after the restart |
| `make cloudflare-test` | Worker typecheck, Workers-runtime tests, the observe core under `node:sqlite`, the two-Worker tail test, and the Node server's auth and Worker-parity tests |
| `make dashboard-test` | Dashboard build, Playwright tests (including one against the Node server), and the tracked-PNG check |
| `make lint` | Type-aware Oxlint |
| `make preview` | Built dashboard served from captures on `http://127.0.0.1:4174/` |
| `make dashboard-bench` | Paint and transfer medians from the legacy preview profile; the production capture has history only for lisa, so its Fleet page renders no rows |

`make agent-test` on macOS does not compile the Linux-only readers. Run it on
Linux before changing them.

## Where each subsystem is tested

`make test` runs the local suites.
Linux CI runs `make test-ci` and the dashboard browser tests without screenshot
comparisons. The opt-in macOS dashboard workflow runs the same browser tests
with the macOS-rendered goldens and is required for release publication. CI
does not run the separate offline `integration-local` gate. That gate needs
macOS, or Linux with user and network namespaces enabled.

| Subsystem | Tests |
| --- | --- |
| Agent CLI, config and exit behavior | `agent/tests/`, `agent/src/config.rs`; installer: `cloudflare/test/scripts/installer.test.ts` |
| statsctl flags, exit codes and outputs | `cloudflare/test/cli/`, `cloudflare/test/cli-worker.test.ts` |
| Producer APIs (TypeScript, Rust and XSH) | `cloudflare/test/producer/`, `packages/stats-producer/` tests, `packages/xsh-producer/tests/` (run by `cloudflare/test/producer/xsh-producer.test.ts`); fleet consumers: discover and tansu |
| STB2/STA2 wire and stored history | `fixtures/v2/`, `agent/tests/conformance.rs`, `cloudflare/test/ingest/`, `cloudflare/test/binary/` |
| Ingest, auth, health, history, projects and observation endpoints | `cloudflare/test/api.test.ts`, `cloudflare/test/node/`, `cloudflare/test/observe-e2e/` |
| Ongoing incident, silent producers and producer coverage | `cloudflare/test/observe/incident.test.ts` (fixtures shaped like the 2026-12-19 outage), `cloudflare/test/cli/service-check.test.ts`, `cloudflare/test/cli/verify-service.test.ts`, `cloudflare/test/node-e2e/server.test.ts` (`statsctl verify` against a running server), `deploy/observer/observer.test.mts` |
| Collection profiles, host freshness and mixed cadences | `fixtures/collection/settings.json` (read by the agent and the receiver tests), `cloudflare/test/node/host-cadence.test.ts`, `cloudflare/test/cli/check-hosts.test.ts`, `cloudflare/test/scripts/provision.test.ts` |
| Guests of a host | `cloudflare/test/node/host-guests.test.ts`, `cloudflare/test/ui/lifecycle.spec.ts` |
| Host retirement, reconciliation and churn | `cloudflare/test/node/host-retirement.test.ts`, `cloudflare/test/cli/check-hosts.test.ts`, `cloudflare/test/ui/node.spec.ts` |
| Workloads by host, release, backend, operation and outcome; host use | `cloudflare/test/observe/workloads.test.ts`, `cloudflare/test/node/host-usage.test.ts`, `cloudflare/test/cli/workloads.test.ts` (a local node with four hosts and receipts shaped like those of Boxes) |
| Upgrade from an earlier release with unchanged reads | `cloudflare/test/node/release-upgrade.test.ts`, against a database and responses recorded from release `4ec18abadc83` in `fixtures/release-4ec18abadc83/` |
| Config, migration and persisted state | `cloudflare/test/migration.test.ts`, `cloudflare/test/local/upgrade.test.ts` (needs the baseline build) |
| Dashboard behavior and assets | `cloudflare/test/ui/` |
| Performance | `make ingest-bench`, `make dashboard-bench`, [benchmarks](../bench/README.md) |

## Menu bar checks

On macOS, `cargo test --locked` in `menu-bar/` covers rates, gaps, stale and disconnected
states, warning order, click targets and signal identity, and launches the program once.
Neither CI nor `make check` runs it, so run it after changing the crate or the agent's
awareness types. To look at a view without a collector or
screen recording permission:

```sh
cd menu-bar
cargo run -- --fixture fixtures/fixture.json --capture ../.work/tmp/ram.png --view ram
```

The `viewer_contention` example clicks and reads the running viewer through the
accessibility API while a stand-in collector answers it, first on an idle host and then
with 1.5 times the host's memory in use. It checks that a click opens a popup within 2 s,
that a new warning appears within 5 s, that a slow collector's samples keep ageing and
stop being called live after 10 s, and that no older warning replaces a newer one. It
needs a disposable Mac, so run it with `gh workflow run awareness-macos.yml`.

## Resource awareness checks

The [reader comparison](awareness.md#reader-comparison-with-mactop-2026-12-30-mac177)
retained every Stats reader. The owner closed the comparison on December 31.
Repeat matched contention tests only if proposing a replacement. Production
qualification still exercises the retained readers under contention.

`make agent-test` includes the deterministic awareness tracker, checkpoint and
Unix-socket tests: pressure critical/recovery/gap, growth windows and recovery,
PID reuse, reparenting/nested attribution and nearest-root charging, permission
loss coverage, cursor replay/gap, bounded malformed requests and slow
subscriber drop, and same-boot restart reconciliation. The portable contract and
the Mac R0 record are in [awareness.md](awareness.md).

The `awareness_contention` example runs a static Linux agent with production
settings in a disposable VM of 2 CPUs and 1 GB (`pressure`) or 4 GB (`growth`):

```sh
cd agent && cargo run --release --example awareness_contention -- pressure|growth [CYCLES] [AGENT_BINARY]
```

It needs `qemu` with hardware acceleration, Docker (to fetch the VM's kernel) and
the `ARCH-unknown-linux-musl` Rust target; by default it tests the binary from
`make agent-build` for the host's architecture. The same program is the VM's init
process.

`pressure` first runs a busy host with free memory, which must not warn. It then
repeats episodes of memory thrashing alone, with 16 CPU-bound processes, and also
with process churn, a full journal and a slow subscriber, while uploads stall
throughout; it ends by freezing and by killing the agent. `growth` starts one
growing child under a registered parent, on an idle and on a busy host. A locked,
high-priority process reads the kernel's pressure figures every 100 ms, so latency
is measured from there.

The check prints one line per measurement. It fails on an induced episode that the
follower does not hear of, a pressure warning later than 5 seconds, a growth
warning later than 200 seconds or without its owner, an episode that was not
induced, a missing end or recovery, or a lost or duplicated episode; each has its
own `failure` line. Contention stays inside the VM.

On macOS the same profiles exhaust the machine they run on, so they run only on a
disposable runner: `gh workflow run awareness-macos.yml`.

For a live local check, point an agent config at a closed loopback endpoint,
run it with `XDG_RUNTIME_DIR` set to scratch under `.work/tmp`, and use `stats
status --json`, `stats ps --json` and `stats explain --pid PID` against that
runtime socket while uploads fail. Never point tests at production or print
token files. Contention and seven-day soak results must follow the profiles in
[awareness.md](awareness.md); deterministic tests alone do not qualify a
milestone.

## Process shutdown diagnostics

`cloudflare/test/scripts/orange-deploy.test.ts` checks that cancellation terminates
an owned grandchild even when it ignores SIGTERM.

If the development shutdown test reports a remaining PID, compare the captured
process state, parent and start time before diagnosing a leak. A zombie or reused
PID can make an existence check misleading. The cause of the recorded Linux
shutdown failure was not established.

## Local stack

`pnpm run test:local` obtains fresh matching outputs and runs the Cloudflare
topology in Miniflare without a Cloudflare login. The app-level outbound guard
rejects undeclared requests. `make integration-local` adds the macOS OS sandbox.
See [development](development.md) for file/name selectors and the JSON inventory.

- **Topology.** `cloudflare/local/topology.ts` builds the Miniflare workers
  from the built `worker.config.json` of both Workers, the config
  `cf deploy --prebuilt` ships. It throws on any config key or binding type it
  does not map, and on a binding the stack depends on that is missing. Every
  test that loads the `stats` bundle goes through it; `new Miniflare` appears
  only in `cloudflare/local/` and the observe producer stand-ins.
- **Analytics.** `ANALYTICS_SQL` has no local implementation, so
  `cloudflare/local/analytics.ts` binds a `WorkerEntrypoint` in its place. It
  answers a query only when the text and params equal what
  `src/projects/queries.ts` builds for the scenario's registry and scheduled
  time, and throws `unexpected analytics query` otherwise. Rows come from the
  model in `cloudflare/local/scenario.ts`, with per-dataset modes `ok`,
  `empty`, `late`, and `fail`.
- **Scenarios.** `test/local/collection.test.ts` runs S1 to S6: success, late
  and empty data, overlapping and raised windows, a failing dataset and its
  recovery, restart on one persistence directory, and retention past the
  sample horizon. Each compares stored history, `GET /api/v1/projects`, and a
  real `statsctl` process to totals computed from the model, never read back
  from the Worker.
- **Service scenarios.** `test/local/scenarios.test.ts` exercises service
  creation, ingest, read-back, rotation, marker idempotency, invalid credentials,
  and the shared `fixtures/observe-ingest` batch on workerd and Node.
  `fixtures/observe-ingest/manifest.json` freezes `nowMs`; decode frame checks
  against that anchor stay valid forever, but anything validated against the
  real clock must rebase the batch onto `Date.now()` (see
  `test/support/observe-ingest.ts` and `test/observe-e2e/external.test.ts`),
  because the external-event retention window is seven days and the frozen
  fixture crosses it. The real Tansu and Niceforge checks live in
  `test/external/services.test.ts`.
  Select `--suite services-external` with prepared `TANSU_DIR` and
  `NICEFORGE_DIR` checkouts. Those external checks are explicit opt-ins.
- **Upgrade.** `test/local/upgrade.test.ts` opens state written by the last
  build before schema version 8 with the current build. The Linux CI job
  pins that revision, builds both legacy Workers and sets `BASELINE_WORKTREE`.
  The test signs requests with the legacy checkout's test key and verifies
  that its Worker rejects an unsigned request.
  To run the test locally, follow the legacy build steps in
  `.github/workflows/ci.yml`, then select the test through `scripts/run-tests.mjs`.
  An explicit `BASELINE_WORKTREE` requires both bundles. If the variable is
  unset and `.work/wt/baseline` has no build, the local test skips.
- **Offline.** The stack answers every outbound request with 503, and
  `dispose()` throws naming any URL the scenario did not declare. A scenario
  declares the probe URLs in its registry. `scripts/offline-run.sh` adds the
  OS layer: it removes `CLOUDFLARE_*` and `CF_*` and runs its command under
  `sandbox-exec` on macOS. Linux uses `unshare --user --map-root-user --net`
  and brings up only loopback. Linux requires util-linux, iproute2, and enabled
  user and network namespaces. A denied namespace operation fails the run.
  Both paths remove provider credentials before starting the command.
  The macOS launcher copies `ps` into its scratch shim, removes setuid, and
  applies an ad hoc signature. Seatbelt rejects the system setuid binary.
  The Node suite runs through `scripts/run-tests.mjs`, which pins immutable
  build outputs while other tests build with different environments.
  The development-loop test uses the copy for process accounting. Remove
  the copy when the system `ps` can execute inside Seatbelt.
  `test/scripts/offline.test.ts` verifies loopback HTTP, Chromium, blocked
  outbound network and credential removal.
- **Launcher.** `cloudflare/scripts/local-stack.mjs run -- CMD` runs `CMD`
  against an ephemeral seeded stack with `STATS_URL` set to its gateway, so
  `statsctl` reads it without `cf`. `dev`
  serves a persistent stack and prints the same environment.
- **Producer exports.** `run` and `dev` take `--producer DIR`, repeatable,
  and `startStack` takes the same directories as `producers`. `DIR` is a
  Nanoshop producer export (`producer-export.json` version 1, written by
  `nanoshop local export-producer`). The launcher hosts each producer's
  Worker in the same Miniflare as `stats` and `stats-observe`:
  - **Refusals.** The launcher recomputes the export's digest (`sha256:` over
    the sorted `path NUL sha256(file)` lines of every file except the manifest)
    and refuses an export whose files no longer match, before anything starts.
    It also refuses an export with more than one tenant, a service
    `stats-observe` does not observe, a tail consumer other than
    `stats-observe`, a binding type other than `text`, `durable-object`,
    `assets`, and `r2`, and a Stripe, mailbox, or identity origin that is not
    an `http` loopback origin with a port. Two exports in one stack are
    refused when they would share a service (its Worker, collector copy, and
    Durable Object state), a shop port (or the stack's own port), or an R2
    bucket; exports that share none of these run side by side.
  - **Worker.** The Worker is rebuilt from the manifest's
    `tenants[0].worker` with the module contents and assets directory read
    from the export. It listens on `127.0.0.1` at the port of its
    `shopOrigin`, because the shop accepts only its exact `Host`. Send requests
    to that port with the `Host` of `shopOrigin`: inside
    `scripts/offline-run.sh`, `*.localhost` names do not resolve.
  - **Tail labels.** Local workerd sends tail events with no script name or
    version, so each producer tails into its own copy of the collector bundle
    (`<service>-observe`, writing to the `stats-observe` store). That copy
    labels the events with the export's service name and version id.
  - **Persistence.** The first start copies `persist-seed/` into the stack's
    persistence directory and skips `cache/`. When the directory already holds
    a Miniflare namespace index (`metadata.sqlite`), the copy keeps the
    existing one. Any other existing file stops the start. Later starts
    find the producer's Durable Object directory and keep its state, so
    `make reset-local` (or a new `--state`) is the only way to take a newer
    export's data.
  - **Network and cron.** A producer's outbound request to one of the
    origins its manifest declares (`tenants[0].stripeOrigin`,
    `origins.mailboxApi`, `origins.identity`) is forwarded to `127.0.0.1` at
    that origin's port with the origin's `Host`, because `*.localhost` does
    not resolve inside the sandbox. The launcher starts none of them; a
    request to one that is not listening fails in the producer. Every other
    request gets the same offline 503 as `stats`'s and fails the run as
    undeclared. The launcher fires `scheduled` for `stats` only and never the
    producer's cron, which Nanoshop's own local stack fires.

  `fixtures/producers/nanoshop-storied/` is a recorded export: Nanoshop's
  `storied` tenant seeded with its synthetic `alpha` catalog, with tax and
  shipping set through its admin so it can check out, and local test secrets
  only. `test/local/launcher.test.ts` serves it with `dev`, sends
  storefront requests, waits for the sampled counts to flush (about 20 s
  idle), and checks the producer's invocation count and version through the
  window API and a real `statsctl observe routes` process. The checks also
  cover a cart that survives a restart and a tampered copy that is refused.
  To regenerate the fixture, run these commands from a Nanoshop checkout,
  with `S` a scratch directory and `config.json` a one-tenant config for
  `storied` on `http://storied.localhost:8080` with theme `themes/default`,
  settings `tenants/storied/settings.json`, and image host
  `images.alpha.test`:

  ```sh
  node src/main.ts local init --env s3 --root "$S" --config config.json --catalog storied=tests/fixtures/catalogs/alpha.json
  node src/main.ts local start --env s3 --root "$S"
  ```

  While it runs, sign in to the shop's `/admin` as `owner` through the test
  identity it prints, and save the tax settings (rate table: WA 10% on
  lines, OR 0% on lines and shipping) and the shipping settings (origin WA,
  free over 100, local pickup on, zone `West` at 7 for WA, OR, and CA), the
  values Nanoshop's own `tests/local/stack.test.ts` uses. Stop it with
  Ctrl-C, then:

  ```sh
  node src/main.ts local export-producer --env s3 --root "$S" --out "$S/export"
  ```

  Then replace the fixture directory with `$S/export`. The current fixture
  was exported from Nanoshop `campaign/load-p1c`, which publishes one
  operation summary per invocation and leaves each tenant's generated
  `.cloudflare/output` out of the export (4.0 MB in all). The ports are
  chosen at `init` and recorded in the export, so they change on every
  regeneration, and the tests fail if one is already in use.

- **Producer checkout.** `make integration-producer` runs
  `test/producer/checkout.test.ts` under `scripts/offline-run.sh`. It runs
  Nanoshop's Stripe simulator and mailbox as separate processes from
  `NANOSHOP_DIR` (`src/simulator/stripe/main.ts`,
  `src/simulator/mailbox/main.ts`; no install or build there) on the ports
  the export declares, and fails with the preparation command when
  `NANOSHOP_DIR` is unset. A fake provider would not do: the point is that
  the producer's real Stripe calls, signed webhooks, and email pass through
  the stack. The simulator posts webhooks to a relay in the test, which
  forwards them to the shop with its `Host`. The test adds to cart, reviews,
  accepts, and pays with the success card, then runs `statsctl observe
  operations --project nanoshop-storied --json` until it reports exactly
  what the test caused: one `request.cart-add`, `request.checkout-review`,
  and `request.checkout-accept`; one `request.webhook` per webhook the shop
  stored; one `store.rpc.commerceCommand` for the review, two for the accept
  (accept and session record) and one per stored webhook; and as many
  `store.alarm` as a second tail consumer recorded from workerd directly.
  That consumer also totals the operation summaries the producer published;
  for `request.checkout-accept` and `store.rpc.commerceCommand` the test
  requires one summary per invocation and `statsctl`'s `rows` equal to
  their sum (`null` for the Worker request, which has no SQLite storage of
  its own), and it prints the rows `statsctl` reported for every operation.
  `store.alarm` is not compared: when an RPC arrives while the alarm awaits
  a provider call, local workerd puts the alarm's summary on that RPC's
  event, and the collector leaves it out (see `architecture.md`), so the
  alarm can be counted with no row account.
  It also requires the confirmation email in the mailbox and no undeclared
  outbound request. It takes about 40 s, mostly waiting: local workerd
  delivered one Durable Object RPC's tail event about 20 s late when it
  overlapped the alarm, and the collector flushes sampled counts about 20 s
  after its last event.

- **Profile producers.** `run` and `dev` also take `--producer-worker DIR`
  with an optional `--service NAME`. `DIR` is any output directory the `cf`
  toolchain writes (`worker.config.json`, `bundle/`, optional `assets/`).
  The stack refuses a name that is an existing observed service, a binding
  type other than text, SQLite Durable Object, assets, and R2, and a cron
  trigger. It hosts the Worker in the same Miniflare on its own loopback port,
  tails it into a collector copy that labels events with `--service` and admits
  that name through `OBSERVE_LOCAL_SERVICES`, and leaves production
  `OBSERVED_SERVICES` alone. `cloudflare/test/fixtures/profile/` is a checked-in
  example: a tiny Worker with a SQLite Durable Object, an R2 bucket, and one
  operation message per invocation. Its `built/` output is committed, so
  `make profile-local PRODUCER=cloudflare/test/fixtures/profile/built` needs no
  build for the fixture. `make profile-test` drives 4 inserts of 5 rows, 2
  scans of 3 rows, one R2 read/write, and 2 roots, then requires the profile to
  report exactly 4 and 2 object invocations, 20 rows written, 6 rows read, and
  the R2 Class A/B counts. Rebuild the fixture with
  `node_modules/.bin/vite build --config test/fixtures/profile/vite.config.ts`
  from `cloudflare/` and copy `worker.config.json` and `bundle/index.js` into
  `built/`. The fixture's own `.oxlintrc.json` ignores `built/**`, so the
  generated bundle is not linted.

The stack loads the `stats` bundle behind an entry module that adds a
`runAlarm()` RPC to each Durable Object, because Miniflare has no alarm
trigger and RPC reserves `alarm()`. An identical collection rewrites only
live-measured points: probe latencies and the store's own size.

Limits: fixtures cannot show that Cloudflare still accepts the fixed queries or
returns the recorded columns; run `node cloudflare/scripts/check-analytics-sql.mjs`
after changing `src/projects/queries.ts`. `make test` and `make check` include
`make integration-local` on macOS and Linux. Linux containers need permission
to create user and network namespaces. The namespace sandbox was verified
with Chromium and loopback HTTP on Linux 7.2.12 in an isolated Debian
container. Nothing here measures billable CPU.

Constraints a change to the stack must keep:

- **No test seam in `src/`.** The provider and topology live under
  `cloudflare/local/`, and nothing in `src/` imports them
  (`test/node/boundary.test.ts`). `topology.test.ts` asserts the built
  production config keeps `ENVIRONMENT` `production` and carries no
  `TEST_NOW_MS`.
- **Test identity.** `ENVIRONMENT=test`, a random per-session `GATEWAY_SECRET`,
  and a local gateway (`cloudflare/local/gateway.ts`) on `127.0.0.1` that adds
  the gateway headers like the production gateway. The stack's `origin` is the
  gateway; `statsctl` reads a loopback origin as the orange target and sends no
  credential.
- **Clock.** A scenario pins `TEST_NOW_MS` for the `Installation` clock, but the
  collector's `now` is the scheduled time and its window is the trailing 90
  minutes, so generated rows anchor to the scheduled time. A scenario that
  advances time restarts the stack on the same persistence directory with a later
  `TEST_NOW_MS`, which also proves restart. `dev` leaves the clock real and fires
  `scheduled` every five minutes itself, because local development does not run
  Cron Triggers.
- **Miniflare quirks.** `scheduled()` resolves `{ outcome: "exception" }` instead
  of rejecting. `ASSETS` is served only with `has_user_worker` routing, not
  `run_worker_first`. `ANALYTICS_SQL` is an RPC method, so it must be a
  `WorkerEntrypoint` service binding. Local tail events carry no script name, so
  the observe harness wraps the collector per producer. With the clock pinned in
  the past the retention alarm fires repeatedly, so wait for the invocations a
  test caused, never for quiet.
- **Build ownership.** Make, package scripts, selected tests and local commands
  use `scripts/ensure-build.ts`. It serializes writers per output, builds in a
  snapshot and publishes complete generations. Independent outputs may build
  concurrently. Consumers receive matching generation paths. Use the shared
  entrypoints instead of invoking raw Vite against the conventional output paths.
- **Parallel browser specs.** `playwright.config.ts` is `fullyParallel`, so a
  spec that binds a fixed port or shares one stack sets
  `test.describe.configure({ mode: "serial" })` and owns its port.
- **`dev` Local Explorer.** The persistent stack enables Miniflare's Local
  Explorer, which reads local state without Access, on loopback only. Tests do
  not.

Not covered, by design: `cf dev` and the Cloudflare Vite plugin as the harness
(their support for the prebuilt output format is unverified here), an
instrumented D1 or R2 workload Worker (add one with the first such producer),
the Node target's collector (it has none), the observation store's clock and
count-buffer timing in the integrated stack (core tests own them), and Cron
Triggers in tests.

## Ingest conformance

`fixtures/v2/` holds the cross-language corpus for the binary ingest format.
`scripts/fixture-sources.mjs` deterministically writes the semantic sources
(`sources/*.json`, the stored sample shape) and `manifest.json` with each
sample's expected outcome and the size budgets. `agent/tests/conformance.rs`
encodes every source with the agent's encoder and requires the bytes to equal
`frames/<name>.stb2` and `.absolute.stb2`, the hand-audited segments in
`annotated.json` to equal their golden frame, and every golden
acknowledgment in `acks.json` (written by the Worker's encoder) to decode to
its stated values, with the malformed acknowledgments rejected. The Node suite
`test/ingest/` decodes every golden frame and compares the normalized samples
with the sources, checks that delta and absolute encodings store the same
content, rejects every frame in `malformed.json` with its code and every
strict prefix of every golden frame, runs 20,000 seeded byte mutations, and
checks that the frame encoder (`src/ingest/encode.ts`, used by the
workerd tests for ad hoc batches) reproduces the agent's golden bytes. The
workerd suite posts every golden and malformed frame through the public route.
After a deliberate format or corpus change, `make fixtures-write` regenerates
everything; review the binary diff against `annotated.json`.

## Node target tests

`pnpm --dir cloudflare run test:scripts` builds the Node bundle and stages only
`main.mjs` and a minimal dashboard index in the deployment image's layout. The
child can read only the staged files and its data directory, so workspace
dependencies cannot hide missing runtime packages. It checks health, authenticated
asset and data access, and graceful shutdown. The suite also exercises candidate
failure and replacement rollback in the Node deploy script.

`pnpm run test:node` runs the `Installation` core under Node on `node:sqlite`:
the corpus ingest and history paths, retention, the scheduler, and the SQL
adapter. Its parity route prepares both Worker artifacts. It sends every `fixtures/v2` frame
to the built Worker in Miniflare and to the core on `node:sqlite`, and requires
identical acknowledgment bytes, history frame bytes, ETags, and host rows. Row
counts are not compared: `node:sqlite` reports table rows changed, not the rows
Cloudflare bills.

## Observability tests

`pnpm run test:observe` runs the portable core, symbolication, the tail
reducer, and the `pnpm observe` CLI (against the scenario over local HTTP)
under Node. `test/observe-e2e/sourcemap.test.ts` maps a throw site in the
built stats bundle back to the source line that throws. `pnpm run test:observe-e2e`
prepares fresh matching bundles and loads them into Miniflare with
`stats-observe` as the tail consumer of `stats` and of a small `usr-memories`
stand-in that publishes marks and one caught error, drives real ingest,
dashboard, admin, and scheduled traffic, and checks linked traces, grouped
issues, that each service lands in its own store, that polling
`/api/observe/*` stores nothing, that no secret reaches the store, that
billed rows written per invocation stay within budget, and that a crashing
or missing collector leaves stats responses unchanged. Local workerd sends
tail events with no script name, so the harness wraps the collector bundle
once per producer to supply the name production sends. `TEST_NOW_MS` pins the stats clock in the past, so
`Installation`'s retention alarm fires repeatedly there; the test waits for
the invocations it caused rather than for quiet.

`test/observe/sampling-parity.test.ts` pins the rows written per batch and the
absence of sampling fields for `stats` and `usr-memories`; it passes unchanged on
the commit before sampling. `test/observe/counts.test.ts` sums 10,000 seeded
events against the counts table, and `count-buffer.test.ts` does the same with
buffering on and a final flush. `test/observe-e2e/trace-determinism.test.ts` shows
that a Durable Object invocation reports its caller's trace id, and
`sampling.test.ts` drives a Nanoshop-shaped producer through the real tail
handler and store, moving the collector's clock forward to force the final flush.

`cloudflare/test/ui/observe.spec.ts` drives the route explorer, the Errors
card, the deployment impact panel, and the ledger's Durable Object split on
the `stats` project page, and checks that with every section open nothing on
the page scrolls on its own.
`observe-scenario.ts` builds a deterministic seven-day stats workload
through the real core store with injected faults: a canary that introduces
a parser bug, a v1.4.0 deploy that adds an ingest error, regresses the
resolved parser bug, and makes host history reads CPU-hot, and a poll
failure carried across every version. The spec and legacy preview profile answer `/api/observe/stats/*` from it through the real API handler;
`PREVIEW_PROFILE=legacy PREVIEW_OBSERVE=capture make preview` serves the legacy capture. Its WebP goldens
(`observe.spec.ts-snapshots/`) cover the route explorer, the Deployment card
with v1.4.0's impact, the Errors card, and the trace modal on desktop and
mobile; they come from the scenario, so they change only when the scenario
or the design does. Local workerd sets no
script version, so the two-Worker test proves that a polled deployment is
forwarded and stored, while version attribution is covered by the core
tests. `cloudflare/scripts/capture-project.sh stats` also
saves the legacy observe responses for that profile.

## Dashboard lifecycle and payload checks

These run under `make dashboard-test` and use deferred routes and Playwright's
clock, never sleeps:

- `cloudflare/test/ui/lifecycle.spec.ts` covers subject changes, aborts, polling
  boundaries, refresh errors, deferred project sections, and the projects ledger
  window.
- `cloudflare/test/ui/charts.spec.ts` covers chart mount, update, and teardown.
- `cloudflare/test/ui/observe-lifecycle.spec.ts` covers keyed observability
  results.
- `dashboard.spec.ts` and `observe.spec.ts` check that chart code and the
  project observability views load only when they first render.

`cloudflare/test/client-cache.test.ts` (`node --experimental-strip-types --test`)
covers the conditional history cache with a stubbed `fetch`.

The payload measurements are `node cloudflare/scripts/bench-bundle.mjs --compare
.work/frontend-baseline.json` (gzip per route against a saved baseline) and
`node cloudflare/scripts/bench-ui.mjs --runs 3 --json --out PATH` (browser route
requests and timings). The current benchmark records the Errors and Requests sections separately.
Each cold and warm summary includes `failedRequestsByRun`, with the path and status of requests
that failed or returned at least 400. Status 0 means the request failed, had no response, or its
response body could not be read. Check
these entries against the fixture before comparing timings. A network-idle timeout fails the run.
The bundle comparison flags initial JavaScript growth over 5% in raw or gzip bytes for review. Attribute any flagged
growth to a user benefit; isolation checks remain separate gates. `docs/frontend-efficiency.md`
records the earlier campaign's method and results, including its historical thresholds.

For the large-fleet sort alone, run `PREVIEW_SCALE=large node
cloudflare/scripts/bench-ui.mjs --fleet-sort-only --out .work/tmp/fleet-sort.json`.
It serves history responses directly, applies the configured network emulation,
records the first sorted page separately from later pagination, and checks that
all hosts appear in global order. Run baseline and candidate alternately at
least five times, with `perf-gate-ready` before and `perf-gate-ready -1` after
each run; discard runs that overlap load.

## Run the legacy OpenOrange canary pair

Build the OpenOrange dependencies and Worker bundles, then run the canary test:

```sh
pnpm install --frozen-lockfile --offline
pnpm --dir cloudflare install --frozen-lockfile --offline
make orange-ready worker-bundle observe-bundle
TMPDIR="$PWD/.work/tmp" node --experimental-strip-types --test --test-concurrency=1 deploy/orange/canary.test.mts
```

The test starts isolated Linux containers and judges evidence with `statsctl verify release`. It checks a passing pair, a modified response, missing self-observation, state-copy recovery, and decision replay. Two additional proxies return valid nonempty history with a missing point or a corrupted value. Both must reject. CPU is a cgroup window delta. Memory is the sampled peak, and process and Worker identities detect observed restarts. The reference model has a hand-computed test in `deploy/orange/canary/history.test.mts`.

For the owned runtime change, run `TMPDIR="$PWD/.work/tmp" node --experimental-strip-types --test --test-concurrency=1 deploy/orange/runtime-canary.test.mts` with the pinned Node and pnpm on PATH. The test verifies the owned tarball digest, installs a separate closure, compares its lockfile, runs the same workload on both closures, and judges and replays the evidence. The upstream baseline lacks Worker incarnation metrics, so the gate holds its result as inconclusive. It also starts an external Engine from the candidate closure to check metrics for both Workers. Temporary closures and evidence are removed after the test. The recorded run is in [the runtime canary results](../bench/results/2026-11-20-runtime-canary/README.md).

## Screenshot goldens

`cloudflare/test/ui/replay.spec.ts` serves the captures in
`cloudflare/test/ui/captures/` with the clock frozen at the capture time. It
compares the host summary and charts on each captured host page, the cost
ledger and charts on the `stuff` project page at 1h, its charts at 6h, and its
Deployment card at the 1h and 6h ranges. The ledger reads `from`/`to` windows, which the replay and
legacy preview answer by slicing the shortest captured range that covers the
window. Baselines live beside the spec as WebP files, and `make
dashboard-test` rejects tracked PNGs. The replay
zeroes the card scroll offset, because Playwright's scroll-into-view would
otherwise leave a card shorter than the viewport partly off-screen and
unpainted.

`make preview` replays the checked-in native production capture with its clock
frozen at capture time. Application windows are 1h, 6h, and 24h; uncaptured
windows and host histories return 404. The capture contains all registered hosts
and representative history for lisa. Set `PREVIEW_PROFILE=legacy` to use the
older Cloudflare and synthetic scenario fixtures.
`cloudflare/scripts/capture-production.mjs` performs serial read-only production
requests into private `.work/tmp/preview-production` scratch; review and sanitize
that data before updating the checked-in fixture.

Recapture legacy fixture data with `cloudflare/scripts/capture-host.sh` or
`cloudflare/scripts/capture-project.sh` against the deployed service. The
`stuff` deployment files (`deployments.json` and `comparison-1h|6h|24h.json`)
are hand-built, not captured, and both the replay and legacy preview serve them.
`capture-project.sh` replaces the project's capture directory only after the
complete capture and JSON validation. Ordinary generation failures leave the
previous capture intact; a failed final rename restores it or retains the
backup if restoration fails. Restore those four files from git after a
successful `stuff` capture and set `sync.lastAttemptAtMs`
and `sync.lastSuccessAtMs` in `deployments.json` a minute before the new
`capturedAtMs`; otherwise the card shows the stale-history banner. Capture every
range the replay serves: `capture-project.sh stuff 1h 6h 24h 7d 30d`.

A one-device-pixel raster shift can fail a golden even when the content and
layout are unchanged. Playwright pads a size mismatch before counting pixels
but still reports the mismatch. Inspect the difference with odiff before
refreshing a baseline:

```sh
pnpm dlx odiff-bin@latest expected.webp actual.webp --antialiasing --parsable-stdout
```

odiff prints the diff percentage. Add `--fail-on-layout` to make differing
dimensions a separate failure. The 2026-11-02 replay failures were this case:
a one-pixel shift gave 0.57% on the host summary and 1.14% on the charts with
antialiasing ignored. The goldens were refreshed only after that check.

After a deliberate UI change, update the affected goldens:

```sh
cd cloudflare
pnpm exec playwright test test/ui/replay.spec.ts --update-snapshots
```

Inspect the new images before committing. Do not refresh a golden just to make
the suite pass.

Helium as the Playwright browser can reload a page once, about 1.5 seconds after
it opens, and lose a click made before that. The reload comes from Helium's
built-in uBlock Origin, which reloads tabs that loaded before its filters did.
It happens mostly in the first test of a worker. A failure that leaves the page
on its starting route is this case, not a dashboard defect.

## Playwright compared with odiff

odiff is faster on large images, slower on small ones, and neither comparator
is the suite's bottleneck.

Measured on 2026-11-02 on an Apple M5 Max with macOS 27.0.1, Node 26.12.1, and
Playwright 1.64.1. Each side ran 11 times, alternating, with the first run
discarded. Values are medians with the observed range.

| Comparison | Playwright | odiff |
| --- | ---: | ---: |
| Desktop chart, identical, 1240×2360 | 62 ms (58 to 66) | 24 ms (23 to 25) |
| Mobile chart, identical, 350×3203 | 22 ms (20 to 25) | 14 ms (11 to 18) |
| Desktop host summary, identical, 1240×174 | 5.5 ms (4.9 to 6.7) | 9.1 ms (8.0 to 10.3) |
| Desktop chart, one-pixel mismatch | 225 ms (193 to 347) | 27 ms (26 to 29) |

Playwright decodes WebP in WASM and then runs `pixelmatch` in JavaScript.
`pixelmatch` has a fast path for identical images that scans 32-bit pixels and
returns before the full per-pixel diff, so a passing suite avoids the slow
mismatch path. odiff is native and wins on large charts. Process startup alone
costs about 4.3 ms, which dominates a 5 ms host-summary comparison. Server
mode would remove that startup, but not the end-to-end conclusion.

The replay suite runs 20 host-summary and 20 chart comparisons. At these
medians, replacing the comparator saves roughly 0.4 s of CPU across the suite.
With four Playwright workers that is about 0.1 s of a 10 s run, near 1%.
Playwright has no pluggable comparator, so an odiff replacement would also
mean reimplementing snapshot storage, update, and attachment handling.

Decision: keep Playwright's comparator and use odiff to inspect failures. Add
odiff to the suite only if the goal becomes tolerating one-pixel layout drift
on every run, not for speed.

Measurement caveat: an unrelated benchmark was running on the host, with a
load average between 3.7 and 10.5 on 18 cores. The sides were interleaved, so
read the absolute times as inflated and the ratios as indicative.

The development-loop and Cloudflare producer tests use Miniflare.

`make orange-test` runs the native OpenOrange regression suite against generated descriptors. Runtime artifact qualification (paired exact-bytes canary, promotion profile) runs through `deploy/orange/qualification/promotion.mts` on native Linux; see [deployments](deployments.md). Frontend-only checks remain independent. The local runtime exercises concurrent ingest, restart persistence, cross-worker observation, backup and platform diagnostics. It does not prove production actor idle eviction and wake, alarm delivery, rolling release replacement, or draining in-flight work during shutdown.

A logical-restore target omits the `APPLICATION_EVENTS_RELEASE` binding until
import completes. Self-observation would otherwise populate the empty target
while the restore client checks status. Source export still includes its
observations, and the native test verifies restored state and duplicate ingest.

The stacked-I/O fixture in `agent/tests/fixtures/stacked-io.stat` records one
4 MiB direct write through a device-mapper linear target backed by a loop
device on Linux 7.2.12. Both devices reported 4 MiB and four writes in the
same cgroup. The agent's topology test counts the backing device once and
also exercises multiple backing devices and unlisted intermediate layers.
