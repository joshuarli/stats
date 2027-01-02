##! Schema SQL captured from the Node observe reference.

## Ordered schema statements executed on every initialize.
export const SCHEMA_STATEMENTS = [
  r"""CREATE TABLE IF NOT EXISTS observe_occurrences (
    id INTEGER PRIMARY KEY,
    invocation_key TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    observed_at INTEGER NOT NULL,
    trace_id TEXT,
    version TEXT,
    has_stack INTEGER NOT NULL CHECK (has_stack IN (0, 1)),
    propagated INTEGER NOT NULL CHECK (propagated IN (0, 1)),
    source TEXT NOT NULL CHECK (source IN ('uncaught', 'caught', 'application')),
    operation TEXT,
    name TEXT NOT NULL,
    message TEXT,
    frames TEXT NOT NULL,
    UNIQUE (invocation_key, ordinal)
  )""",
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_issue ON observe_occurrences (fingerprint, observed_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_time ON observe_occurrences (observed_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_trace ON observe_occurrences (trace_id) WHERE trace_id IS NOT NULL""",
  r"""CREATE TABLE IF NOT EXISTS observe_issues (
    fingerprint TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    operation TEXT,
    frame TEXT,
    state TEXT NOT NULL CHECK (state IN ('open', 'resolved')),
    state_at INTEGER NOT NULL
  ) WITHOUT ROWID""",
  r"""CREATE TABLE IF NOT EXISTS observe_external_events (
    service TEXT NOT NULL,
    event_id TEXT NOT NULL,
    received_at INTEGER NOT NULL,
    event_at INTEGER NOT NULL,
    provenance TEXT NOT NULL CHECK (provenance = 'application'),
    payload TEXT NOT NULL,
    PRIMARY KEY (service, event_id)
  ) WITHOUT ROWID""",
  r"""CREATE INDEX IF NOT EXISTS observe_external_events_time ON observe_external_events (service, event_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_external_events_event_at ON observe_external_events (event_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_external_events_received_at ON observe_external_events (received_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_external_events_trace ON observe_external_events (json_extract(payload, '$.trace.traceId')) WHERE json_extract(payload, '$.trace.traceId') IS NOT NULL""",
  r"""CREATE TABLE IF NOT EXISTS observe_interval_frames (
    service TEXT NOT NULL,
    producer_id TEXT NOT NULL,
    sequence INTEGER NOT NULL,
    from_ms INTEGER NOT NULL,
    to_ms INTEGER NOT NULL,
    received_at INTEGER NOT NULL,
    payload TEXT NOT NULL,
    payload_bytes INTEGER NOT NULL,
    PRIMARY KEY (service, producer_id, sequence)
  ) WITHOUT ROWID""",
  r"""CREATE INDEX IF NOT EXISTS observe_interval_frames_size ON observe_interval_frames (service, payload_bytes)""",
  r"""CREATE INDEX IF NOT EXISTS observe_interval_frames_time ON observe_interval_frames (service, from_ms, to_ms)""",
  r"""CREATE INDEX IF NOT EXISTS observe_interval_frames_to ON observe_interval_frames (to_ms)""",
  r"""CREATE INDEX IF NOT EXISTS observe_interval_frames_received_at ON observe_interval_frames (received_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_interval_frames_eviction ON observe_interval_frames (service, to_ms, received_at) WHERE service IS NOT NULL""",
  r"""CREATE TABLE IF NOT EXISTS observe_event_evidence (
    service TEXT NOT NULL,
    producer_id TEXT NOT NULL,
    sampled_out INTEGER NOT NULL CHECK (sampled_out IN (0, 1)),
    first_event_at INTEGER NOT NULL,
    last_event_at INTEGER NOT NULL,
    last_received_at INTEGER NOT NULL,
    PRIMARY KEY (service, producer_id)
  ) WITHOUT ROWID""",
  r"""CREATE INDEX IF NOT EXISTS observe_event_evidence_time ON observe_event_evidence (service, last_event_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_event_evidence_received_at ON observe_event_evidence (last_received_at)""",
  r"""CREATE TABLE IF NOT EXISTS observe_external_producers (
    service TEXT NOT NULL,
    name TEXT NOT NULL,
    version TEXT NOT NULL,
    last_seen_at INTEGER NOT NULL,
    PRIMARY KEY (service, name, version)
  ) WITHOUT ROWID""",
  r"""CREATE TABLE IF NOT EXISTS observe_ingest_windows (
    service TEXT NOT NULL,
    window_start INTEGER NOT NULL,
    count INTEGER NOT NULL,
    PRIMARY KEY (service, window_start)
  ) WITHOUT ROWID"""
]

## Occurrence indexes recreated after an occurrence table rebuild.
export const OCCURRENCE_INDEXES = [
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_issue ON observe_occurrences (fingerprint, observed_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_time ON observe_occurrences (observed_at)""",
  r"""CREATE INDEX IF NOT EXISTS observe_occurrences_trace ON observe_occurrences (trace_id) WHERE trace_id IS NOT NULL"""
]

## Current occurrence table definition.
export const OCCURRENCE_CREATE = r"""CREATE TABLE IF NOT EXISTS observe_occurrences (
    id INTEGER PRIMARY KEY,
    invocation_key TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    observed_at INTEGER NOT NULL,
    trace_id TEXT,
    version TEXT,
    has_stack INTEGER NOT NULL CHECK (has_stack IN (0, 1)),
    propagated INTEGER NOT NULL CHECK (propagated IN (0, 1)),
    source TEXT NOT NULL CHECK (source IN ('uncaught', 'caught', 'application')),
    operation TEXT,
    name TEXT NOT NULL,
    message TEXT,
    frames TEXT NOT NULL,
    UNIQUE (invocation_key, ordinal)
  )"""

## Source constraint text of the current occurrence table.
export const OCCURRENCE_SOURCE_CHECK = r"""source IN ('uncaught', 'caught', 'application')"""

## Add resolved_at column.
export const ALTER_ISSUES_RESOLVED = r"""ALTER TABLE observe_issues ADD COLUMN resolved_at INTEGER"""

## Add occurrence_total column.
export const ALTER_ISSUES_OCCURRENCE_TOTAL = r"""ALTER TABLE observe_issues ADD COLUMN occurrence_total INTEGER"""

## Add first_seen_at column.
export const ALTER_ISSUES_FIRST_SEEN = r"""ALTER TABLE observe_issues ADD COLUMN first_seen_at INTEGER"""

## Add last_seen_at column.
export const ALTER_ISSUES_LAST_SEEN = r"""ALTER TABLE observe_issues ADD COLUMN last_seen_at INTEGER"""

## Add counts_exact column.
export const ALTER_ISSUES_COUNTS_EXACT = r"""ALTER TABLE observe_issues ADD COLUMN counts_exact INTEGER NOT NULL DEFAULT 0"""

## Backfill issue counters from retained occurrences.
export const UPDATE_ISSUES_COUNTS = r"""UPDATE observe_issues SET occurrence_total = (SELECT COUNT(*) FROM observe_occurrences o WHERE o.fingerprint = observe_issues.fingerprint AND o.propagated = 0), first_seen_at = (SELECT MIN(o.observed_at) FROM observe_occurrences o WHERE o.fingerprint = observe_issues.fingerprint AND o.propagated = 0), last_seen_at = (SELECT MAX(o.observed_at) FROM observe_occurrences o WHERE o.fingerprint = observe_issues.fingerprint AND o.propagated = 0)"""

## Create maintenance state table.
export const MAINTENANCE_CREATE = r"""CREATE TABLE IF NOT EXISTS stats_maintenance (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL CHECK (state IN ('fenced', 'importing'))) STRICT"""

## Create import state table.
export const IMPORT_CREATE = r"""CREATE TABLE IF NOT EXISTS stats_import (table_name TEXT PRIMARY KEY, manifest TEXT NOT NULL, rows INTEGER NOT NULL) STRICT"""

## Create compact application projection table.
export const PROJECTION_CREATE = r"""CREATE TABLE observe_application_projection (
    service TEXT NOT NULL,
    event_at INTEGER NOT NULL,
    event_id TEXT NOT NULL,
    operation TEXT,
    outcome TEXT,
    duration_ms INTEGER,
    http_status INTEGER NOT NULL,
    PRIMARY KEY (service, event_at, event_id)
  ) WITHOUT ROWID"""

## Backfill application projection from raw events.
export const PROJECTION_BACKFILL = r"""INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status) SELECT service, event_at, event_id, json_extract(payload, '$.operation'), json_extract(payload, '$.outcome'), json_extract(payload, '$.durationMs'), COALESCE(CASE WHEN json_type(payload, '$.work.http_status') = 'integer' AND json_extract(payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(payload, '$.work.http_status') END, 0) FROM observe_external_events"""

## Create application rollup table.
export const ROLLUP_CREATE = r"""CREATE TABLE observe_application_rollups (
    service TEXT NOT NULL, resolution INTEGER NOT NULL CHECK (resolution IN (1000, 60000)),
    bucket INTEGER NOT NULL, operation_present INTEGER NOT NULL CHECK (operation_present IN (0, 1)),
    operation TEXT NOT NULL, events INTEGER NOT NULL CHECK (events > 0), failed INTEGER, cancelled INTEGER, requests INTEGER, request_duration_ms_sum INTEGER, request_duration_ms_max INTEGER, status2xx INTEGER, status3xx INTEGER, status4xx INTEGER, status5xx INTEGER, duration_ms_sum INTEGER, duration_ms_max INTEGER, first_at_ms INTEGER, last_at_ms INTEGER,
    CHECK (operation_present = 1 OR operation = ''), CHECK (bucket % resolution = 0),
    PRIMARY KEY (service, resolution, bucket, operation_present, operation)
  ) WITHOUT ROWID"""

## Backfill second rollups from projection.
export const ROLLUP_BACKFILL_SECOND = r"""INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT service, 1000, (event_at - ((event_at % 1000 + 1000) % 1000)), operation IS NOT NULL, COALESCE(operation, ''), SUM(v.events) AS events, SUM(v.failed) AS failed, SUM(v.cancelled) AS cancelled, SUM(v.requests) AS requests, SUM(v.request_duration_ms_sum) AS requestDurationMsSum, MAX(v.request_duration_ms_max) AS requestDurationMsMax, SUM(v.status2xx) AS status2xx, SUM(v.status3xx) AS status3xx, SUM(v.status4xx) AS status4xx, SUM(v.status5xx) AS status5xx, SUM(v.duration_ms_sum) AS durationMsSum, MAX(v.duration_ms_max) AS durationMsMax, MIN(v.first_at_ms) AS firstAtMs, MAX(v.last_at_ms) AS lastAtMs FROM (SELECT p.*, 1 AS events, p.outcome <> 'ok' AS failed, p.outcome = 'cancelled' AS cancelled, NULLIF(p.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, p.duration_ms AS duration_ms_sum, p.duration_ms AS duration_ms_max, p.event_at AS first_at_ms, p.event_at AS last_at_ms FROM observe_application_projection p) v GROUP BY service, (event_at - ((event_at % 1000 + 1000) % 1000)), operation"""

## Backfill second rollups from projection.
export const ROLLUP_BACKFILL_SECOND_SQL = r"""INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT service, 1000, (event_at - ((event_at % 1000 + 1000) % 1000)), operation IS NOT NULL, COALESCE(operation, ''), SUM(v.events) AS events, SUM(v.failed) AS failed, SUM(v.cancelled) AS cancelled, SUM(v.requests) AS requests, SUM(v.request_duration_ms_sum) AS requestDurationMsSum, MAX(v.request_duration_ms_max) AS requestDurationMsMax, SUM(v.status2xx) AS status2xx, SUM(v.status3xx) AS status3xx, SUM(v.status4xx) AS status4xx, SUM(v.status5xx) AS status5xx, SUM(v.duration_ms_sum) AS durationMsSum, MAX(v.duration_ms_max) AS durationMsMax, MIN(v.first_at_ms) AS firstAtMs, MAX(v.last_at_ms) AS lastAtMs FROM (SELECT p.*, 1 AS events, p.outcome <> 'ok' AS failed, p.outcome = 'cancelled' AS cancelled, NULLIF(p.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, p.duration_ms AS duration_ms_sum, p.duration_ms AS duration_ms_max, p.event_at AS first_at_ms, p.event_at AS last_at_ms FROM observe_application_projection p) v GROUP BY service, (event_at - ((event_at % 1000 + 1000) % 1000)), operation"""

## Backfill minute rollups from second rollups.
export const ROLLUP_BACKFILL_MINUTE_SQL = r"""INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT service, 60000, (bucket - ((bucket % 60000 + 60000) % 60000)), operation_present, operation, SUM(v.events) AS events, SUM(v.failed) AS failed, SUM(v.cancelled) AS cancelled, SUM(v.requests) AS requests, SUM(v.request_duration_ms_sum) AS requestDurationMsSum, MAX(v.request_duration_ms_max) AS requestDurationMsMax, SUM(v.status2xx) AS status2xx, SUM(v.status3xx) AS status3xx, SUM(v.status4xx) AS status4xx, SUM(v.status5xx) AS status5xx, SUM(v.duration_ms_sum) AS durationMsSum, MAX(v.duration_ms_max) AS durationMsMax, MIN(v.first_at_ms) AS firstAtMs, MAX(v.last_at_ms) AS lastAtMs FROM observe_application_rollups v WHERE resolution = 1000 GROUP BY service, (bucket - ((bucket % 60000 + 60000) % 60000)), operation_present, operation"""

## Create frame digest table.
export const FRAME_DIGEST_CREATE = r"""CREATE TABLE observe_frame_digests (
    service TEXT NOT NULL, from_ms INTEGER NOT NULL, producer_id TEXT NOT NULL, sequence INTEGER NOT NULL, to_ms INTEGER NOT NULL, digest TEXT NOT NULL,
    PRIMARY KEY (service, from_ms, producer_id, sequence)
  ) WITHOUT ROWID"""

## Create frame digest delete trigger.
export const FRAME_DIGEST_DELETE_TRIGGER = r"""CREATE TRIGGER observe_frame_digest_delete AFTER DELETE ON observe_interval_frames BEGIN DELETE FROM observe_frame_digests WHERE service = OLD.service AND from_ms = OLD.from_ms AND producer_id = OLD.producer_id AND sequence = OLD.sequence; END"""

## Create frame digest insert trigger.
export const FRAME_DIGEST_INSERT_TRIGGER = r"""CREATE TRIGGER observe_frame_digest_insert AFTER INSERT ON observe_interval_frames BEGIN INSERT INTO observe_frame_digests (service, from_ms, producer_id, sequence, to_ms, digest) SELECT NEW.service, NEW.from_ms, NEW.producer_id, NEW.sequence, NEW.to_ms, json_array(
  json_extract(NEW.payload, '$.producer.startedAtMs'), json_extract(NEW.payload, '$.final'), json_extract(NEW.payload, '$.totals.recorded'), json_extract(NEW.payload, '$.totals.failed'),
  json_extract(NEW.payload, '$.overflow.series'), json_extract(NEW.payload, '$.overflow.count'), json_extract(NEW.payload, '$.overflow.failed'),
  json((SELECT json_group_array(json_array(operation, success, count, duration_ms_sum, duration_ms_max, cancelled)) FROM (
    SELECT json_extract(s.value, '$.operation') AS operation, json_extract(s.value, '$.outcome') = 'ok' AS success, SUM(json_extract(s.value, '$.count')) AS count,
      SUM(json_extract(s.value, '$.durationMsSum')) AS duration_ms_sum, MAX(json_extract(s.value, '$.durationMsMax')) AS duration_ms_max, SUM(CASE WHEN json_extract(s.value, '$.outcome') = 'cancelled' THEN json_extract(s.value, '$.count') ELSE 0 END) AS cancelled
    FROM json_each(NEW.payload, '$.series') s GROUP BY 1, 2)))); END"""

## Backfill frame digests from stored frames.
export const FRAME_DIGEST_BACKFILL = r"""INSERT INTO observe_frame_digests (service, from_ms, producer_id, sequence, to_ms, digest) SELECT observe_interval_frames.service, observe_interval_frames.from_ms, observe_interval_frames.producer_id, observe_interval_frames.sequence, observe_interval_frames.to_ms, json_array(
  json_extract(observe_interval_frames.payload, '$.producer.startedAtMs'), json_extract(observe_interval_frames.payload, '$.final'), json_extract(observe_interval_frames.payload, '$.totals.recorded'), json_extract(observe_interval_frames.payload, '$.totals.failed'),
  json_extract(observe_interval_frames.payload, '$.overflow.series'), json_extract(observe_interval_frames.payload, '$.overflow.count'), json_extract(observe_interval_frames.payload, '$.overflow.failed'),
  json((SELECT json_group_array(json_array(operation, success, count, duration_ms_sum, duration_ms_max, cancelled)) FROM (
    SELECT json_extract(s.value, '$.operation') AS operation, json_extract(s.value, '$.outcome') = 'ok' AS success, SUM(json_extract(s.value, '$.count')) AS count,
      SUM(json_extract(s.value, '$.durationMsSum')) AS duration_ms_sum, MAX(json_extract(s.value, '$.durationMsMax')) AS duration_ms_max, SUM(CASE WHEN json_extract(s.value, '$.outcome') = 'cancelled' THEN json_extract(s.value, '$.count') ELSE 0 END) AS cancelled
    FROM json_each(observe_interval_frames.payload, '$.series') s GROUP BY 1, 2)))) FROM observe_interval_frames"""

## Create external event retention table.
export const RETENTION_CREATE = r"""CREATE TABLE observe_external_retention (
    service TEXT PRIMARY KEY,
    events INTEGER NOT NULL CHECK (events >= 0),
    payload_bytes INTEGER NOT NULL CHECK (payload_bytes >= 0),
    removed_through INTEGER NOT NULL
  ) WITHOUT ROWID"""

## Backfill external retention counters from raw events.
export const RETENTION_BACKFILL = r"""INSERT INTO observe_external_retention (service, events, payload_bytes, removed_through) SELECT service, COUNT(*), SUM(LENGTH(CAST(payload AS BLOB))), 0 FROM observe_external_events GROUP BY service"""

## Create projection insert trigger.
export const PROJECTION_INSERT_TRIGGER = r"""CREATE TRIGGER observe_projection_insert AFTER INSERT ON observe_external_events BEGIN INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status) VALUES (NEW.service, NEW.event_at, NEW.event_id, json_extract(NEW.payload, '$.operation'), json_extract(NEW.payload, '$.outcome'), json_extract(NEW.payload, '$.durationMs'), COALESCE(CASE WHEN json_type(NEW.payload, '$.work.http_status') = 'integer' AND json_extract(NEW.payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(NEW.payload, '$.work.http_status') END, 0)); END"""

## Create projection delete trigger.
export const PROJECTION_DELETE_TRIGGER = r"""CREATE TRIGGER observe_projection_delete AFTER DELETE ON observe_external_events BEGIN DELETE FROM observe_application_projection WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id; END"""

## Create raw event immutability trigger.
export const EXTERNAL_IMMUTABLE_TRIGGER = r"""CREATE TRIGGER observe_external_immutable BEFORE UPDATE ON observe_external_events BEGIN SELECT RAISE(ABORT, 'external events are immutable'); END"""

## Create rollup insert trigger.
export const ROLLUP_INSERT_TRIGGER = r"""CREATE TRIGGER observe_rollup_insert AFTER INSERT ON observe_application_projection WHEN NOT EXISTS (SELECT 1 FROM stats_maintenance WHERE state = 'importing') BEGIN INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT NEW.service, 1000, (NEW.event_at - ((NEW.event_at % 1000 + 1000) % 1000)), NEW.operation IS NOT NULL, COALESCE(NEW.operation, ''), 1 AS events, NEW.outcome <> 'ok' AS failed, NEW.outcome = 'cancelled' AS cancelled, NULLIF(NEW.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, NEW.duration_ms AS duration_ms_sum, NEW.duration_ms AS duration_ms_max, NEW.event_at AS first_at_ms, NEW.event_at AS last_at_ms WHERE true ON CONFLICT DO UPDATE SET events = CASE WHEN events IS NULL THEN excluded.events WHEN excluded.events IS NULL THEN events ELSE events + excluded.events END, failed = CASE WHEN failed IS NULL THEN excluded.failed WHEN excluded.failed IS NULL THEN failed ELSE failed + excluded.failed END, cancelled = CASE WHEN cancelled IS NULL THEN excluded.cancelled WHEN excluded.cancelled IS NULL THEN cancelled ELSE cancelled + excluded.cancelled END, requests = CASE WHEN requests IS NULL THEN excluded.requests WHEN excluded.requests IS NULL THEN requests ELSE requests + excluded.requests END, request_duration_ms_sum = CASE WHEN request_duration_ms_sum IS NULL THEN excluded.request_duration_ms_sum WHEN excluded.request_duration_ms_sum IS NULL THEN request_duration_ms_sum ELSE request_duration_ms_sum + excluded.request_duration_ms_sum END, request_duration_ms_max = CASE WHEN request_duration_ms_max IS NULL THEN excluded.request_duration_ms_max WHEN excluded.request_duration_ms_max IS NULL THEN request_duration_ms_max ELSE MAX(request_duration_ms_max, excluded.request_duration_ms_max) END, status2xx = CASE WHEN status2xx IS NULL THEN excluded.status2xx WHEN excluded.status2xx IS NULL THEN status2xx ELSE status2xx + excluded.status2xx END, status3xx = CASE WHEN status3xx IS NULL THEN excluded.status3xx WHEN excluded.status3xx IS NULL THEN status3xx ELSE status3xx + excluded.status3xx END, status4xx = CASE WHEN status4xx IS NULL THEN excluded.status4xx WHEN excluded.status4xx IS NULL THEN status4xx ELSE status4xx + excluded.status4xx END, status5xx = CASE WHEN status5xx IS NULL THEN excluded.status5xx WHEN excluded.status5xx IS NULL THEN status5xx ELSE status5xx + excluded.status5xx END, duration_ms_sum = CASE WHEN duration_ms_sum IS NULL THEN excluded.duration_ms_sum WHEN excluded.duration_ms_sum IS NULL THEN duration_ms_sum ELSE duration_ms_sum + excluded.duration_ms_sum END, duration_ms_max = CASE WHEN duration_ms_max IS NULL THEN excluded.duration_ms_max WHEN excluded.duration_ms_max IS NULL THEN duration_ms_max ELSE MAX(duration_ms_max, excluded.duration_ms_max) END, first_at_ms = CASE WHEN first_at_ms IS NULL THEN excluded.first_at_ms WHEN excluded.first_at_ms IS NULL THEN first_at_ms ELSE MIN(first_at_ms, excluded.first_at_ms) END, last_at_ms = CASE WHEN last_at_ms IS NULL THEN excluded.last_at_ms WHEN excluded.last_at_ms IS NULL THEN last_at_ms ELSE MAX(last_at_ms, excluded.last_at_ms) END; INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT NEW.service, 60000, (NEW.event_at - ((NEW.event_at % 60000 + 60000) % 60000)), NEW.operation IS NOT NULL, COALESCE(NEW.operation, ''), 1 AS events, NEW.outcome <> 'ok' AS failed, NEW.outcome = 'cancelled' AS cancelled, NULLIF(NEW.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, NEW.duration_ms AS duration_ms_sum, NEW.duration_ms AS duration_ms_max, NEW.event_at AS first_at_ms, NEW.event_at AS last_at_ms WHERE true ON CONFLICT DO UPDATE SET events = CASE WHEN events IS NULL THEN excluded.events WHEN excluded.events IS NULL THEN events ELSE events + excluded.events END, failed = CASE WHEN failed IS NULL THEN excluded.failed WHEN excluded.failed IS NULL THEN failed ELSE failed + excluded.failed END, cancelled = CASE WHEN cancelled IS NULL THEN excluded.cancelled WHEN excluded.cancelled IS NULL THEN cancelled ELSE cancelled + excluded.cancelled END, requests = CASE WHEN requests IS NULL THEN excluded.requests WHEN excluded.requests IS NULL THEN requests ELSE requests + excluded.requests END, request_duration_ms_sum = CASE WHEN request_duration_ms_sum IS NULL THEN excluded.request_duration_ms_sum WHEN excluded.request_duration_ms_sum IS NULL THEN request_duration_ms_sum ELSE request_duration_ms_sum + excluded.request_duration_ms_sum END, request_duration_ms_max = CASE WHEN request_duration_ms_max IS NULL THEN excluded.request_duration_ms_max WHEN excluded.request_duration_ms_max IS NULL THEN request_duration_ms_max ELSE MAX(request_duration_ms_max, excluded.request_duration_ms_max) END, status2xx = CASE WHEN status2xx IS NULL THEN excluded.status2xx WHEN excluded.status2xx IS NULL THEN status2xx ELSE status2xx + excluded.status2xx END, status3xx = CASE WHEN status3xx IS NULL THEN excluded.status3xx WHEN excluded.status3xx IS NULL THEN status3xx ELSE status3xx + excluded.status3xx END, status4xx = CASE WHEN status4xx IS NULL THEN excluded.status4xx WHEN excluded.status4xx IS NULL THEN status4xx ELSE status4xx + excluded.status4xx END, status5xx = CASE WHEN status5xx IS NULL THEN excluded.status5xx WHEN excluded.status5xx IS NULL THEN status5xx ELSE status5xx + excluded.status5xx END, duration_ms_sum = CASE WHEN duration_ms_sum IS NULL THEN excluded.duration_ms_sum WHEN excluded.duration_ms_sum IS NULL THEN duration_ms_sum ELSE duration_ms_sum + excluded.duration_ms_sum END, duration_ms_max = CASE WHEN duration_ms_max IS NULL THEN excluded.duration_ms_max WHEN excluded.duration_ms_max IS NULL THEN duration_ms_max ELSE MAX(duration_ms_max, excluded.duration_ms_max) END, first_at_ms = CASE WHEN first_at_ms IS NULL THEN excluded.first_at_ms WHEN excluded.first_at_ms IS NULL THEN first_at_ms ELSE MIN(first_at_ms, excluded.first_at_ms) END, last_at_ms = CASE WHEN last_at_ms IS NULL THEN excluded.last_at_ms WHEN excluded.last_at_ms IS NULL THEN last_at_ms ELSE MAX(last_at_ms, excluded.last_at_ms) END; END"""

## Create rollup delete trigger.
export const ROLLUP_DELETE_TRIGGER = r"""CREATE TRIGGER observe_rollup_delete AFTER DELETE ON observe_application_projection BEGIN DELETE FROM observe_application_rollups WHERE service = OLD.service AND resolution = 1000 AND bucket = (OLD.event_at - ((OLD.event_at % 1000 + 1000) % 1000)) AND operation_present = (OLD.operation IS NOT NULL) AND operation = COALESCE(OLD.operation, ''); END"""

## Create retention insert trigger.
export const RETENTION_INSERT_TRIGGER = r"""CREATE TRIGGER observe_retention_insert AFTER INSERT ON observe_external_events WHEN NOT EXISTS (SELECT 1 FROM stats_maintenance WHERE state = 'importing') BEGIN
    INSERT INTO observe_external_retention (service, events, payload_bytes, removed_through) VALUES (NEW.service, 1, LENGTH(CAST(NEW.payload AS BLOB)), 0)
    ON CONFLICT (service) DO UPDATE SET events = events + 1, payload_bytes = payload_bytes + excluded.payload_bytes; END"""

## Create retention delete trigger.
export const RETENTION_DELETE_TRIGGER = r"""CREATE TRIGGER observe_retention_delete AFTER DELETE ON observe_external_events BEGIN
    UPDATE observe_external_retention SET events = events - 1, payload_bytes = payload_bytes - LENGTH(CAST(OLD.payload AS BLOB)), removed_through = MAX(removed_through, OLD.event_at) WHERE service = OLD.service; END"""

## Drop retired covering index.
export const DROP_COVERING_INDEX = r"""DROP INDEX IF EXISTS observe_external_events_covering"""

## Backfill event evidence from existing raw events.
export const EVIDENCE_BACKFILL = r"""INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at)
        SELECT service, COALESCE(json_extract(payload, '$.delivery.id'), '') AS producer_id,
          MAX(CASE WHEN json_extract(payload, '$.delivery.id') IS NOT NULL AND json_extract(payload, '$.delivery.sampledOut') IS NOT NULL THEN 1 ELSE 0 END) AS sampled_out,
          MIN(event_at), MAX(event_at), MAX(received_at)
        FROM observe_external_events GROUP BY service, producer_id"""

## Create event evidence insert trigger.
export const EVIDENCE_INSERT_TRIGGER = r"""CREATE TRIGGER IF NOT EXISTS observe_event_evidence_insert AFTER INSERT ON observe_external_events
      WHEN NOT EXISTS (SELECT 1 FROM stats_maintenance WHERE state = 'importing')
      BEGIN
        INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at)
        VALUES (
          NEW.service,
          COALESCE(json_extract(NEW.payload, '$.delivery.id'), ''),
          CASE WHEN json_extract(NEW.payload, '$.delivery.id') IS NOT NULL AND json_extract(NEW.payload, '$.delivery.sampledOut') IS NOT NULL THEN 1 ELSE 0 END,
          NEW.event_at, NEW.event_at, NEW.received_at
        )
        ON CONFLICT (service, producer_id) DO UPDATE SET
          sampled_out = MAX(sampled_out, excluded.sampled_out),
          first_event_at = MIN(first_event_at, excluded.first_event_at),
          last_event_at = MAX(last_event_at, excluded.last_event_at),
          last_received_at = MAX(last_received_at, excluded.last_received_at);
      END"""

## Drop frame digest insert trigger.
export const DROP_FRAME_DIGEST_INSERT = r"""DROP TRIGGER IF EXISTS observe_frame_digest_insert"""

## Drop frame digest delete trigger.
export const DROP_FRAME_DIGEST_DELETE = r"""DROP TRIGGER IF EXISTS observe_frame_digest_delete"""

## Drop frame digest table.
export const DROP_FRAME_DIGESTS = r"""DROP TABLE IF EXISTS observe_frame_digests"""

## Replaced triggers dropped when creating retention state.
export const DROP_RETENTION_TRIGGERS = r"""DROP TRIGGER IF EXISTS observe_projection_insert"""
