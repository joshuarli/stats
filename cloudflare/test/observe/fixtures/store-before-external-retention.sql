CREATE TABLE observe_application_projection (
  service TEXT NOT NULL,
  event_at INTEGER NOT NULL,
  event_id TEXT NOT NULL,
  operation TEXT,
  outcome TEXT,
  duration_ms INTEGER,
  http_status INTEGER NOT NULL,
  PRIMARY KEY (service, event_at, event_id)
  ) WITHOUT ROWID;
CREATE TABLE observe_application_rollups (
  service TEXT NOT NULL, resolution INTEGER NOT NULL CHECK (resolution IN (1000, 60000)),
  bucket INTEGER NOT NULL, operation_present INTEGER NOT NULL CHECK (operation_present IN (0, 1)),
  operation TEXT NOT NULL, events INTEGER NOT NULL CHECK (events > 0), failed INTEGER, cancelled INTEGER, requests INTEGER, request_duration_ms_sum INTEGER, request_duration_ms_max INTEGER, status2xx INTEGER, status3xx INTEGER, status4xx INTEGER, status5xx INTEGER, duration_ms_sum INTEGER, duration_ms_max INTEGER, first_at_ms INTEGER, last_at_ms INTEGER,
  CHECK (operation_present = 1 OR operation = ''), CHECK (bucket % resolution = 0),
  PRIMARY KEY (service, resolution, bucket, operation_present, operation)
  ) WITHOUT ROWID;
CREATE TABLE observe_applied_flushes (
  flush_id TEXT PRIMARY KEY,
  applied_at INTEGER NOT NULL
  ) WITHOUT ROWID;
CREATE TABLE observe_artifacts (
  version TEXT NOT NULL,
  file TEXT NOT NULL,
  digest TEXT NOT NULL,
  map TEXT NOT NULL,
  uploaded_at INTEGER NOT NULL,
  PRIMARY KEY (version, file)
  );
CREATE TABLE observe_counts (
  bucket_at INTEGER PRIMARY KEY,
  untraced INTEGER NOT NULL,
  flushes INTEGER NOT NULL,
  entries TEXT NOT NULL CHECK (json_valid(entries))
  ) WITHOUT ROWID;
CREATE TABLE observe_external_events (
  service TEXT NOT NULL,
  event_id TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  event_at INTEGER NOT NULL,
  provenance TEXT NOT NULL CHECK (provenance = 'application'),
  payload TEXT NOT NULL,
  PRIMARY KEY (service, event_id)
  ) WITHOUT ROWID;
CREATE TABLE observe_health_events (
  bucket_at INTEGER NOT NULL,
  counter TEXT NOT NULL CHECK (counter IN ('duplicate', 'conflict', 'expired', 'future', 'rejected', 'issue_capacity', 'evicted')),
  reason TEXT NOT NULL,
  count INTEGER NOT NULL,
  example TEXT,
  PRIMARY KEY (bucket_at, counter, reason)
  ) WITHOUT ROWID;
CREATE TABLE observe_ingest_windows (
  service TEXT NOT NULL,
  window_start INTEGER NOT NULL,
  count INTEGER NOT NULL,
  PRIMARY KEY (service, window_start)
  ) WITHOUT ROWID;
CREATE TABLE observe_invocations (
  key TEXT PRIMARY KEY,
  digest TEXT NOT NULL,
  observed_at INTEGER NOT NULL,
  event_at INTEGER NOT NULL,
  trace_id TEXT,
  stage TEXT NOT NULL CHECK (stage IN ('worker', 'object')),
  kind TEXT NOT NULL CHECK (kind IN ('fetch', 'rpc', 'alarm', 'scheduled')),
  label TEXT NOT NULL,
  object_id TEXT,
  version TEXT,
  status INTEGER,
  outcome TEXT NOT NULL,
  failed INTEGER NOT NULL CHECK (failed IN (0, 1)),
  cpu_ms INTEGER NOT NULL,
  wall_ms INTEGER NOT NULL,
  error_count INTEGER NOT NULL
  ) WITHOUT ROWID;
