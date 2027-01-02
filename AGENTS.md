# Stats

A Linux/macOS host agent and Solid telemetry dashboard. Production runs on the
Node backend (`cloudflare/src/node/`) in the Threadripper guest. Node is the only
receiver platform; `cloudflare/` keeps its old directory name.

## Commands

```sh
xsh tasks.xsh -- fixtures          # cross-language corpus and size budgets
xsh tasks.xsh -- fixtures-write    # re-encode frames after a deliberate edit of fixtures/v2/sources
xsh tasks.xsh -- agent-test        # Rust unit tests and fixture parity
xsh tasks.xsh -- agent-build       # static Linux binaries and ELF checks
xsh tasks.xsh -- cloudflare-test   # typecheck and the receiver, CLI and unit suites
xsh tasks.xsh -- dashboard-test    # production build and Playwright
xsh tasks.xsh -- lint              # type-aware Oxlint
xsh tasks.xsh -- check             # release gate; offline sandbox requires macOS or Linux namespaces
xsh tasks.xsh -- stats-deploy      # deploy stats; observation receiver must already be compatible
pnpm --dir cloudflare -s statsctl help workflow
pnpm --dir cloudflare -s statsctl service inspect --service stats --json
pnpm --dir cloudflare -s statsctl services usage --window 1h   # services by host, hottest first
pnpm --dir cloudflare -s statsctl verify --service NAME --deployment DEPLOYMENT_ID --policy POLICY.json --json
```

See [testing](docs/testing.md) for e2e, local-stack and producer checks, and
[operations](docs/operations.md) for deployment and CLI recipes. `xsh tasks.xsh -- node-ready`
enforces Node/pnpm pins. Scratch and `TMPDIR` belong under `.work/tmp`.
Which suite covers each subsystem: [testing](docs/testing.md#where-each-subsystem-is-tested).

## Invariants

- Ingest is STB2/STA2 without negotiation; `fixtures/v2/` is the cross-language oracle and malformed frames are rejected whole.
- Keep u64 and fixed-point values exact; frame-local deltas and same-boot `monoMs` define rates.
- Duplicate identity compares canonical stored JSON; absent data and counter regressions remain gaps.
- Tokens never enter argv, logs, telemetry responses or assets; storage keeps SHA-256 verifiers.
- Authenticate every non-ingest, non-health data or asset route before access; there is no login allowlist.
- CLI definitions declare mutation access.
- Dashboard goldens are WebP. `xsh tasks.xsh -- dashboard-test` rejects tracked PNGs.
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
| Builds, deployments, CLI contract and cost reports | [Operations](docs/operations.md) |
| Toolchain pins and dependency decisions | [Dependencies](docs/dependencies.md) |
| Service/application integration and producers | [Contract](docs/integration.md), [TypeScript](packages/producer/README.md), [Rust](packages/stats-producer/README.md), [XSH](packages/xsh-producer/README.md) |
| Tests and screenshot verification | [Testing](docs/testing.md) |
| Local development and build ownership | [Development](docs/development.md) |
| Benchmarks | [Benchmarks](bench/README.md) |
| Optional block latency | [README: agent config](README.md) |
| Observability design | [Observe](docs/observe.md) |
| Open tickets and design RFCs | [work/tickets](work/tickets) |
