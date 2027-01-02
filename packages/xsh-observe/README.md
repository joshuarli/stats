# xsh-observe

XSH implementation of the Node observability receiver under `cloudflare/src/observe`, plus the observe dispatch predicates from `cloudflare/src/core/http.ts`.

## Shape

- Pure codec and validation: `observe_model.xsh`, `observe_grouping.xsh`, `observe_codec.xsh`.
- Frame decisions: `observe_frames.xsh` (log4/1 histograms and coverage evaluation).
- Store: `observe_schema.xsh` with generated schema SQL in `observe_schema_sql.xsh`, `observe_store.xsh`, `observe_retention.xsh`, and `observe_failures.xsh`. Each write owns one SQLite transaction.
- Reads: `observe_telemetry.xsh`, `observe_workloads.xsh`, `observe_incident.xsh`, with captured SQL in `observe_telemetry_sql.xsh` and `observe_incident_sql.xsh`.
- Entry: `observe_routes.xsh` exports `handle(request, db, registration, clock)`. The caller parses the request, authenticates, verifies service existence and credentials, enforces CSRF, opens the service's SQLite store and handles compression/security headers. `observe_http.xsh` exposes the dispatch predicates and limits needed by that caller.

`observe_routes.ParsedRequest` has `method`, path-only `path`, parsed `query` pairs, `content_type`, optional `content_length` and decoded `body`. `observe_routes.RouteClock` has `nowMs` and a `monotonic` proc; `observe_routes.ServiceRegistration` carries the service name, optional expected producer count and finite lifecycle flag.

## Fixtures and goldens

Tests read the shared `fixtures/observe-ingest` corpus directly. `fixtures/route-golden.json`, `fixtures/application-goldens.json`, `fixtures/previous-store-golden.json`, `fixtures/node-store-golden.json`, `fixtures/previous-store.sqlite` and `fixtures/node-current-store.sqlite` were recorded once from the reference TypeScript implementation (Node `sqlite` and the reference `handleApi`/store functions) at base revision `c7a90118e800b49e734a2f8f01f8dd0faed04749`. Tests explain the exact reference scenario beside each golden assertion. No test runs Node.

## Interchange

The schema, indexes, triggers and canonical stored payloads match the Node release byte-for-byte where SQLite stores them, so a store written by either implementation is read by the other. `migration_test.xsh` migrates a previous-release Node database and reads a current Node-created database through the XSH observe_routes.

## Known differences

- XSH `json.decode` rejects duplicate object keys; Node `JSON.parse` keeps the last one. The route reports `invalid_json` where Node may accept the document.
- Integers outside signed 64-bit range fail XSH JSON decoding as `invalid_json`; Node keeps them as doubles and rejects them with field-specific codes.
- Diagnose stack text slicing counts Unicode scalars; Node slices UTF-16 code units, so non-BMP diagnostics at the exact 128/512/4096 boundaries can differ.
- Route response JSON keys are emitted sorted and integral floats are normalized to integer text to match JavaScript `JSON.stringify`; object member order is not preserved.
