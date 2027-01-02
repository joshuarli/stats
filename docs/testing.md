# Testing

Run the narrowest target while iterating, `xsh tasks.xsh -- test` for every
local suite, and `xsh tasks.xsh -- check` before release. Every task runs as
`xsh tasks.xsh -- TARGET`; `xsh tasks.xsh` prints the target list.

| Command | Covers |
| --- | --- |
| `xsh tasks.xsh -- test` | Fixtures, agent tests, and the `packages`, `deploy` and `tools/tests` suites |
| `xsh tasks.xsh -- fixtures` | Ingest corpus manifest, size budgets and cross-file constants |
| `xsh tasks.xsh -- fixtures-write` | Re-encode golden frames and revalidate fixtures |
| `xsh tasks.xsh -- agent-test` | `cargo test --all-targets` in `agent/` |
| `xsh tasks.xsh -- agent-build` | Static Linux agent binaries (`--agent-arch ARCH`) |
| `xsh tasks.xsh -- agent-build-macos` | The macOS release agent |
| `xsh tasks.xsh -- packages-test` | Every package suite: `xsh-receiver`, `xsh-observe`, `xsh-server`, `xsh-dashboard`, `xsh-producer`, `xsh-statsctl`, `xsh-wire` |
| `xsh tasks.xsh -- deploy-test` | `xsht test deploy`: deploy scripts and the observer |
| `xsh tasks.xsh -- tools-test` | `xsht test tools/tests`: repository tools, the local stack, the outside watch, and both producers against a real receiver |
| `xsh tasks.xsh -- lint` | `xsht check .` and rejection of tracked PNG files |
| `xsh tasks.xsh -- check` | lint, test and the static agent build |
| `xsh tasks.xsh -- local-stack --state DIR` | A loopback Stats server with one reporting host, for manual and end-to-end checks |
| `xsh tasks.xsh -- smoke-deployed` | Read-only check against the deployed origin |
| `xsh tasks.xsh -- deploy-host --key KEY` | Agent tests, static build and iac deploy for one host in `deploy/hosts.json` |

Package suites run with `xsht`:

```sh
xsht test packages/xsh-receiver
xsht test packages/xsh-observe
xsht test packages/xsh-server
xsht test packages/xsh-dashboard
(cd packages/xsh-statsctl && xsht test tests)
(cd packages/xsh-wire && xsht test tests)
(cd packages/xsh-producer && xsht test tests)
(cd packages/stats-producer && cargo test --locked)
xsht test deploy/observer/tests
xsht test deploy/tests
xsht test tools/tests
```

CI runs `xsh tasks.xsh -- test` on Linux (`.github/workflows/ci.yml`).
`xsh tasks.xsh -- agent-test` on macOS does not compile the Linux-only readers.
Run it on Linux before changing them.

## Where each subsystem is tested

`xsh tasks.xsh -- test` runs the local suites. The macOS awareness workflow runs the contention examples described below.