CREATE TABLE observe_issues (
  fingerprint TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  operation TEXT,
  frame TEXT,
  state TEXT NOT NULL CHECK (state IN ('open', 'resolved')),
  state_at INTEGER NOT NULL
  , resolved_at INTEGER) WITHOUT ROWID;
CREATE TABLE observe_occurrences (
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
  );
CREATE TABLE observe_operations (
  bucket_at INTEGER NOT NULL,
  version TEXT NOT NULL,
  operation TEXT NOT NULL CHECK (operation IN ('host.ingest', 'host.history', 'project.history', 'collector.record', 'cleanup.retention', 'deployments.poll')),
  workload_class TEXT NOT NULL,
  count INTEGER NOT NULL,
  lag_count INTEGER NOT NULL DEFAULT 0,
  lag_ms_max INTEGER NOT NULL DEFAULT 0,
  lag_ms_sum INTEGER NOT NULL DEFAULT 0,
  failed INTEGER NOT NULL,
  cpu_ms_sum INTEGER NOT NULL,
  wall_ms_sum INTEGER NOT NULL,
  rows_read INTEGER NOT NULL,
  rows_written INTEGER NOT NULL,
  statements INTEGER NOT NULL,
  received INTEGER NOT NULL DEFAULT 0,
  persisted INTEGER NOT NULL DEFAULT 0,
  duplicate INTEGER NOT NULL DEFAULT 0,
  rejected_invalid_sample INTEGER NOT NULL DEFAULT 0,
  rejected_too_old INTEGER NOT NULL DEFAULT 0,
  rejected_conflict INTEGER NOT NULL DEFAULT 0,
  input_bytes INTEGER NOT NULL DEFAULT 0,
  points INTEGER NOT NULL DEFAULT 0,
  cells INTEGER NOT NULL DEFAULT 0,
  output_bytes INTEGER NOT NULL DEFAULT 0,
  cache_hit_304 INTEGER NOT NULL DEFAULT 0,
  cache_rebuilt INTEGER NOT NULL DEFAULT 0,
  runs INTEGER NOT NULL DEFAULT 0,
  metric_rows INTEGER NOT NULL DEFAULT 0,
  hour_rollups INTEGER NOT NULL DEFAULT 0,
  upstream_queries INTEGER NOT NULL DEFAULT 0,
  expired INTEGER NOT NULL DEFAULT 0,
  backlog_remaining INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (bucket_at, version, operation, workload_class)
  ) WITHOUT ROWID;
CREATE TABLE observe_outcomes (
  bucket_at INTEGER NOT NULL,
  version TEXT NOT NULL,
  stage TEXT NOT NULL CHECK (stage IN ('worker', 'object', 'unknown')),
  outcome TEXT NOT NULL CHECK (outcome IN ('excluded-status:401', 'excluded-status:403', 'excluded-status:404', 'excluded-route', 'rejected-invalid', 'unknown-service')),
  route TEXT NOT NULL,
  count INTEGER NOT NULL,
  lag_count INTEGER NOT NULL,
  lag_ms_max INTEGER NOT NULL,
  lag_ms_sum INTEGER NOT NULL,
  filter_revision INTEGER NOT NULL,
  PRIMARY KEY (bucket_at, version, stage, outcome, route)
  ) WITHOUT ROWID;
CREATE TABLE observe_profile (
  id INTEGER PRIMARY KEY,
  observed_at INTEGER NOT NULL,
  operation TEXT NOT NULL,
  stage TEXT NOT NULL CHECK (stage IN ('worker', 'object')),
  failed INTEGER NOT NULL CHECK (failed IN (0, 1)),
  cpu_ms INTEGER NOT NULL,
  wall_ms INTEGER NOT NULL,
  rows_read INTEGER NOT NULL,
  rows_written INTEGER NOT NULL,
  statements INTEGER NOT NULL,
  r2_class_a INTEGER NOT NULL,
  r2_class_b INTEGER NOT NULL
  );
