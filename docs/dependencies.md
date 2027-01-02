# Dependencies and toolchain

Toolchain pins live in `rust-toolchain.toml`, `.node-version`, `package.json`,
`agent/scripts/build-static.sh` and `agent/build/Dockerfile`. `make node-ready`
checks Node and pnpm. Exact frontend dependencies live in `cloudflare/package.json`.
Vite builds the dashboard assets and the Node and CLI bundles.

## Agent crates

The agent uses `deser` 0.10.2 and `deser-json` for its JSON config, the
block-latency snapshot, and `--once` output (`deser-value` is now a test-only
dev-dependency), and `h12tiny-client-sync` 0.9.0 with its `tls` feature for
HTTPS, replacing
`serde`, `serde_json`, `ureq`, `rustls` with `ring`, and `rustls-native-certs`.
TLS runs on Graviola through `h12tiny-tls-system`. The direct client comes
from the `mycrates` registry configured in `agent/.cargo/config.toml`.
`rustc-hash` 2 provides the hash collections of `agent/src/parse.rs`, because
the fleet bans `BTreeMap` and `BTreeSet`. The two parsers whose order is
observable, `parse_diskstats` and `parse_mounts`, sort their `Vec` by the key
the map used to order, so output order is unchanged.
The binary ingest codec (`agent/src/wire.rs`, `cloudflare/src/ingest/`) is
written by hand against `docs/protocol.md` and adds no dependency on either
side: no serialization framework, schema compiler, WASM, or compression
library.

The normalize and TLS packages resolve through the crates.io mirror; all three
are locked at 0.9.0 in `agent/Cargo.lock`. Check the exact transitive closure in
both registries when upgrading; changing the direct dependency's registry does
not change those transitive sources.

The client bounds the request write and response-header read with the request
timeout; the agent bounds the body read to the remainder of the same deadline.
Connection setup is bounded separately by the same duration.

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

## Node server

The Node adapter uses `node:http`, `node:sqlite`, `node:zlib` and timers, with
`--experimental-strip-types` under the pinned Node. Its observation service
also imports `@jridgewell/trace-mapping` at runtime. Source runs need the
workspace dependencies installed. The Vite SSR build bundles runtime packages,
including this resolver, while leaving Node built-ins external. The packaging
regression test stages only the bundle and assets and denies workspace reads.
A new dependency needs a written reason, including build-time and bundle-size
effects.

## Build tools

The dashboard, CLI and Node server use Vite, configured by
`cloudflare/vite.assets.config.ts`, `cloudflare/vite.statsctl.config.ts` and
`cloudflare/vite.node.config.ts`.

Package scripts select `/bin/sh` explicitly. In the observed host configuration,
pnpm's default user shell resets `PATH` and runs Node 26.13.0 despite the caller
selecting 26.13.1. The explicit shell preserves the caller's toolchain and local
package binaries. A regression runs package scripts with a hostile host shell.
Remove this setting only after pnpm preserves the selected runtime with that
shell. `.node-version` pins the exact Node patch; `make node-ready` and the
build/test entrypoints enforce it. The doctor reports the pin from `.node-version`.
Stuff owns the shared pins in `fleet/policy/typescript-tools.toml` and
`fleet/policy/frontend-toolchain.toml`. Oxlint loads type-aware linting from
`tsrs-lint` in the same `tsrs` package; there is no direct `oxlint-tsgolint` dependency.

## Platform binaries in lockfiles

Lockfiles keep every optional platform package. Neither
`npm install --package-lock-only --omit=optional` nor pnpm 11's
`supportedArchitectures` removes foreign entries; both managers filter what
they install, not what they resolve. Hand-pruning the lockfile is regenerated
by the next install and breaks frozen installs elsewhere. Leave it.

## Runtime dependencies

Node and pnpm pins live in `.node-version` and `package.json`.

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

## uPlot 1.6.32 rectangle getter retention

`patches/uplot@1.6.32.patch` changes the chart instance allocation from an
object literal to `Object.create(Object.prototype)` in the ESM and CommonJS
builds. The instance keeps its ordinary prototype, fields and API. No package
or version was added.

A Chromium 158 production heap snapshot traced a destroyed chart through
`AllocationSite → Map → DescriptorArray → rect getter → uPlot scope → custom
cursor binding → project owner`. The retained getter kept one detached project
view alive: 458 DOM nodes and 22 event listeners. Allocating the instance
without the literal's allocation-site boilerplate removes that retaining path.
The unchanged 30-navigation check then reported zero added nodes/listeners and
1,271 KiB heap growth, below its 2 MiB limit.

[V8 documents accessor descriptors stored in maps](https://github.com/v8/v8/blob/main/docs/objects/fields-and-elements.md);
[uPlot's pinned constructor and getter](https://github.com/leeoniya/uPlot/blob/1.6.32/src/uPlot.js)
provide the corresponding upstream implementation. Remove the patch when an
upstream release avoids the retaining allocation or the same production-build
navigation check passes without it. The patch is verified through
`cloudflare/scripts/bench-native-retention.mjs`, rather than a source-text test.
