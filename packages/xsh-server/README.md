# XSH Stats server

`server.xsh` is the production receiver. It binds one loopback TCP address or
Unix socket and runs 16 request workers and one scheduler in one process.

```sh
STATS_DATA_DIR="$PWD/.work/tmp/data" STATS_LISTEN=127.0.0.1:18791 STATS_AUTH=tailscale \
  xsh packages/xsh-server/server.xsh
xsh packages/xsh-server/server.xsh -- drain   # empty expired observations while stopped
```

For a throwaway receiver with data in it, use `xsh tasks.xsh -- local-stack --state DIR`.

## Configuration

| Variable | Meaning |
| --- | --- |
| `STATS_DATA_DIR` | Existing directory for every database. Required. |
| `STATS_LISTEN` | `IPV4:PORT` or `unix:/PATH`. |
| `STATS_AUTH` | `gateway` or `tailscale`. Required. |
| `STATS_GATEWAY_SECRET_FILE` | Shared secret file for `gateway`. |
| `APPLICATION_EVENTS_RELEASE`, `STATS_SOURCE_COMMIT` | Release identity in `/health` and `/api/v1/runtime`. |

Invalid configuration, a live socket or a data directory another server holds
exits 2; any other startup failure exits 1.

## Behavior

- `fs.lock` on `STATS_DATA_DIR` keeps a second server or a drain out.
- Every worker opens its own connections to `stats.sqlite` and the metrics
  database: WAL, `synchronous=FULL`, immediate write transactions. Writers wait
  up to 5 seconds for SQLite's single write lock, then the request fails with 500
  and the client retries.
- The scheduler probes services each minute, finalizes hours, applies retention
  and truncates the WAL every 60 seconds, and samples the runtime every 10.
- A connection occupies a worker, so it has 0.5 seconds to send its first byte, 2
  for the request head and 5 for the body; an authorized installation import has
  60. Every response closes the connection.
- Heads are limited to 16 KiB and bodies to 65,536 bytes. Requests must be
  HTTP/1.1 with CRLF line endings; a bare LF is refused because a proxy can
  forward one inside a header value.
- `GET` responses offer gzip. Assets have unversioned URLs, so browsers
  revalidate them against their ETag; everything else is `no-store`.
- With `STATS_AUTH=tailscale`, only a loopback or Unix listener is trusted,
  because XSH does not expose the peer address.
- `SIGTERM` and `SIGINT` stop admission, finish active requests and exit 0. A
  request still running after 9 seconds makes it exit 1.
- An XSH fault, such as an out-of-range index, ends the process. The service
  manager must restart it.

## Tests

```sh
xsht test packages/xsh-server
xsh packages/xsh-server/tests/measure.xsh   # startup, memory, p50/p95 of reads and ingest
```

The tests start the server as a child process on loopback. The expected bodies in
`fixtures/` were recorded from the retired TypeScript receiver and are the
contract; do not regenerate them from this server.