CREATE TABLE observe_rollout_shares (
  rollout_id TEXT NOT NULL,
  version TEXT NOT NULL,
  percent REAL NOT NULL,
  PRIMARY KEY (rollout_id, version)
  ) WITHOUT ROWID;
CREATE TABLE observe_rollouts (
  id TEXT PRIMARY KEY,
  digest TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  source TEXT NOT NULL,
  message TEXT
  ) WITHOUT ROWID;
CREATE TABLE observe_version_labels (
  version TEXT PRIMARY KEY,
  label TEXT,
  message TEXT,
  updated_at INTEGER NOT NULL
  ) WITHOUT ROWID;
CREATE TABLE observe_write_cost (
  bucket_at INTEGER NOT NULL,
  phase TEXT NOT NULL CHECK (phase IN ('ingest', 'cleanup')),
  runs INTEGER NOT NULL,
  invocations INTEGER NOT NULL,
  rows_written INTEGER NOT NULL,
  PRIMARY KEY (bucket_at, phase)
  ) WITHOUT ROWID;
CREATE VIEW observe_count_entries AS
  SELECT c.bucket_at AS bucket_at,
  json_extract(e.value, '$.version') AS version,
  json_extract(e.value, '$.stage') AS stage,
  json_extract(e.value, '$.outcome') AS outcome,
  json_extract(e.value, '$.route') AS route,
  json_extract(e.value, '$.operation') AS operation,
  json_extract(e.value, '$.kept') AS kept,
  json_extract(e.value, '$.sampledOut') AS sampled_out,
  json_extract(e.value, '$.cpuMsSum') AS cpu_ms_sum,
  json_extract(e.value, '$.wallMsSum') AS wall_ms_sum,
  COALESCE(json_extract(e.value, '$.rowAccounts'), 0) AS row_accounts,
  COALESCE(json_extract(e.value, '$.rowsRead'), 0) AS rows_read,
  COALESCE(json_extract(e.value, '$.rowsWritten'), 0) AS rows_written,
  COALESCE(json_extract(e.value, '$.statements'), 0) AS statements,
  COALESCE(json_extract(e.value, '$.workLagCount'), 0) AS work_lag_count,
  COALESCE(json_extract(e.value, '$.workLagMsMax'), 0) AS work_lag_ms_max,
  COALESCE(json_extract(e.value, '$.workLagMsSum'), 0) AS work_lag_ms_sum
  FROM observe_counts c, json_each(c.entries) e;
