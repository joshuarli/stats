# XSH receiver qualification

This package handles one HTTP/1.1 request on a loopback connection in the
test suite. It uses a disposable database migrated by the existing Stats
application. Node still runs the production service. Keep the Rust resource
collector and production write authority unchanged.

## Supported requests

- `POST /ingest/v2/batches` takes a host bearer token and an STB2 body
  with media type `application/vnd.stats.ingest.v2` and identity encoding.
  The receiver checks the frame and the host, applies admission and
  deduplication, writes samples and rollups in SQLite and returns an STA2
  acknowledgement. Wide counters retain their exact integer values.
- `GET /api/v1/hosts/<id>/history?range=1h&kind=summary` checks the
  gateway identity and returns a binary STC1 summary. The same route
  defaults to a one-hour summary and accepts `1h`, `6h`, `24h`, `7d` and
  `30d`. The first value of a repeated parameter wins. Tests compare URL
  decoding and the 400 responses for invalid ranges, kinds and volume
  parameters directly against Node. The first two windows read raw samples. Longer windows use minute buckets when
  the rounded start is within seven days of the request clock and hour
  buckets otherwise. The end rounds down to a 15-second boundary. A
  seven-day window can therefore use either resolution.
- The dashboard requests `kinds=summary,disks,nets,filesystems` on that route.
  All four families use one SQLite window. Each family samples at a common
  step based on its longest series. Equal timestamp columns share one encoded
  axis. The receiver matches Node's default en-US ordering for printable ASCII
  device IDs. It rejects comparisons involving other characters until their
  ordering is qualified. Other bundles, volume data and explicit start/end
  windows remain outside this path. The receiver also rejects corrupt stored
  deltas even where Node can recover a standalone gauge.

The transport accepts a bounded content length or chunked transfer and
limits the decoded request body to 65,536 bytes. The request deadline spans
all reads. `receiver.serve_observed` reports ingest work separately from
response delivery. A client disconnect after commit can therefore leave
a sample in the database. A retry must recognize the same sample.

The `host.ingest` summary counts application SQL statements, including
failed attempts. It counts changed rows including triggers and reports
reads as zero, following the Node counter convention. A separate in-memory
SQLite connection keeps those counts through rollback. The two receivers
can issue different numbers of statements. XSH measures elapsed time from
the start of request parsing through classification, before response
delivery. These measurements do not establish performance parity.

## Deferred hour rollups

Ingest updates minute buckets at the host's configured sampling interval and
queues affected hours. In a write transaction, `rollups.finalize_hours`
rebuilds all queued hours for one host, or up to 1,000 across hosts when
called with `null`. Each rebuild replaces the stored hour or deletes it
when no minutes remain. The queue entry is removed in the same transaction.
An error rolls back the transaction. An hourly summary finalizes the
host's pending hours before reading them. A late sample can queue a
previously finalized hour again. Tests compare the repaired rows and
summary bytes against Node after a reopen and a duplicate retry.

## Compare with Node

Run from the repository root with matching `xsh` and `xsht` on PATH and
Node with TypeScript and `node:sqlite` support. The qualification used
XSH `6b34db54` and Node 26.13.1 on Linux x86-64.

```sh
mkdir -p .work/tmp
export TMPDIR="$PWD/.work/tmp"
xsht check packages/xsh-receiver
xsht lint packages/xsh-receiver
xsht test
```

The root suite also discovers the observer tests. The receiver tests create
synthetic hosts, loopback sockets and temporary databases. The Node control
invokes the production installation core and codecs directly. It reads
XSH writes and vice versa. The tests compare all checked-in STB2 frames,
acknowledgements, rejection codes, stored rows, rollups, retries and
summary and dashboard frames. On Linux a separate writer is stopped while a reader
blocks its commit in rollback journal mode. Both receivers reopen the
database and retry the interrupted batch.

In WAL mode a reader holds its earlier snapshot while a child acknowledges
a new sample. The test stops the writer, copies the unchanged main file
and committed WAL without shared memory, then reopens them first in the
other implementation. A retry must return a duplicate acknowledgement.
The checks compare rows, counters, history and SQLite integrity in both
directions. An interruption before WAL commit remains untested.

Full service parity still needs equivalent workload measurements, more
history queries, lifecycle coverage and a private shadow run before any
change in routing. These tests require no deployed host tokens.
