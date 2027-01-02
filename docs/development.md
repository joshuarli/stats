# Develop stats locally

## Bootstrap the checkout

The repository runs on XSH, with the `xsh` interpreter and the `xsht` test
runner from the installed XSH release. The Rust agent needs the toolchain in
`rust-toolchain.toml`. Run these commands from the repository root:

```sh
xsh tasks.xsh -- work-ready
xsh tasks.xsh -- fixtures
```

`xsh tasks.xsh -- work-ready` prepares the git exclude and `.work/tmp`.
Fixtures are committed. `xsh tasks.xsh -- fixtures` validates them. Regenerate
them only for a deliberate protocol change.

## Select tests

Each package and directory is its own `xsht` suite:

```sh
xsht check .                        # type-check every XSH file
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

`xsh tasks.xsh -- test` runs fixtures, the agent tests and the `packages`,
`deploy` and `tools/tests` suites. `xsh tasks.xsh -- packages-test` runs every
package suite; `deploy-test` and `tools-test` run those two directories.
`xsht test FILE_OR_DIRECTORY` runs one file or directory. See
[testing](testing.md) for the full command list and where each subsystem is
tested.

`xsh tasks.xsh -- local-stack --state DIR` serves a loopback Stats server with
one reporting host and a local health endpoint (`tools/local_stack.xsh`) for
manual checks without credentials. Stop it with SIGINT or SIGTERM.

`xsh packages/xsh-dashboard/preview.xsh DIR` renders the captured dashboard
pages into a browsable directory tree with frozen clocks.

## Build the agent

Run `xsh tasks.xsh -- clean` to remove this checkout’s Cargo agent output and
release builds (`./agent/target`, `./agent/dist` and `./dist`). It refuses
symlinked output paths and leaves local state and `.work` intact.

Run `xsh tasks.xsh -- agent-build` for both static Linux targets, or `xsh tasks.xsh -- agent-build-macos`
on a Mac. The cross-build requirements and release artifacts are in
[operations](operations.md#release-build).

For a native source build, run
`cargo build --release --manifest-path agent/Cargo.toml`. Default builds omit
the Linux block probe. To include it, build the BPF object with
`xsh agent/scripts/build-probe.xsh` and a clang selected by `LLVM_CLANG` or as
its argument (the default lookup is `.work/llvm-agent-build`), then build the
agent with `STATS_BLOCK_PROBE=/path/to/block_latency.bpf.o cargo build
--features block-latency`. Run the latter command from `agent/`. The embedded
probe assumes the standard `block_rq_issue` and `block_rq_complete` layout,
with `dev_t` at offset 8 and `sector_t` at offset 16. It does not parse
tracepoint format files.
