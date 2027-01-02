# Develop stats locally

## Bootstrap the checkout

Use Node from `.node-version` and pnpm from `package.json`. Run these commands
from the repository root:

```sh
xsh tasks.xsh -- work-ready
xsh tasks.xsh -- node-ready
pnpm install --frozen-lockfile
pnpm --dir cloudflare exec playwright install chromium
xsh tasks.xsh -- fixtures
```

Dependency and browser downloads happen during bootstrap. Fixtures are committed.
`xsh tasks.xsh -- fixtures` validates them. Regenerate them only for a deliberate protocol change.

## Select tests

Use the shared runner from the repository root:

```sh
node cloudflare/scripts/run-tests.mjs --list --json
node cloudflare/scripts/run-tests.mjs --file test/ingest/conformance.test.ts
node cloudflare/scripts/run-tests.mjs --file test/ingest --name 'Rust-encoded'
node cloudflare/scripts/run-tests.mjs --suite browser --file test/ui/node.spec.ts
```

Files are relative to `cloudflare/`. `--file` accepts a file, directory, or quoted
glob. Repeat it to select several paths. `--name` passes the underlying runner's
name filter. Unmatched file selectors fail. Node name filters with no matching
test also fail. `--jobs 1..8` bounds runner concurrency and defaults to two.

Pure ingest tests need no build output. Artifact tests obtain
fresh outputs automatically. Browser specs own only the servers they use and
never reuse a server from another invocation. Browser state and results have
unique directories under `.work/tmp/`. WebP goldens remain beside their specs.

To run external service checks, prepare Tansu and Niceforge, then set
`TANSU_DIR` and `NICEFORGE_DIR` and select `--suite services-external`.
That route does not count as default coverage.

## Build the agent

Run `xsh tasks.xsh -- clean` to remove this checkout’s Cargo agent output and release builds (`./agent/target`, `./agent/dist` and `./dist`). It refuses symlinked output paths and leaves local state and `.work` intact.

Run `xsh tasks.xsh -- agent-build` for both static Linux targets, or `xsh tasks.xsh -- agent-build-macos`
on a Mac. The cross-build requirements and release artifacts are in
[operations](operations.md#release-build).

For a native source build, run
`cargo build --release --manifest-path agent/Cargo.toml`. Default builds omit
the Linux block probe. To include it, build `agent/scripts/build-probe.xsh` with
a BPF-capable clang selected by `LLVM_CLANG`, then build the agent with
`STATS_BLOCK_PROBE=/path/to/block_latency.bpf.o cargo build --features block-latency`.
Run the latter command from `agent/`. The embedded probe assumes the standard
`block_rq_issue` and `block_rq_complete` layout, with `dev_t` at offset 8 and
`sector_t` at offset 16. It does not parse tracepoint format files.

## Prepare builds

`pnpm --dir cloudflare build` prepares the `assets` and `node` targets that a release
ships. Build preparation hashes source dependencies, dirty and imported untracked files,
public assets, configuration, lockfiles, installed resolution, Node, platform, mode, build
helpers and allowed build environment values. Valid unchanged outputs report a cache hit.

Builders use separate snapshots and one SQLite ownership lock per output.
Only successful complete generations become current. Tests receive fixed
generation paths. SQLite releases ownership when a builder dies. Old generations remain
in scratch because a running consumer may still use them.
