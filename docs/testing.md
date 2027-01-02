# Testing

Run the narrowest target while iterating, `xsh tasks.xsh -- test` for every local suite, and `xsh tasks.xsh -- check` before release.

| Command | Covers |
| --- | --- |
| `xsh tasks.xsh -- test` | Fixtures, agent, receiver, CLI, end-to-end and dashboard suites |
| `xsh tasks.xsh -- fixtures` | Ingest corpus manifest, size budgets and cross-file constants |
| `xsh tasks.xsh -- agent-test` | Rust unit tests, golden-frame reproduction, annotated vectors, acknowledgment decoding, seeded prefix properties |
| `xsh tasks.xsh -- node-e2e` | `deploy/deployed-smoke.xsh` and the real agent binary against the Node server on a scratch data directory, plus its SIGTERM drain and startup checks |
| `pnpm --dir cloudflare test:scripts` | `deploy/` XSH scripts under stubbed `ssh`, `curl`, and `cf` with no network: SIGHUP, SIGINT, and SIGTERM run one cleanup and then re-raise the signal, so the script dies by it and a calling shell loop stops too; and a deploy reports success only on a receipt that arrives after the restart |
| `xsh tasks.xsh -- cloudflare-test` | Typecheck and the receiver, observation core, CLI and unit suites |
| `xsh tasks.xsh -- dashboard-test` | Dashboard build, Playwright tests (including one against the Node server), and the tracked-PNG check |
| `xsh tasks.xsh -- lint` | Type-aware Oxlint |
| `xsht test tools` | Ported tooling, fixture, build, supervisor and outside-watch checks |

`xsh tasks.xsh -- agent-test` on macOS does not compile the Linux-only readers. Run it on
Linux before changing them.

## Where each subsystem is tested

`xsh tasks.xsh -- test` runs the local suites.
Linux CI runs `xsh tasks.xsh -- test-ci` and the dashboard browser tests without screenshot
comparisons. The opt-in macOS dashboard workflow runs the same browser tests
with the macOS-rendered goldens and is required for release publication.

| Subsystem | Tests |
| --- | --- |
| Agent CLI, config and exit behavior | `agent/tests/`, `agent/src/config.rs`; installer: `cloudflare/test/scripts/installer.test.ts` |
| statsctl flags, exit codes and outputs | `cloudflare/test/cli/` |
| Producer APIs (TypeScript, Rust and XSH) | `cloudflare/test/producer/`, `packages/stats-producer/` tests, `packages/xsh-producer/tests/` (run by `cloudflare/test/producer/xsh-producer.test.ts`); fleet consumers: discover and tansu |
| STB2/STA2 wire and stored history | `fixtures/v2/`, `agent/tests/conformance.rs`, `cloudflare/test/ingest/`, `cloudflare/test/binary/` |
| Ingest, auth, health, history and observation endpoints | `cloudflare/test/api.test.ts`, `cloudflare/test/node/`, `cloudflare/test/observe/` |
| Ongoing incident, silent producers and producer coverage | `cloudflare/test/observe/incident.test.ts` (fixtures shaped like the 2026-12-19 outage), `cloudflare/test/cli/service-check.test.ts`, `cloudflare/test/cli/verify-service.test.ts`, `cloudflare/test/node-e2e/server.test.ts` (`statsctl verify` against a running server), `deploy/observer/observer.test.mts` |
| Collection profiles, host freshness and mixed cadences | `fixtures/collection/settings.json` (read by the agent and the receiver tests), `cloudflare/test/node/host-cadence.test.ts`, `cloudflare/test/cli/check-hosts.test.ts`, `cloudflare/test/scripts/provision.test.ts` |
| Guests of a host | `cloudflare/test/node/host-guests.test.ts`, `cloudflare/test/ui/lifecycle.spec.ts` |
| Host retirement, reconciliation and churn | `cloudflare/test/node/host-retirement.test.ts`, `cloudflare/test/cli/check-hosts.test.ts`, `cloudflare/test/ui/node.spec.ts` |
| Workloads by host, release, backend, operation and outcome; host use | `cloudflare/test/observe/workloads.test.ts`, `cloudflare/test/node/host-usage.test.ts`, `cloudflare/test/cli/workloads.test.ts` (a local node with four hosts and receipts shaped like those of Boxes) |
| Upgrade from an earlier release with unchanged reads | `cloudflare/test/node/release-upgrade.test.ts`, against a database and responses recorded from release `4ec18abadc83` in `fixtures/release-4ec18abadc83/` |
| Config, migration and persisted state | `cloudflare/test/migration.test.ts` |
| Dashboard behavior and assets | `cloudflare/test/ui/` |
| Performance | [Benchmarks](../bench/README.md) |

