# History frames

Every host and project history response is an STC1 frame
(`HISTORY_CONTENT_TYPE`). There is no JSON history representation, content
negotiation, or point-object model. The SQL schema and the history algorithms
(rollups, rates, missing-versus-zero, gap rules) are independent of the frame.
Host ingest uses the separate binary STB2 format (`docs/binary-ingest.md`),
which shares no envelope or code with STC1. The wire contract, compression, and
ETag behavior are in `docs/architecture.md#history-frames`; this file holds the
codec reference, measurements, and the negative storage result.

## What is implemented

- `packages/xsh-receiver/history_frame.xsh`: the frame encoder. It composes
  the 16-byte header, the bounded JSON descriptor and the little-endian
  columns for one host history or a bundle, and enforces the size limits.
- `packages/xsh-receiver/history.xsh`, `history_rows.xsh`, `history_series.xsh`,
  `history_data.xsh`, `history_volume.xsh` and the per-kind modules
  (`disk_history.xsh`, `net_history.xsh`, `filesystem_history.xsh`,
  `block_history.xsh`, `pressure_history.xsh`, `energy_history.xsh`,
  `rolled_summary.xsh`): the server side. They read one SQLite snapshot into
  typed columns, one reader per field, rounding to three decimals. A
  non-finite value is absent, never zero.
- `packages/xsh-dashboard/history_decode.xsh` and `metrics.xsh`: the dashboard
  decoder. It validates the whole frame once (required fields, parent presence,
  paired fields, bundle identity) and exposes bounded metadata plus tables; an
  absent column is all `null`, and derived columns are memoized per table.
- `packages/xsh-server/dispatch.xsh`: `Content-Encoding: gzip` and
  `Vary: Accept-Encoding` for history routes.
- `packages/xsh-receiver/history_frame_test.xsh`, `history_series_test.xsh`,
  `history_volume_test.xsh`, `history_bounds_test.xsh`,
  `history_order_test.xsh`, `history_window_test.xsh` and
  `packages/xsh-dashboard/tests/history_decode_test.xsh` check the encoder,
  the projections and the dashboard decoder against recorded frames, including
  every captured history and a synthetic history that carries every schema
  field.