| Subsystem | Tests |
| --- | --- |
| Agent CLI, config and exit behavior | `agent/tests/`, `agent/src/config.rs`, `tools/tests/agent_test.xsh`; installer: `deploy/tests/install_test.xsh`, `deploy/tests/add_host_test.xsh` |
| XSH pilot agent and its codecs | `packages/xsh-wire/tests/` (`ack_test.xsh`, `batch_test.xsh`, `config_test.xsh`, `delivery_test.xsh`, `parse_test.xsh`, `power_test.xsh`, `services_test.xsh`), `tools/tests/agent_test.xsh` on Linux against a real receiver |
| statsctl flags, exit codes and outputs | `packages/xsh-statsctl/tests/` (`backup_test.xsh`, `check_hosts_test.xsh`, `golden_commands_test.xsh`, `help_test.xsh`, `native_command_test.xsh`, `native_series_test.xsh`, `receipt_test.xsh`, `retired_test.xsh`, `service_check_test.xsh`, `services_test.xsh`, `services_usage_test.xsh`) |
| Producer APIs (Rust and XSH) | `packages/stats-producer/tests/producer.rs` (`cargo test` in the workspace root), `packages/xsh-producer/tests/stats_producer_test.xsh`, `tools/tests/producer_test.xsh` |
| STB2/STA2 wire, record groups and ingest corpus | `fixtures/v2/`, `agent/tests/conformance.rs`, `packages/xsh-receiver/wire_test.xsh`, `conformance_test.xsh`, `group_mask_test.xsh`, `system_record_test.xsh`, `disk_record_test.xsh`, `memory_record_test.xsh`, `net_record_test.xsh`, `psi_record_test.xsh`, `filesystem_record_test.xsh`, `service_record_test.xsh`, `energy_record_test.xsh`, `block_record_test.xsh`, `load_record_test.xsh`, `*_metrics_test.xsh` |
| Storage, limits, deltas and rollups | `packages/xsh-receiver/storage_test.xsh`, `limits_test.xsh`, `collection_test.xsh`, `meter_test.xsh`, `gauge_json_test.xsh`, `volume_totals_test.xsh`, `hour_test.xsh`, `energy_rollup_test.xsh`, `*_rollup_test.xsh`, `rolled_summary_test.xsh` |
| History frames and decoding | `packages/xsh-receiver/history_frame_test.xsh`, `history_order_test.xsh`, `history_series_test.xsh`, `history_volume_test.xsh`, `history_window_test.xsh`, `block_history_test.xsh`, `disk_history_test.xsh`, `packages/xsh-dashboard/tests/history_decode_test.xsh` |
| Ingest, auth, health, admin, services and observation endpoints | `packages/xsh-receiver/routes_behavior_test.xsh`, `routes_fixture_test.xsh`, `comparison_application_test.xsh`, `release_upgrade_test.xsh` (against a database and responses recorded from release `4ec18abadc83` in `fixtures/release-4ec18abadc83/`), `packages/xsh-server/tests/` (`server_test.xsh`, `services_test.xsh`, `storage_test.xsh`, `config_test.xsh`), `packages/xsh-observe/routes_test.xsh`, `routes_edge_test.xsh` |
| Collection profiles and mixed cadences | `fixtures/collection/settings.json` (read by the agent and the receiver tests), `packages/xsh-receiver/collection_test.xsh`, `packages/xsh-statsctl/tests/check_hosts_test.xsh` |
| Health probes and retention jobs | `packages/xsh-receiver/probes_jobs_test.xsh`, `packages/xsh-server/tests/schedule_test.xsh`, `packages/xsh-observe/retention_test.xsh` |
| Runtime metrics, health and server assets | `packages/xsh-receiver/metrics_runtime_test.xsh`, `packages/xsh-server/tests/assets_test.xsh`, `packages/xsh-server/tests/measure.xsh` |
| Observation store, grouping, frames, incident and workloads | `packages/xsh-observe/` (`codec_test.xsh`, `frames_test.xsh`, `grouping_test.xsh`, `http_test.xsh`, `incident_test.xsh`, `migration_test.xsh`, `retention_test.xsh`, `rollups_test.xsh`, `routes_test.xsh`, `routes_edge_test.xsh`, `scale_test.xsh`, `store_test.xsh`, `telemetry_test.xsh`, `workloads_test.xsh`) |
| Dashboard rendering, formatting and goldens | `packages/xsh-dashboard/tests/` (`render_test.xsh`, `golden_test.xsh`, `escape_test.xsh`, `format_test.xsh`, `history_decode_test.xsh`) |
| Deploy scripts, signals, rollback and smoke | `deploy/tests/` (`signals_test.xsh`, `native_test.xsh`, `production_test.xsh`, `rollback_test.xsh`, `host_deploy_test.xsh`, `restore_registrations_test.xsh`, `smoke_test.xsh`) |
| Observer replay, checks, outbox and evidence | `deploy/observer/tests/` (`cycle_test.xsh`, `cycle_delivery_test.xsh`, `outbox_test.xsh`, `outbox_delivery_test.xsh`, `outbox_transition_test.xsh`, `runner_check_test.xsh`, `runner_health_test.xsh`, `runner_queue_test.xsh`, `hosts_check_test.xsh`, `hosts_pair_test.xsh`, `http_check_test.xsh`, `tcp_check_test.xsh`, `incident_test.xsh`, `targets_test.xsh`, `health_test.xsh`, `content_test.xsh`, `evidence_test.xsh`, `scan_test.xsh`, `scan_oracle_test.xsh`, `run_scan_test.xsh`) |
| Tools, tasks, fixtures and outside watch | `tools/tests/` (`tasks_test.xsh`, `step_test.xsh`, `supervise_test.xsh`, `project_test.xsh`, `fixtures_test.xsh`, `agent_build_test.xsh`, `outside_watch_test.xsh`, `local.xsh`) |
| Config, migration and persisted state | `packages/xsh-receiver/routes_fixture_test.xsh`, `release_upgrade_test.xsh`, `packages/xsh-server/tests/storage_test.xsh`, `packages/xsh-observe/migration_test.xsh` |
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
`fixtures/v2/sources/*.json` holds the semantic batches in the stored sample shape, and
`manifest.json` holds each sample's expected outcome and the size budgets.
`tools/fixtures.xsh` checks the manifest, the budgets and the constants that
`packages/xsh-receiver`, `packages/xsh-server` and `agent/` must share, and
`xsh tasks.xsh -- fixtures` runs it. `agent/tests/conformance.rs` encodes every
source with the agent's encoder and requires the bytes to equal
`fixtures/v2/frames/<name>.stb2` and `.absolute.stb2`, the hand-audited segments in
`annotated.json` to equal their golden frame, and every golden acknowledgment
in `acks.json` to decode to its stated values, with the malformed
acknowledgments rejected. `packages/xsh-receiver/conformance_test.xsh` decodes
every golden frame and compares the normalized samples with the sources, checks
that delta and absolute encodings store the same content, and rejects the
malformed corpus with its codes. After a deliberate format or corpus change,
edit the sources and run `xsh tasks.xsh -- fixtures-write` to re-encode the
frames; review the binary diff against `annotated.json`. The capture test
rejects strict prefixes and runs seeded byte mutations.

