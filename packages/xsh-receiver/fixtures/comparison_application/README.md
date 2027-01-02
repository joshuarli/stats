# Application comparison fixtures

Each JSON file in this directory holds one comparison request's input rows, the
application telemetry read supplied to the receiver, and the complete response
body recorded from the TypeScript receiver. The XSH test
`packages/xsh-receiver/comparison_application_test.xsh` seeds an in-memory
SQLite database from the input rows, supplies the recorded read through the
`read_application` port, and compares the whole response body with `expected`
by canonical JSON, including numbers and array order.

The fixtures were recorded from the repository root with Node v26.14.0 and
`--experimental-strip-types` by a throwaway script under `.work/tmp` (not
committed):

```sh
node --experimental-strip-types .work/tmp/record_comparison_application.mts
```

The script creates a fresh SQLite installation database for each case, runs the
real TypeScript `InstallationCore` with the recorded `readApplicationEvents`
port (or none, or one that throws for the failure case), performs
`GET /services/web/deployments/<id>/comparison?window=1h`, and stores the JSON
response body. It also asserts that the reader is called once with the
TypeScript window `from = max(0, before.from - 300000)` and
`to = min(now, after.to + 300000)`. The TypeScript reference is
`cloudflare/src/deployments/service-compare.ts`,
`cloudflare/src/core/installation/installation.ts` and
`cloudflare/test/node/service-comparison.test.ts`.

Cases:

- `legacy-events`: legacy delivery-reconciled events on both sides with work
  counters and no host rollups (exercises the no-data block considering work).
- `complete-frames-both-sides`: complete interval frames on both sides with
  host and cgroup rollups.
- `mixed-legacy-and-frames`: legacy-reconciled before side and complete frames
  after side.
- `frame-gap`: a missing after-side frame sequence and uncovered minute.
- `frame-overflow`: an after-side frame with overflow and insufficient
  producer coverage, exercising the `observed` block.
- `truncated-read`: `removedThroughMs` inside the read window.
- `event-read-limit`: 5000 events, hitting the application read limit.
- `observe-store-failure`: the application reader throws.
- `fewer-producers-than-expected`: complete frames with declared
  `expectedProducers` greater than the reporting producers.
- `no-data`: no host data and no application events.
- `no-application-reader`: no reader supplied; exercises the default `null`.

`event-read-limit.json` is stored compact to keep the fixture small; the other
files are pretty-printed.
