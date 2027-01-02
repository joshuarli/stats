# Dependencies and toolchain

Toolchain pins live in `rust-toolchain.toml`, `agent/build/Dockerfile` and
`agent/scripts/build-static.xsh`. The XSH packages run on the installed `xsh`
interpreter and are tested with `xsht`; `xsht-config.ini` files list each
suite's module path and test roots. The guest that runs the server needs `xsh`
installed (`/usr/bin/xsh`); the observer needs the host's `xsh` and `openssl`.
This repository has no JavaScript toolchain or package lockfile.

## Agent crates

The agent uses `laputa-deser` 0.10.3, `laputa-deser-json` 0.10.3 and
`laputa-deser-value` 0.10.3 (a dev-dependency) for its JSON config and
`--once` output, and `h12tiny-client-sync` 0.10.0 with its `tls` feature for
HTTPS. TLS runs on Graviola through `h12tiny-tls-system` 0.10.0. The direct
client comes from the `mycrates` registry configured in
`agent/.cargo/config.toml`. `rustc-hash` 2.1.3 provides the hash collections
of `agent/src/parse.rs`, because the fleet bans `BTreeMap` and `BTreeSet`. The
two parsers whose order is observable, `parse_diskstats` and `parse_mounts`,
sort their `Vec` by the key the map used to order, so output order is
unchanged. `libc` 0.2.191 and `rustix` 1.1.6 provide the Linux process and
filesystem calls; `aya` 0.16.0 is the optional `block-latency` feature.
The binary ingest codec (`agent/src/wire.rs`, `packages/xsh-receiver/wire.xsh`)
is written by hand against `docs/protocol.md` and adds no dependency on either
side: no serialization framework, schema compiler, WASM, or compression
library.

The normalize and TLS packages resolve through the crates.io mirror; all three
are locked at 0.10.0 in `agent/Cargo.lock`. Check the exact transitive closure
in both registries when upgrading; changing the direct dependency's registry
does not change those transitive sources.

The client bounds the request write and response-header read with the request
timeout; the agent bounds the body read to the remainder of the same deadline.
Connection setup is bounded separately by the same duration.

The Rust producer in `packages/stats-producer/` is a workspace member in the
root `Cargo.toml` and uses the same `mycrates` dependencies (`laputa-deser`,
`laputa-deser-json`, `h12tiny-client-sync`) at the versions above.
`packages/stats-producer/README.md` lists the registry entries a consumer
needs.

## Menu bar crates

`menu-bar/` is a separate crate, so the agent and its Linux builds take none of its
dependencies. It calls AppKit through `objc2`, `objc2-foundation`, `objc2-app-kit`,
`block2` and `dispatch2`, the maintained Rust bindings to Apple's frameworks. The
standard library has no equivalent, and hand-written `objc_msgSend` calls would lose the
argument types and main-thread checks. Only the AppKit classes in use are enabled. The
release binary is about 0.9 MB.

The build uses no Swift, Xcode or command line tools. `menu-bar/.cargo/config.toml` links
with the `rust-lld` in the Rust toolchain against `menu-bar/sdk/`, whose stubs name the
system libraries and list the symbols owned programs import. A symbol or library they lack
fails at link time: add it with Buildlib's
[`darwin-sdk` command](https://github.com/laputa-systems/buildlib/blob/main/docs/darwin-sdk.md),
which writes these files, and do not edit them by hand. A build started outside `menu-bar/`
does not read that configuration and uses Apple's linker.

## XSH packages

The server, receiver, observe store, dashboard, statsctl, pilot agent and XSH
producer import only modules inside this repository and the `xsh` standard
library. `xsh-server` uses SQLite through the interpreter's embedded SQLite,
so no package install or lockfile is involved. A new module import stays inside
the packages listed in `module_path` in `xsht-config.ini`.

## External tools

- `xsh` and `xsht` from the installed XSH release; `xsh tasks.xsh -- lint`
  type-checks every XSH file.
- `git`, `cargo`, `docker` and `curl` for the agent builds
  (`agent/scripts/build-static.xsh`).
- `iac` from `IAC_ROOT` or `PATH` for receiver, agent, observer and watchdog
  deployment (`deploy/native/deploy.xsh`, `deploy/deploy-host.xsh`,
  `deploy/observer/deploy.xsh`, `deploy/native/recovery-deploy.xsh`).
- `openssl` on the observer host for GitHub App signing.

## Advisory and release audit (2026-11-13)

`cargo audit --json` against the SQLite advisory database reports zero
vulnerabilities and no unmaintained, unsound, or yanked crates in two lockfiles:
the agent (`agent/Cargo.lock`, 136 packages) and the stuff workspace
(`~/repos/stuff/Cargo.lock`). Direct dependencies of the agent were checked
against crates.io on 2026-11-13 and are all at their newest releases:
`libc` 0.2.191, `deser`/`deser-json`/`deser-value` 0.10.2, `rustc-hash` 2.1.3,
`aya` 0.16.0. `h12tiny-client-sync` 0.9.0 comes from the private `mycrates`
registry and was not checked against crates.io. No release sweep of every
transitive or every stuff dependency was performed; the most-used shared
direct dependencies in stuff (`deser-value`/`deser-json` 0.10, `tempfile`
3.13, `rustc-hash` 2.1.3, `sha2` 0.11) are at their current majors. No
upgrades were made; no advisory justifies churn, and the pinned Rust nightly
is unchanged. The commands and results are reproducible with `cargo audit` in
each workspace root.