## Local stack tests

`xsh tasks.xsh -- local-stack --state DIR` starts a loopback server with one
host and one fake health endpoint (`tools/local_stack.xsh`). `tools/tests/local.xsh`
starts and stops that stack for tests. `tools/tests/agent_test.xsh` runs the
Rust and XSH agents and `deploy/deployed-smoke.xsh` against it on Linux;
`tools/tests/producer_test.xsh` sends events from both producers to a real
receiver; `tools/tests/step_test.xsh`, `supervise_test.xsh`, `project_test.xsh`
and `tasks_test.xsh` cover the task runner and its helper scripts.

## Server tests

`xsht test packages/xsh-server` starts the server as a child process on
loopback and covers config parsing, the worker pool, shutdown, storage,
scheduling, service probes, assets and compression (`server_test.xsh`,
`config_test.xsh`, `storage_test.xsh`, `schedule_test.xsh`, `services_test.xsh`,
`assets_test.xsh`). `xsh packages/xsh-server/tests/measure.xsh` prints startup
time, memory and read and ingest p50/p95. The expected bodies in `fixtures/`
are the contract; do not regenerate them from this server.

## Observation store tests

`xsht test packages/xsh-observe` covers the codec and interval-frame
validation, grouping, log4/1 frames and coverage, the store, bounded retention,
rollups, summary and telemetry reads, workloads, incident judgement and route
edges. `scale_test.xsh` exercises large inputs. `migration_test.xsh` migrates a
previous-release store and reads a store fixture recorded from the Node
release; no test runs Node.

## Dashboard tests

`xsht test packages/xsh-dashboard` covers HTML escaping, formatting, history
decoding and rendering against the captured API fixtures and the golden HTML in
`packages/xsh-dashboard/fixtures/golden/`. `xsh packages/xsh-dashboard/preview.xsh DIR` writes a
browsable preview directory with frozen clocks for review. `xsh tasks.xsh --
lint` rejects tracked PNG files.
