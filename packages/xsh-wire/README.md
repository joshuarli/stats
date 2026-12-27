# XSH wire pilot

`ack.xsh` encodes STA2 acknowledgments and decodes them against the sent sequence multiset. Sequence IDs use canonical decimal strings so the full unsigned 64-bit range is exact; rejection codes are an enum. The encoder checks representable fields, while the decoder enforces the success acknowledgment's counts, membership, canonical varints, size and complete consumption. This is a standalone pilot: no production caller uses it.

Run `cd packages/xsh-wire && xsht test`. The test reads the shared `fixtures/v2/acks.json` and golden frames, checking exact encoder bytes and decoder values or rejection reasons. The same corpus is checked by `node --experimental-strip-types --test test/ingest/acks.test.ts` from `cloudflare/` and `cargo test --manifest-path agent/Cargo.toml --test conformance acknowledgments_written_by_the_server_encoder_decode_to_their_stated_values` from the repository root.

The pilot has been tested on Linux with `xsht` revision `52c07face589edfd1638557c3671e714f11185bc`. It has not been qualified against the XSH producer's pinned runtimes or on macOS. STB2 and actual agent or receiver integration remain unimplemented; do not replace either production codec with this pilot.