- The benchmark-only negative storage candidate was recorded at
  [storage-candidate.ts](https://github.com/joshuarli/stats/blob/e2985414/cloudflare/test/binary/storage-candidate.ts).
  It preserves decimal u64 strings exactly and supports legacy JSON TEXT reads,
  but its generic object decoder is slower than native JSON parsing. It stays
  out of production imports; the stored rollups are the SQLite JSON payloads
  described in [architecture](architecture.md#storage-and-rollups).

There is no rkyv, WASM, code generator, third-party runtime dependency or lossy
Float32 conversion. The history adapter preserves existing binary64 values;
u64 columns carry exact values, never floats.

## Run

The XSH suites exercise the codec and the dashboard decoder:

```sh
xsht test packages/xsh-receiver
xsht test packages/xsh-dashboard
```

The measurements below were recorded on 2026-11-02 with the Node implementation
of the time; its codec is at
[columns.ts](https://github.com/joshuarli/stats/blob/e2985414/cloudflare/src/binary/columns.ts)
and its benchmark at
[bench-history.mjs](https://github.com/joshuarli/stats/blob/e2985414/cloudflare/scripts/bench-history.mjs).

## Measured results after integration: 2026-11-02

Apple M5 Max, macOS, Node **26.12.1**, five rounds of 100 operations after
warm-up, medians. These are Node timings, not workerd, browser, or Cloudflare
cost measurements. "Captured" rows are the repository captures of the
`threadripper` host (170 network interfaces, most seen for a few samples) and
the `stuff` project. Sizes are bytes; gzip is level 6 and Brotli quality 5.

Wire compression was checked against the real built Worker and a minimal
Worker under standalone workerd with a raw HTTP client: workerd's gzip and
Brotli output matched Node's level 6 and quality 5 byte for byte on the 1h,
24h, and 7d captured bundles, so the compressed columns below are what crosses
the wire from workerd. They were not measured at Cloudflare's edge. A response
with `Content-Encoding` set and an uncompressed body is compressed once on the
wire whether the header is set in the Durable Object or the Worker, and a
`304` carries no `Content-Encoding`.

Sizes, JSON (before) / frame:

| Case | Uncompressed | Gzip | Brotli |
| --- | ---: | ---: | ---: |
| threadripper 1h | 424,797 / 168,368 | 41,212 / 24,726 | 32,317 / 21,812 |
| threadripper 6h | 1,373,175 / 578,000 | 130,356 / 72,653 | 93,111 / 59,413 |
| threadripper 24h | 1,449,279 / 625,624 | 143,212 / 81,751 | 103,693 / 66,505 |
| threadripper 7d | 56,731 / 119,864 | 5,189 / 6,879 | 4,610 / 5,727 |
| threadripper 90d | 56,736 / 119,864 | 5,188 / 6,881 | 4,609 / 5,737 |
| stuff project 1h | 6,300 / 10,624 | 1,397 / 1,733 | 1,326 / 1,608 |
| synthetic host bundle 900 | 994,454 / 431,080 | 69,480 / 33,611 | 48,510 / 13,752 |

The 7d and 90d bundles and the project grow: 170 interfaces with a handful of
rows each pay a descriptor and eight-byte padding per column. Everything with
real density shrinks, by about 40 to 45 percent gzipped and 33 to 36 percent
Brotli on the captures.

Server time per request, JSON.stringify (before) / extract typed columns and
encode / encode columns the Durable Object already holds, microseconds:

| Case | JSON.stringify | Extract + encode | Encode only |
| --- | ---: | ---: | ---: |
| threadripper 1h | 244 | 227 | 41 |
| threadripper 6h | 789 | 780 | 210 |
| threadripper 24h | 838 | 844 | 238 |
| threadripper 7d | 31 | 326 | 187 |
| stuff project 1h | 3.7 | 20.6 | n/a |
| synthetic host bundle 900 | 633 | 558 | 51 |

On the 900-point bundle extraction and encoding together are faster than
JSON.stringify was, and a window the Durable Object has already extracted
serializes in a twelfth of that. Extraction costs about 6 ns per cell. Output
is not cached: serializing held columns is the 41 to 238 us column above, and
the `ETag` already skips the work when nothing changed. The cost that does not
shrink is per column, about 0.12 us in the descriptor, so the 7d capture
(1,530 columns) is ten times slower than JSON and 0.3 ms in absolute terms.

Client time, microseconds, old path (`JSON.parse`, schema decode into point
objects, `summarySeries`, `alignSeries`, monitors) / new path (frame
validation, lazy column conversion, `alignTracks`, monitors). Load is the whole
`getHostHistories` call over a stubbed `fetch`; prepare aligns every series on
the host page (54 to 55 charted series, 8 monitor cells). The old and new paths
produced identical aligned times and values and identical monitor states on all
seven inputs.

| Case | Load | Prepare | Total |
| --- | ---: | ---: | ---: |
| threadripper 1h | 725 / 225 | 1,420 / 967 | 2,005 / 1,626 |
| threadripper 6h | 2,056 / 684 | 4,691 / 2,196 | 7,049 / 4,479 |
| threadripper 24h | 2,192 / 772 | 5,201 / 2,372 | 7,612 / 4,855 |
| threadripper 7d | 109 / 522 | 108 / 87 | 221 / 836 |
| threadripper 90d | 108 / 515 | 107 / 84 | 217 / 828 |
| synthetic host bundle 240 | 548 / 115 | 1,176 / 501 | 1,724 / 938 |
| synthetic host bundle 900 | 1,998 / 304 | 4,656 / 1,809 | 7,020 / 3,237 |

Dense histories load two to seven times faster and prepare about two times
faster. The 7d and 90d captures regress by about 0.6 ms, from view creation and
validation per column. Build output: client JavaScript grew from 260,363 to
270,562 bytes (95,004 to 98,624 gzipped), the Worker bundle from 150,779 to
166,173 bytes (36,696 to 40,686 gzipped).

## Numeric frame v1 (STC1)

All integers and payload values are little-endian. The header is 16 bytes:

| Offset | Width | Meaning |
| --- | --- | --- |
| 0 | 4 | ASCII `STC1` |
| 4 | 2 | Version, exactly 1 |
| 6 | 2 | Flags, exactly 0 |
| 8 | 4 | UTF-8 descriptor length |
| 12 | 4 | Entire frame length, including header and padding |

A bounded JSON descriptor follows: `{metadata,tables}`. Each table has
`{name,rows,columns}`. An owned column descriptor is `{name,type,nullable}`;
a referenced column is `{name,type,ref}`, where `ref` is a zero-based global
column index, strictly earlier than the referring column. Its type and row
count must match. References consume no payload and do count in global indexes.
The descriptor stores names once per column, not once per data point.

Pad to an eight-byte boundary with zeroes. Walk tables/columns in descriptor
order. For each owned nullable column, write `ceil(rows/8)` validity bytes,
least-significant bit first, then zero-pad to eight bytes. A set bit means
present. Write `rows` values (8 bytes for f64/u64, 1 for u8), then zero-pad
again. Missing value slots and unused bitmap bits must be zero. Nonnullable
columns omit the bitmap. References reuse earlier numeric and validity views.

Limits: 32 MiB frame, 4 MiB descriptor, 16,384 tables, 131,072 total columns,
16,384 rows per table, 512 UTF-16 code units per name. Unknown versions, flags,
fields/types, duplicate names, incompatible references, invalid sizes, nonzero
padding, non-finite floats and trailing bytes are rejected. Counts and bounds
are checked before payload views are created. Structural validation is not a
checksum: a bit flip that produces another valid number is not detectable.

`history_decode.xsh` validates the descriptor and the padded payload before it
exposes any column view. Compression is decoded before those views exist;
network and SQLite copies are not removed by this format.

Host bundles requested with `volume=1` include a `volume` object in the bundle
metadata. Its `window` and `sinceBoot` objects contain any reported
`diskReadBytes`, `diskWriteBytes`, `netRxBytes`, and `netTxBytes` as decimal
strings. `uptimeMs` is the latest sample's reported uptime, also as a decimal
string, when available. The window sums retained same-boot deltas assigned by
their ending sample's timestamp, with both requested endpoints included.
Rollup windows sum whole buckets and use finer data at the edges.
`boundaryLimited` signals that the finest retained tier could not resolve an
edge and the cut bucket was skipped. Missing counters are omitted. Since-boot
totals sum the cumulative counters present in the latest raw sample, independent
of the requested window. This metadata does not require additional columns or
change the ingest format.

History metadata is `{format:"stats-history",node}`. Nodes distinguish a host
summary, device series, a project metric table (one `f64` column per metric),
collector JSON metadata, or a bundle of those; `docs/architecture.md` lists the
shapes. Numeric point field names are schema checked
([history.ts](https://github.com/joshuarli/stats/blob/e2985414/cloudflare/src/binary/history.ts) and `history_decode.xsh`); optional object presence is represented
by byte columns so `{psi:{}}` is not silently dropped. Collector text remains in
the small metadata section. Changing existing field semantics or physical
layout requires a new version and golden vectors.

`history_frame.xsh` writes each column from typed values with a validity bitmap
where it is nullable, and a caller supplies finite values with zero in absent
slots. Columns that share one axis are written once and referenced. Decoding a
frame with nonzero padding, non-finite numbers or trailing bytes is rejected.
