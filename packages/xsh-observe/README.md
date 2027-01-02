# xsh-observe

The observability receiver: event and interval ingest, grouping, retention, and the observe read routes that `xsh-server` dispatches.

## Shape

- Pure codec and validation: `observe_model.xsh`, `observe_grouping.xsh`, `observe_codec.xsh`.
- Frame decisions: `observe_frames.xsh` (log4/1 histograms and coverage evaluation).
- Store: `observe_schema.xsh` with generated schema SQL in `observe_schema_sql.xsh`, `observe_store.xsh`, `observe_retention.xsh`, and `observe_failures.xsh`. Each write owns one SQLite transaction.
- Reads: `observe_telemetry.xsh`, `observe_workloads.xsh`, `observe_incident.xsh`, with captured SQL in `observe_telemetry_sql.xsh` and `observe_incident_sql.xsh`.
- Entry: `observe_routes.xsh` exports `handle(request, db, registration, clock)`. The caller parses the request, authenticates, verifies service existence and credentials, enforces CSRF, opens the service's SQLite store and handles compression/security headers. `observe_http.xsh` exposes the dispatch predicates and limits needed by that caller.

`observe_routes.ParsedRequest` has `method`, path-only `path`, parsed `query` pairs, `content_type`, optional `content_length` and decoded `body`. `observe_routes.RouteClock` has `nowMs` and a `monotonic` proc; `observe_routes.ServiceRegistration` carries the service name, optional expected producer count and finite lifecycle flag.

## Fixtures and goldens

Tests read the shared `fixtures/observe-ingest` corpus directly. `fixtures/route-golden.json`, `fixtures/application-goldens.json`, `fixtures/previous-store-golden.json`, `fixtures/node-store-golden.json`, `fixtures/previous-store.sqlite` and `fixtures/node-current-store.sqlite` were recorded from the retired TypeScript receiver at `c7a90118e800b49e734a2f8f01f8dd0faed04749` and cannot be regenerated. Each golden assertion names its recorded scenario.

## Interchange

The schema, indexes, triggers and canonical stored payloads match the retired Node receiver byte for byte where SQLite stores them, so an existing production store opens without conversion. `migration_test.xsh` upgrades a previous-release database and reads a current one.

## JSON rules

- Duplicate object keys are rejected as `invalid_json`.
- Integers outside the signed 64-bit range are rejected as `invalid_json`.
- Route response JSON keys are emitted sorted and integral floats are normalized to integer text; object member order is not preserved.
