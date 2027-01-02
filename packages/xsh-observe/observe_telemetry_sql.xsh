##! Summary and operation SQL captured from the Node observe reference.


## Combined issue count and removal floor query taking the retention cutoff and service.
export const SUMMARY_STATE_SQL = r"""SELECT (SELECT COUNT(*) AS n FROM observe_issues i WHERE i.state = 'open' AND i.occurrence_total IS NOT 0 AND COALESCE(i.last_seen_at, (SELECT MAX(o.observed_at) FROM observe_occurrences o WHERE o.fingerprint = i.fingerprint AND o.propagated = 0), 0) > ?) AS openIssues, (SELECT removed_through FROM observe_external_retention WHERE service = ?) AS removedThrough"""

## Materialized summary buckets and top operations query.
export const SUMMARY_SQL = r"""SELECT * FROM (WITH ranges AS MATERIALIZED (
      SELECT json_extract(value, '$[0]') AS resolution, json_extract(value, '$[1]') AS lo, json_extract(value, '$[2]') AS hi, json_extract(value, '$[3]') AS atMs FROM json_each(?)
    ), events AS MATERIALIZED (SELECT r.atMs, CASE WHEN v.operation_present = 1 THEN v.operation END AS operation, v.events, v.failed, v.cancelled, v.requests, v.request_duration_ms_sum, v.request_duration_ms_max, v.status2xx, v.status3xx, v.status4xx, v.status5xx, v.duration_ms_sum, v.duration_ms_max, v.first_at_ms, v.last_at_ms
      FROM ranges r CROSS JOIN observe_application_rollups v WHERE r.resolution IN (1000, 60000) AND v.service = ? AND v.resolution = r.resolution AND v.bucket >= r.lo AND v.bucket < r.hi
      UNION ALL
      SELECT r.atMs, p.operation, 1 AS events, p.outcome <> 'ok' AS failed, p.outcome = 'cancelled' AS cancelled, NULLIF(p.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, p.duration_ms AS duration_ms_sum, p.duration_ms AS duration_ms_max, p.event_at AS first_at_ms, p.event_at AS last_at_ms FROM ranges r CROSS JOIN observe_application_projection p WHERE r.resolution = 0 AND p.service = ? AND p.event_at >= r.lo AND p.event_at < r.hi), buckets AS (
      SELECT 0 AS kind, atMs, NULL AS operation, SUM(events.events) AS events, SUM(events.failed) AS failed, SUM(events.cancelled) AS cancelled, SUM(events.requests) AS requests, SUM(events.request_duration_ms_sum) AS requestDurationMsSum, MAX(events.request_duration_ms_max) AS requestDurationMsMax, SUM(events.status2xx) AS status2xx, SUM(events.status3xx) AS status3xx, SUM(events.status4xx) AS status4xx, SUM(events.status5xx) AS status5xx, SUM(events.duration_ms_sum) AS durationMsSum, MAX(events.duration_ms_max) AS durationMsMax, MIN(events.first_at_ms) AS firstAtMs, MAX(events.last_at_ms) AS lastAtMs FROM events GROUP BY atMs
    ), operations AS (
      SELECT 1 AS kind, NULL AS atMs, operation, SUM(events.events) AS events, SUM(events.failed) AS failed, SUM(events.cancelled) AS cancelled, SUM(events.requests) AS requests, SUM(events.request_duration_ms_sum) AS requestDurationMsSum, MAX(events.request_duration_ms_max) AS requestDurationMsMax, SUM(events.status2xx) AS status2xx, SUM(events.status3xx) AS status3xx, SUM(events.status4xx) AS status4xx, SUM(events.status5xx) AS status5xx, SUM(events.duration_ms_sum) AS durationMsSum, MAX(events.duration_ms_max) AS durationMsMax, MIN(events.first_at_ms) AS firstAtMs, MAX(events.last_at_ms) AS lastAtMs FROM events GROUP BY operation ORDER BY events DESC, operation LIMIT 21
    ) SELECT * FROM buckets UNION ALL SELECT * FROM operations) ORDER BY kind, atMs, events DESC, operation"""

## Per-operation aggregate query.
export const OPERATIONS_SQL = r"""SELECT * FROM (WITH ranges AS MATERIALIZED (
      SELECT json_extract(value, '$[0]') AS resolution, json_extract(value, '$[1]') AS lo, json_extract(value, '$[2]') AS hi, json_extract(value, '$[3]') AS atMs FROM json_each(?)
    ) SELECT operation, SUM(events.events) AS events, SUM(events.failed) AS failed, SUM(events.duration_ms_sum) AS durationMsSum, MAX(events.duration_ms_max) AS durationMsMax, MIN(events.first_at_ms) AS firstAtMs, MAX(events.last_at_ms) AS lastAtMs FROM (SELECT r.atMs, CASE WHEN v.operation_present = 1 THEN v.operation END AS operation, v.events, v.failed, v.cancelled, v.requests, v.request_duration_ms_sum, v.request_duration_ms_max, v.status2xx, v.status3xx, v.status4xx, v.status5xx, v.duration_ms_sum, v.duration_ms_max, v.first_at_ms, v.last_at_ms
      FROM ranges r CROSS JOIN observe_application_rollups v WHERE r.resolution IN (1000, 60000) AND v.service = ? AND v.resolution = r.resolution AND v.bucket >= r.lo AND v.bucket < r.hi
      UNION ALL
      SELECT r.atMs, p.operation, 1 AS events, p.outcome <> 'ok' AS failed, p.outcome = 'cancelled' AS cancelled, NULLIF(p.http_status, 0) IS NOT NULL AS requests, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_sum, CASE WHEN NULLIF(p.http_status, 0) IS NOT NULL THEN p.duration_ms ELSE 0 END AS request_duration_ms_max, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 200 AND 299 THEN 1 ELSE 0 END AS status2xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 300 AND 399 THEN 1 ELSE 0 END AS status3xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 400 AND 499 THEN 1 ELSE 0 END AS status4xx, CASE WHEN NULLIF(p.http_status, 0) BETWEEN 500 AND 599 THEN 1 ELSE 0 END AS status5xx, p.duration_ms AS duration_ms_sum, p.duration_ms AS duration_ms_max, p.event_at AS first_at_ms, p.event_at AS last_at_ms FROM ranges r CROSS JOIN observe_application_projection p WHERE r.resolution = 0 AND p.service = ? AND p.event_at >= r.lo AND p.event_at < r.hi) events GROUP BY operation) ORDER BY events DESC, operation"""

## Event delivery evidence query.
export const FRAME_EVENT_EVIDENCE_SQL = r"""SELECT producer_id AS producer, sampled_out AS sampled
  FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ? ORDER BY producer_id"""

## Requested-window frame overlap probe.
export const FRAME_OVERLAP_SQL = r"""SELECT 1 FROM observe_frame_digests WHERE service = ? AND to_ms > ? AND from_ms < ? LIMIT 1"""