## Menu bar checks

On macOS, `cargo test --locked` in `menu-bar/` covers rates, gaps, stale and disconnected
states, warning order, click targets and signal identity, and launches the program once.
Neither CI nor `xsh tasks.xsh -- check` runs it, so run it after changing the crate or the agent's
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

`xsh tasks.xsh -- agent-test` includes the deterministic awareness tracker, checkpoint and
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
`xsh tasks.xsh -- agent-build` for the host's architecture. The same program is the VM's init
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

If the development shutdown test reports a remaining PID, compare the captured
process state, parent and start time before diagnosing a leak. A zombie or reused
PID can make an existence check misleading. The cause of the recorded Linux
shutdown failure was not established.

## Ingest conformance

`fixtures/v2/` holds the cross-language corpus for the binary ingest format.
`sources/*.json` holds the semantic batches in the stored sample shape, and
`manifest.json` holds each sample's expected outcome and the size budgets. `agent/tests/conformance.rs`
encodes every source with the agent's encoder and requires the bytes to equal
`frames/<name>.stb2` and `.absolute.stb2`, the hand-audited segments in
`annotated.json` to equal their golden frame, and every golden
acknowledgment in `acks.json` (written by the receiver's encoder) to decode to
its stated values, with the malformed acknowledgments rejected. The Node suite
`test/ingest/` decodes every golden frame and compares the normalized samples
with the sources, checks that delta and absolute encodings store the same
content, rejects every frame in `malformed.json` with its code and every
strict prefix of every golden frame, runs 20,000 seeded byte mutations, and
checks that the frame encoder (`src/ingest/encode.ts`, used by
tests for ad hoc batches) reproduces the agent's golden bytes. The unit
suite posts every golden and malformed frame through the public route.
After a deliberate format or corpus change, edit the sources and run
`xsh tasks.xsh -- fixtures-write` to re-encode the frames; review the binary diff against `annotated.json`.

## Node target tests

`pnpm --dir cloudflare run test:scripts` builds the Node bundle and stages only
`main.mjs` and a minimal dashboard index in the deployment image's layout. The
child can read only the staged files and its data directory, so workspace
dependencies cannot hide missing runtime packages. It checks health, authenticated
asset and data access, and graceful shutdown.

`pnpm run test:node` runs the `Installation` core under Node on `node:sqlite`:
the corpus ingest and history paths, retention, the scheduler, and the SQL
adapter.

## Observability tests

`cloudflare/test/observe/` runs the portable observation core under Node, and
`test/observe/counts.test.ts` sums 10,000 seeded events against the counts table.

## Dashboard lifecycle and payload checks

These run under `xsh tasks.xsh -- dashboard-test` and use deferred routes and Playwright's
clock, never sleeps:

- `cloudflare/test/ui/lifecycle.spec.ts` covers subject changes, aborts, polling
  boundaries, and refresh errors.
- `cloudflare/test/ui/charts.spec.ts` covers chart mount, update, and teardown.

`cloudflare/test/client-cache.test.ts` (`node --experimental-strip-types --test`)
covers the conditional history cache with a stubbed `fetch`.

## Screenshot goldens

`cloudflare/test/ui/replay.spec.ts` serves the captures in
`cloudflare/test/ui/captures/` with the clock frozen at the capture time. It
compares the host summary and charts on each captured host page. Baselines live beside the spec as WebP files, and `xsh tasks.xsh -- dashboard-test` rejects tracked PNGs. The replay
zeroes the card scroll offset, because Playwright's scroll-into-view would
otherwise leave a card shorter than the viewport partly off-screen and
unpainted.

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
