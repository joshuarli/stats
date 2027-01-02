# Stats

A Linux/macOS host agent in Rust, and a receiver, dashboard and CLI in XSH. `packages/xsh-server` runs the receiver
(`xsh-receiver`), the observation store (`xsh-observe`) and the dashboard (`xsh-dashboard`) in one process in the
Threadripper guest. Write no Bash, Make or TypeScript: repository programs are XSH. The exceptions are the OpenRC units,
the linker wrapper in `agent/scripts/build-static.xsh` and the browser script `packages/xsh-dashboard/assets/app.js`.

## Commands

```sh
xsh tasks.xsh                          # list every target
xsh tasks.xsh -- fixtures              # cross-language corpus, size budgets, byte/row accounting
xsh tasks.xsh -- fixtures-write        # regenerate only after a deliberate protocol change
xsh tasks.xsh -- agent-test            # Rust unit tests and fixture parity
xsh tasks.xsh -- agent-build           # static Linux binaries and ELF checks
xsh tasks.xsh -- packages-test         # every XSH package suite
xsh tasks.xsh -- test                  # fixtures, agent, packages, deploy and tools
xsh tasks.xsh -- lint                  # type-check every XSH file, reject tracked PNGs
xsh tasks.xsh -- check                 # lint, test and the static agent build
xsh tasks.xsh -- local-stack --state .work/tmp/local-stats   # loopback Stats with one reporting host
xsh tasks.xsh -- stats-deploy          # deploy the receiver; needs the owner's go-ahead
xsht test packages/xsh-server          # one suite
packages/xsh-statsctl/statsctl.xsh help workflow
packages/xsh-statsctl/statsctl.xsh service inspect --service stats --json
packages/xsh-statsctl/statsctl.xsh services usage --window 1h   # services by host, hottest first
packages/xsh-statsctl/statsctl.xsh verify --service NAME --deployment DEPLOYMENT_ID --policy POLICY.json --json
```

See [testing](docs/testing.md) for the suites and the local stack, and [operations](docs/operations.md) for deployment
and CLI recipes. Scratch and `TMPDIR` belong under `.work/tmp`. Which suite covers each subsystem:
[testing](docs/testing.md#where-each-subsystem-is-tested).

## Invariants

- Ingest is STB2/STA2 without negotiation; `fixtures/v2/` is the cross-language oracle and malformed frames are rejected whole.
- Keep u64 and fixed-point values exact; frame-local deltas and same-boot `monoMs` define rates.
- Duplicate identity compares canonical stored JSON; absent data and counter regressions remain gaps.
- Tokens never enter argv, logs, telemetry responses or assets; storage keeps SHA-256 verifiers.
- Authenticate every non-ingest, non-health data or asset route before access; there is no login allowlist.
- CLI definitions declare mutation access.
- Dashboard goldens are rendered HTML; `xsh tasks.xsh -- lint` rejects tracked PNGs.
- Default builds need no root or runtime and never load BPF; release probes use only the shipped capabilities and omit failed sources.
- Linux binaries link no dynamic libraries; macOS links only system libraries and frameworks.

## Docs

Roadmap: [docs/roadmap.md](docs/roadmap.md) holds all current and future work; its Status is the resume point.

| Topic | Doc |
| --- | --- |
| Agent installation, configuration and dashboard use | [README](README.md) |
| Lisa recovery history | [Recovery](docs/lisa-operational-recovery.md) |
| Host wire format, validation and rate semantics | [Protocol](docs/protocol.md) |
| Binary ingest and history rationale, measurements and limits | [Ingest](docs/binary-ingest.md), [history](docs/binary-history.md) |
| Components, routes, auth, storage, rollups and frontend constraints | [Architecture](docs/architecture.md) |
| Builds, deployments and CLI contract | [Operations](docs/operations.md) |
| Toolchain pins and dependency decisions | [Dependencies](docs/dependencies.md) |
| Service/application integration and producers | [Contract](docs/integration.md), [Rust](packages/stats-producer/README.md), [XSH](packages/xsh-producer/README.md) |
| Tests | [Testing](docs/testing.md) |
| Local development and build ownership | [Development](docs/development.md) |
| Benchmarks | [Benchmarks](bench/README.md) |
| Optional block latency | [README: agent config](README.md) |
| Observability design | [Observe](docs/observe.md) |
| Open tickets and design RFCs | [work/tickets](work/tickets) |
