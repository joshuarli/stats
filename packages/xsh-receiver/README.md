# XSH receiver qualification

The test listener binds an ephemeral port on `127.0.0.1`. It serves a fixed
number of connections in order, one HTTP/1.1 request per connection, under
one deadline. The existing Stats application migrates its disposable database.
Node retains production write authority and the resource collector stays in Rust.

## Supported requests

- `POST /ingest/v2/batches` takes a host bearer token and an STB2 body
  with media type `application/vnd.stats.ingest.v2` and identity encoding.
  The receiver checks the frame and the host, applies admission and
  deduplication, writes samples and rollups in SQLite and returns an STA2
  acknowledgement. Wide counters retain their exact integer values.
- Authenticated gateway requests to `GET /api/v1/hosts` and
  `GET /api/v1/services` return JSON. The host list includes freshness and
  observed cadence. These reads require database access while Node does not
  hold its exclusive SQLite lock; a concurrent exclusive owner causes a busy
  failure rather than a live read. The service list includes the latest retained deployment
  and probe result. Each list reads one SQLite snapshot.
- Authenticated gateway requests to `GET /api/v1/projects`,
  `GET /api/v1/hosts/<id>/latest` and `GET /api/v1/hosts/<id>/system`
  return project, latest sample and host system details respectively.
- During importing maintenance, reads return 503 with `Retry-After: 60`;
  fenced maintenance permits reads and denies ingest writes with 503.
- Authenticated gateway requests to `GET /api/v1/services/<name>` return the
  service with its current probe result, `/health` returns the bounded health
  history bars, `/deployments` returns retained deployment markers and
  `/health/transitions` returns probe state changes.
- `GET /api/v1/hosts/<id>/history` checks the gateway identity and returns
  a binary STC1 frame. The default is a one-hour summary. The first value
  of a repeated parameter wins. The supported values for `kind` are
  `summary`, `disks`, `nets`, `filesystems` and `block`. Use `kinds` for
  a bundle. Repeated kinds appear once, in first-requested order.
- Choose `range=1h`, `6h`, `24h`, `7d` or `30d` for a window ending at
  the last 15-second boundary. Alternatively supply inclusive `from` and
  `to` timestamps in milliseconds, at most 30 days apart. Only a named
  window carries a range in its response. Windows up to 12 hours long
  starting within the past two days use raw samples. Other windows use
  minute buckets if the start falls within seven days, hourly buckets
  otherwise. Rounding can move a seven-day window across that boundary.
- The dashboard uses `kinds=summary,disks,nets,filesystems,block&volume=1`.
  The receiver reads all requested series, byte totals and latest uptime
  from one SQLite snapshot. It computes totals before downsampling,
  resolves partial buckets from finer retained rows and reports limited
  boundary coverage. Each family shares a step based on its longest series.
  Equal timestamp columns share one encoded axis.
- The receiver supports printable ASCII device IDs in Node's default en-US
  order. Other comparisons are rejected; unknown history query keys are
  ignored. The receiver also rejects corrupt stored deltas where Node can
  recover a standalone gauge.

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

The root suite also discovers the observer tests. The listener tests cover
interrupted requests, restart, duplicate acknowledgement and history on a
fresh connection. Requests at 65,535, 65,536 and 65,537 bytes exercise the
body limit. On Linux two receivers contend for a SQLite writer lock and
retry after release. The receiver tests create
synthetic hosts, loopback sockets and temporary databases. The Node control
invokes the production installation core and codecs directly. It reads
XSH writes and vice versa. The tests compare all checked-in STB2 frames,
acknowledgements, rejection codes, stored rows, rollups, retries and
single-kind and bundled history frames. Tests compare the dashboard's
five-family request with volume, explicit timestamps, retained rollups,
empty responses and error precedence against the Node application. On Linux a separate writer is stopped while a reader
blocks its commit in rollback journal mode. Both receivers reopen the
database and retry the interrupted batch.

In WAL mode a reader holds its earlier snapshot while a child acknowledges
a new sample. The test stops the writer, copies the unchanged main file
and committed WAL without shared memory, then reopens them first in the
other implementation. A retry must return a duplicate acknowledgement.
The checks compare rows, counters, history and SQLite integrity in both
directions. A synthetic SQLite trigger spills uncommitted WAL pages and pauses
the Node writer after sample insertion; killing it leaves only uncommitted frames.
XSH recovers pristine rows, retries and checks parity with Node. The reverse
direction remains untested: the XSH SQLite API has no callback that can pause
its production writer at the same deterministic boundary.

Full service parity still needs equivalent workload measurements, more
history queries, lifecycle coverage and a private shadow run before any
change in routing. These tests require no deployed host tokens.
