# XSH wire pilot

`ack.xsh` encodes STA2 acknowledgments and decodes them against the sent sequence multiset. Sequence IDs use canonical decimal strings so the full unsigned 64-bit range is exact; rejection codes are an enum. The encoder checks representable fields, while the decoder enforces the success acknowledgment's counts, membership, canonical varints, size and complete consumption. This is a standalone pilot: no production caller uses it.

`cpu_batch.xsh` encodes STB2 batches containing CPU counters and optional CPU count, with no system record, unavailable groups or other metrics. Its types express that boundary; callers decoding JSON must use `require_exact(cpu_batch.Batch)` to reject unsupported fields. It accepts 1–16 samples, emits all of them or fails, and writes absolute or frame-local delta counters with exact u64 arithmetic. It does not decode STB2. The minimal, out-of-order and partial-acceptance shared fixtures match Rust's golden bytes in both delta and absolute modes; tests also compare TypeScript encoder bytes for a counter increase, reset, optional-counter shape change and u64 maximum. Those vectors are generated with `cloudflare/src/ingest/encode.ts` from `fixtures/v2/sources/minimal.json`, adding a second sample with the field changes named in `tests/cpu_batch_test.xsh`. The TypeScript corpus test is `node --experimental-strip-types --test test/ingest/conformance.test.ts` from `cloudflare/`; the Rust corpus test is `cargo test --manifest-path agent/Cargo.toml --test conformance the_encoder_reproduces_every_golden_frame_from_its_semantic_source` from the root.

Run `cd packages/xsh-wire && xsht test`. The test reads the shared `fixtures/v2/acks.json` and golden frames, checking exact encoder bytes and decoder values or rejection reasons. The same corpus is checked by `node --experimental-strip-types --test test/ingest/acks.test.ts` from `cloudflare/` and `cargo test --manifest-path agent/Cargo.toml --test conformance acknowledgments_written_by_the_server_encoder_decode_to_their_stated_values` from the repository root.

## Linux CPU agent

Use a dedicated local host registration. The agent reads the aggregate row of
`/proc/stat` twice, 15 seconds apart. It folds nice ticks into user and IRQ
ticks into system, and counts guest time only once. Counters above signed
Int capacity fail before encoding. The boot ID comes from procfs and the
sequence is boot milliseconds divided by 1000, rounded down. The Linux boot
clock includes suspend, unlike the Rust agent's monotonic clock. Never share
one registration between them.

From the repository root, run the agent against a local receiver and the
independent reader through a local proxy that authenticates its user.

```sh
xsh packages/xsh-wire/agent.xsh -- "$INGEST_PORT" "$HOST_ID" "$TOKEN_FILE"
xsh packages/xsh-statsctl/statsctl.xsh -- "$PROXY_PORT" "$HOST_ID"
```

The token file must belong to the caller and exclude group and other access.
The agent sends one batch, follows no redirects and requires two new samples
in the acknowledgment. It has no queue or retries. The reader uses the latest
sample API and prints cumulative ticks.
Both commands send themselves SIGINT or SIGTERM again after XSH cancels the
current wait, so they end by that signal. Ctrl-C stops the command (shell status 130).
Any batch already accepted remains on the server.

With the Node test dependencies and dashboard assets prepared, use XSH
`cf94a1530b21e8212a748cffb072584b7f25e37a` or later on Linux for the integration test.
It creates a temporary installation and host, verifies the first history
point has no rate and the next has CPU percentages, then checks the reader
through the test identity proxy.

```sh
mkdir -p .work/tmp
STATS_XSH="$(command -v xsh)" node --experimental-strip-types --test --test-name-pattern='XSH Linux CPU' cloudflare/test/node-e2e/server.test.ts
```
