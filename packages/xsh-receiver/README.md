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
  gateway identity and returns a binary STC1 summary for the supported
  raw series. Other history shapes remain outside this slice.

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
Roll back the transaction on any error. The qualification suite compares
these writes with Node. The HTTP endpoint still serves only raw history.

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
summary frames. On Linux a separate writer is stopped while a reader
blocks its commit in rollback journal mode. Both receivers reopen the
database and retry the interrupted batch. This does not cover WAL mode.

Full service parity still needs equivalent workload measurements, more
history queries, lifecycle coverage and a private shadow run before any
change in routing. These tests require no deployed host tokens.