CREATE INDEX observe_external_events_covering ON observe_external_events (service, event_at, json_extract(payload, '$.operation'), json_extract(payload, '$.outcome'), json_extract(payload, '$.durationMs'), CASE WHEN json_type(payload, '$.work.http_status') = 'integer' AND json_extract(payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(payload, '$.work.http_status') END, payload);
CREATE INDEX observe_external_events_event_at ON observe_external_events (event_at);
CREATE INDEX observe_external_events_received_at ON observe_external_events (received_at);
CREATE INDEX observe_external_events_time ON observe_external_events (service, event_at);
CREATE INDEX observe_invocations_time ON observe_invocations (observed_at);
CREATE INDEX observe_invocations_trace ON observe_invocations (trace_id) WHERE trace_id IS NOT NULL;
CREATE INDEX observe_occurrences_issue ON observe_occurrences (fingerprint, observed_at);
CREATE INDEX observe_occurrences_time ON observe_occurrences (observed_at);
CREATE INDEX observe_occurrences_trace ON observe_occurrences (trace_id) WHERE trace_id IS NOT NULL;
CREATE INDEX observe_profile_time ON observe_profile (observed_at);
CREATE INDEX observe_rollouts_time ON observe_rollouts (at_ms);
CREATE TRIGGER observe_projection_delete AFTER DELETE ON observe_external_events BEGIN DELETE FROM observe_application_projection WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id; END;
CREATE TRIGGER observe_projection_insert AFTER INSERT ON observe_external_events BEGIN INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status) VALUES (NEW.service, NEW.event_at, NEW.event_id, json_extract(NEW.payload, '$.operation'), json_extract(NEW.payload, '$.outcome'), json_extract(NEW.payload, '$.durationMs'), COALESCE(CASE WHEN json_type(NEW.payload, '$.work.http_status') = 'integer' AND json_extract(NEW.payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(NEW.payload, '$.work.http_status') END, 0)); END;
CREATE TRIGGER observe_projection_update AFTER UPDATE ON observe_external_events BEGIN DELETE FROM observe_application_projection WHERE service = OLD.service AND event_at = OLD.event_at AND event_id = OLD.event_id; INSERT INTO observe_application_projection (service, event_at, event_id, operation, outcome, duration_ms, http_status) VALUES (NEW.service, NEW.event_at, NEW.event_id, json_extract(NEW.payload, '$.operation'), json_extract(NEW.payload, '$.outcome'), json_extract(NEW.payload, '$.durationMs'), COALESCE(CASE WHEN json_type(NEW.payload, '$.work.http_status') = 'integer' AND json_extract(NEW.payload, '$.work.http_status') BETWEEN 100 AND 599 THEN json_extract(NEW.payload, '$.work.http_status') END, 0)); END;
CREATE TRIGGER observe_rollup_delete AFTER DELETE ON observe_application_projection BEGIN DELETE FROM observe_application_rollups WHERE service = OLD.service AND resolution = 1000 AND bucket = (OLD.event_at - ((OLD.event_at % 1000 + 1000) % 1000)) AND operation_present = (OLD.operation IS NOT NULL) AND operation = COALESCE(OLD.operation, '');
  INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT service, 1000, (event_at - ((event_at % 1000 + 1000) % 1000)), operation IS NOT NULL, COALESCE(operation, ''), SUM(v.events) AS events, SUM(v.failed) AS failed, SUM(v.cancelled) AS cancelled, SUM(v.requests) AS requests, SUM(v.request_duration_ms_sum) AS requestDurationMsSum, MAX(v.request_duration_ms_max) AS requestDurationMsMax, SUM(v.status2xx) AS status2xx, SUM(v.status3xx) AS status3xx, SUM(v.status4xx) AS status4xx, SUM(v.status5xx) AS status5xx, SUM(v.duration_ms_sum) AS durationMsSum, MAX(v.duration_ms_max) AS durationMsMax, MIN(v.first_at_ms) AS firstAtMs, MAX(v.last_at_ms) AS lastAtMs FROM (SELECT p.*, 1 AS events, p.outcome <> 'ok' AS failed, p.outcome = 'cancelled' AS cancelled, NULLIF(p.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, p.duration_ms AS duration_ms_sum, p.duration_ms AS duration_ms_max, p.event_at AS first_at_ms, p.event_at AS last_at_ms FROM observe_application_projection p WHERE p.service = OLD.service AND p.event_at >= (OLD.event_at - ((OLD.event_at % 1000 + 1000) % 1000)) AND p.event_at < (OLD.event_at - ((OLD.event_at % 1000 + 1000) % 1000)) + 1000 AND p.operation IS OLD.operation) v GROUP BY service, operation; DELETE FROM observe_application_rollups WHERE service = OLD.service AND resolution = 60000 AND bucket = (OLD.event_at - ((OLD.event_at % 60000 + 60000) % 60000)) AND operation_present = (OLD.operation IS NOT NULL) AND operation = COALESCE(OLD.operation, '');
  INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT service, 60000, (bucket - ((bucket % 60000 + 60000) % 60000)), operation_present, operation, SUM(v.events) AS events, SUM(v.failed) AS failed, SUM(v.cancelled) AS cancelled, SUM(v.requests) AS requests, SUM(v.request_duration_ms_sum) AS requestDurationMsSum, MAX(v.request_duration_ms_max) AS requestDurationMsMax, SUM(v.status2xx) AS status2xx, SUM(v.status3xx) AS status3xx, SUM(v.status4xx) AS status4xx, SUM(v.status5xx) AS status5xx, SUM(v.duration_ms_sum) AS durationMsSum, MAX(v.duration_ms_max) AS durationMsMax, MIN(v.first_at_ms) AS firstAtMs, MAX(v.last_at_ms) AS lastAtMs FROM observe_application_rollups v WHERE service = OLD.service AND resolution = 1000 AND bucket >= (OLD.event_at - ((OLD.event_at % 60000 + 60000) % 60000)) AND bucket < (OLD.event_at - ((OLD.event_at % 60000 + 60000) % 60000)) + 60000 AND operation_present = (OLD.operation IS NOT NULL) AND operation = COALESCE(OLD.operation, '') GROUP BY service, operation_present, operation; END;
CREATE TRIGGER observe_rollup_insert AFTER INSERT ON observe_application_projection BEGIN INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT NEW.service, 1000, (NEW.event_at - ((NEW.event_at % 1000 + 1000) % 1000)), NEW.operation IS NOT NULL, COALESCE(NEW.operation, ''), 1 AS events, NEW.outcome <> 'ok' AS failed, NEW.outcome = 'cancelled' AS cancelled, NULLIF(NEW.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, NEW.duration_ms AS duration_ms_sum, NEW.duration_ms AS duration_ms_max, NEW.event_at AS first_at_ms, NEW.event_at AS last_at_ms WHERE true ON CONFLICT DO UPDATE SET events = CASE WHEN events IS NULL THEN excluded.events WHEN excluded.events IS NULL THEN events ELSE events + excluded.events END, failed = CASE WHEN failed IS NULL THEN excluded.failed WHEN excluded.failed IS NULL THEN failed ELSE failed + excluded.failed END, cancelled = CASE WHEN cancelled IS NULL THEN excluded.cancelled WHEN excluded.cancelled IS NULL THEN cancelled ELSE cancelled + excluded.cancelled END, requests = CASE WHEN requests IS NULL THEN excluded.requests WHEN excluded.requests IS NULL THEN requests ELSE requests + excluded.requests END, request_duration_ms_sum = CASE WHEN request_duration_ms_sum IS NULL THEN excluded.request_duration_ms_sum WHEN excluded.request_duration_ms_sum IS NULL THEN request_duration_ms_sum ELSE request_duration_ms_sum + excluded.request_duration_ms_sum END, request_duration_ms_max = CASE WHEN request_duration_ms_max IS NULL THEN excluded.request_duration_ms_max WHEN excluded.request_duration_ms_max IS NULL THEN request_duration_ms_max ELSE MAX(request_duration_ms_max, excluded.request_duration_ms_max) END, status2xx = CASE WHEN status2xx IS NULL THEN excluded.status2xx WHEN excluded.status2xx IS NULL THEN status2xx ELSE status2xx + excluded.status2xx END, status3xx = CASE WHEN status3xx IS NULL THEN excluded.status3xx WHEN excluded.status3xx IS NULL THEN status3xx ELSE status3xx + excluded.status3xx END, status4xx = CASE WHEN status4xx IS NULL THEN excluded.status4xx WHEN excluded.status4xx IS NULL THEN status4xx ELSE status4xx + excluded.status4xx END, status5xx = CASE WHEN status5xx IS NULL THEN excluded.status5xx WHEN excluded.status5xx IS NULL THEN status5xx ELSE status5xx + excluded.status5xx END, duration_ms_sum = CASE WHEN duration_ms_sum IS NULL THEN excluded.duration_ms_sum WHEN excluded.duration_ms_sum IS NULL THEN duration_ms_sum ELSE duration_ms_sum + excluded.duration_ms_sum END, duration_ms_max = CASE WHEN duration_ms_max IS NULL THEN excluded.duration_ms_max WHEN excluded.duration_ms_max IS NULL THEN duration_ms_max ELSE MAX(duration_ms_max, excluded.duration_ms_max) END, first_at_ms = CASE WHEN first_at_ms IS NULL THEN excluded.first_at_ms WHEN excluded.first_at_ms IS NULL THEN first_at_ms ELSE MIN(first_at_ms, excluded.first_at_ms) END, last_at_ms = CASE WHEN last_at_ms IS NULL THEN excluded.last_at_ms WHEN excluded.last_at_ms IS NULL THEN last_at_ms ELSE MAX(last_at_ms, excluded.last_at_ms) END; INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed, cancelled, requests, request_duration_ms_sum, request_duration_ms_max, status2xx, status3xx, status4xx, status5xx, duration_ms_sum, duration_ms_max, first_at_ms, last_at_ms) SELECT NEW.service, 60000, (NEW.event_at - ((NEW.event_at % 60000 + 60000) % 60000)), NEW.operation IS NOT NULL, COALESCE(NEW.operation, ''), 1 AS events, NEW.outcome <> 'ok' AS failed, NEW.outcome = 'cancelled' AS cancelled, NULLIF(NEW.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(NEW.http_status, 0) IS NOT NULL THEN NEW.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(NEW.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, NEW.duration_ms AS duration_ms_sum, NEW.duration_ms AS duration_ms_max, NEW.event_at AS first_at_ms, NEW.event_at AS last_at_ms WHERE true ON CONFLICT DO UPDATE SET events = CASE WHEN events IS NULL THEN excluded.events WHEN excluded.events IS NULL THEN events ELSE events + excluded.events END, failed = CASE WHEN failed IS NULL THEN excluded.failed WHEN excluded.failed IS NULL THEN failed ELSE failed + excluded.failed END, cancelled = CASE WHEN cancelled IS NULL THEN excluded.cancelled WHEN excluded.cancelled IS NULL THEN cancelled ELSE cancelled + excluded.cancelled END, requests = CASE WHEN requests IS NULL THEN excluded.requests WHEN excluded.requests IS NULL THEN requests ELSE requests + excluded.requests END, request_duration_ms_sum = CASE WHEN request_duration_ms_sum IS NULL THEN excluded.request_duration_ms_sum WHEN excluded.request_duration_ms_sum IS NULL THEN request_duration_ms_sum ELSE request_duration_ms_sum + excluded.request_duration_ms_sum END, request_duration_ms_max = CASE WHEN request_duration_ms_max IS NULL THEN excluded.request_duration_ms_max WHEN excluded.request_duration_ms_max IS NULL THEN request_duration_ms_max ELSE MAX(request_duration_ms_max, excluded.request_duration_ms_max) END, status2xx = CASE WHEN status2xx IS NULL THEN excluded.status2xx WHEN excluded.status2xx IS NULL THEN status2xx ELSE status2xx + excluded.status2xx END, status3xx = CASE WHEN status3xx IS NULL THEN excluded.status3xx WHEN excluded.status3xx IS NULL THEN status3xx ELSE status3xx + excluded.status3xx END, status4xx = CASE WHEN status4xx IS NULL THEN excluded.status4xx WHEN excluded.status4xx IS NULL THEN status4xx ELSE status4xx + excluded.status4xx END, status5xx = CASE WHEN status5xx IS NULL THEN excluded.status5xx WHEN excluded.status5xx IS NULL THEN status5xx ELSE status5xx + excluded.status5xx END, duration_ms_sum = CASE WHEN duration_ms_sum IS NULL THEN excluded.duration_ms_sum WHEN excluded.duration_ms_sum IS NULL THEN duration_ms_sum ELSE duration_ms_sum + excluded.duration_ms_sum END, duration_ms_max = CASE WHEN duration_ms_max IS NULL THEN excluded.duration_ms_max WHEN excluded.duration_ms_max IS NULL THEN duration_ms_max ELSE MAX(duration_ms_max, excluded.duration_ms_max) END, first_at_ms = CASE WHEN first_at_ms IS NULL THEN excluded.first_at_ms WHEN excluded.first_at_ms IS NULL THEN first_at_ms ELSE MIN(first_at_ms, excluded.first_at_ms) END, last_at_ms = CASE WHEN last_at_ms IS NULL THEN excluded.last_at_ms WHEN excluded.last_at_ms IS NULL THEN last_at_ms ELSE MAX(last_at_ms, excluded.last_at_ms) END; END;
