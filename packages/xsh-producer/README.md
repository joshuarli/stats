# stats-xsh

Sends the finished operations of an XSH program to Stats as application events. It is one file without
dependencies, [`stats_producer.xsh`](stats_producer.xsh), which a consumer copies. It checks and runs on both XSH
releases in [`tests/xsh-pins.json`](tests/xsh-pins.json). The wire contract is
[section 5](../../docs/integration.md#5-telemetry-protocol-version).

```text
use stats_producer

let config = stats_producer.load(p"/home/me/.config/boxes/stats.json")?
if config != null {
  let finished = stats_producer.Operation(
    id: stats_producer.event_id(config, "job-17"),
    ended_ms: job.ended_ms,
    name: "job.run",
    outcome: "failed",
    duration_ms: job.ended_ms - job.started_ms,
    work: {output_bytes: 512},
    release: "0.4.0",
    error_code: "exit.nonzero",
  )
  let event = stats_producer.build(config, finished, time.now())?
  # Store event.id and event.json durably here, then send.
  for batch in stats_producer.batches([event])? {
    match stats_producer.send(config, batch, deadline: 5s) {
      stats_producer.Acknowledged(stored) => print f"{stored.accepted} new, {stored.duplicate} known"
      else => print "see the table"
    }
  }
}
```

The module has no queue, background task or retry. The caller owns durability: it stores each `Event` and settles
it by the `Answer`. `send` makes one request within its deadline and never fails.

| Answer | Was it stored? | What to do with the events |
| --- | --- | --- |
| `Acknowledged({accepted, duplicate})` | Yes, now or earlier | Settle them |
| `Conflict({code, id})` | No: an id is already stored with other content | Reject the event; resend the others |
| `Refused({code, id})` | No: the receiver refuses the content of an event | Reject the event; resend the others |
| `RateLimited` | No | Send the same bytes in a later minute |
| `Misconfigured(code)` | No: wrong token, service or endpoint | Keep them; repair the configuration |
| `Uncertain(code)` | Unknown: timeout, no connection, 5xx or an unreadable answer | Send the same bytes again |

**One bad event refuses its whole batch.** `Conflict` and `Refused` name the event in `id` only when the batch
held one event, because the receiver does not say which event it was; otherwise `id` is null. Then send each event
of the batch on its own, `batches([event])`. That names the bad event, and the others are stored.

**An old event is refused.** Stats keeps events for 7 days. A stored event that is sent more than 7 days after
its `ended_ms` is answered `Refused({code: "expired_event", ...})`, even if it was stored before, and takes its
whole batch with it. It can never be accepted, so expire such events before batching them. The receiver also
answers `expired_event` for a younger event when it has already evicted newer ones, so handle the answer as well.

- **Refused before sending:** `build` returns `EventError.Refused` with the code the receiver would answer.
  `future_event` means `ended_ms` is more than 5 minutes ahead of `now_ms`; build again when the clock is right.
  A clock that stepped back can make a duration negative, which is `invalid_duration`: send 0 and a work count
  such as `duration_unknown` instead.
- **Event id:** `event_id` digests the registered host id and the caller's own durable id.
- **Outcome:** Stats accepts any outcome label, and `ok` never has an error code. Give every other outcome one.

## Configuration

A JSON object of strings, in a regular file that belongs to the user and has no permission for anyone else
(`chmod 600`). Without the file, `load` returns null, and there is nothing to send with.

```json
{
  "endpoint": "https://stats.17166969.xyz",
  "service": "boxes",
  "host": "h_0123456789abcdef0123456789abcdef",
  "token_file": "/home/me/.config/boxes/stats-token"
}
```

`host` is the registered host id. `token` can hold the ingest token instead of `token_file`; the token file must
be just as private. Plain HTTP is accepted only for loopback and `.ts.net`. The token is read again for each send
and appears in no value, error or answer of the module.

## Copy it into a consumer

Copy the file verbatim from a commit on `master` and pin the commit and digest. From the consumer's root, with
`STATS` the path of a Stats checkout:

```sh
revision=$(git -C "$STATS" rev-parse HEAD)
git -C "$STATS" show "$revision:packages/xsh-producer/stats_producer.xsh" > lib/stats_producer.xsh
digest=$(sha256sum < lib/stats_producer.xsh)
printf '%s %s\n' "$revision" "${digest%% *}" > lib/stats_producer.lock
```

Add this test, so that an edited copy fails:

```xsh
test the_stats_producer_is_the_pinned_copy {
  let pin = p"lib/stats_producer.lock".read_text()?.fields()
  assert pin.len() == 2 and rx"^[0-9a-f]{40}$".matches(pin[0])
  assert hash.sha256(p"lib/stats_producer.xsh")?.hex() == pin[1], "copy lib/stats_producer.xsh from Stats again"
}
```

## Tests

`make cloudflare-test` runs everything on both XSH releases, which it downloads once and verifies. To run only
these: `pnpm --dir cloudflare exec node scripts/run-tests.mjs --file test/producer/xsh-producer.test.ts`.
