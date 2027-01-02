##! Incident query SQL captured from the Node observe reference.


## Incident query frameCandidates.
export const FRAME_CANDIDATES = r"""SELECT json_extract(s.value, '$[0]') AS operation, SUM(CASE WHEN json_extract(s.value, '$[1]') = 1 THEN 0 ELSE MAX(json_extract(s.value, '$[2]') - COALESCE(json_extract(s.value, '$[5]'), 0), 0) END) AS failures, SUM(CASE WHEN json_extract(s.value, '$[1]') = 1 THEN 0 ELSE MIN(MAX(COALESCE(json_extract(s.value, '$[5]'), 0), 0), json_extract(s.value, '$[2]')) END) AS cancelled FROM observe_frame_digests d, json_each(d.digest, '$[7]') s WHERE d.service = ? AND d.from_ms >= ? AND d.from_ms < ? GROUP BY 1 HAVING failures > 0 OR cancelled > 0 ORDER BY failures DESC, cancelled DESC, operation LIMIT 21"""

## Incident query rollupCandidates.
export const ROLLUP_CANDIDATES = r"""SELECT operation, SUM(CASE WHEN failed > COALESCE(cancelled, 0) THEN failed - COALESCE(cancelled, 0) ELSE 0 END) AS failures, SUM(MIN(MAX(COALESCE(cancelled, 0), 0), events)) AS cancelled FROM observe_application_rollups WHERE service = ? AND resolution = 60000 AND bucket >= ? AND bucket < ? AND operation_present = 1 GROUP BY operation HAVING failures > 0 OR cancelled > 0 ORDER BY failures DESC, cancelled DESC, operation LIMIT 21"""

## Incident query frameHistory.
export const FRAME_HISTORY = r"""SELECT from_ms AS fromMs, digest FROM observe_frame_digests WHERE service = ? AND from_ms >= ? AND from_ms < ? ORDER BY from_ms"""

## Incident query frameBudget.
export const FRAME_BUDGET = r"""SELECT from_ms AS fromMs FROM observe_frame_digests WHERE service = ? AND from_ms < ? ORDER BY from_ms DESC LIMIT 1 OFFSET 15000"""

## Incident query rollupMinutes.
export const ROLLUP_MINUTES = r"""SELECT operation, bucket AS atMs, events, failed, cancelled FROM observe_application_rollups WHERE service = ? AND resolution = 60000 AND bucket >= ? AND bucket < ? AND operation_present = 1 AND operation IN (SELECT value FROM json_each(?)) ORDER BY bucket"""

## Incident query lifetimes.
export const LIFETIMES = r"""SELECT d.producer_id AS id, json_extract(d.digest, '$[0]') AS startedAtMs, json_extract(d.digest, '$[1]') AS final, d.to_ms AS lastReportedMs
    FROM (SELECT producer_id, MAX(sequence) AS sequence, from_ms FROM observe_frame_digests WHERE service = ? AND from_ms >= ? GROUP BY producer_id) newest
    CROSS JOIN observe_frame_digests d ON d.service = ? AND d.from_ms = newest.from_ms AND d.producer_id = newest.producer_id AND d.sequence = newest.sequence"""

## Incident query newestFrame.
export const NEWEST_FRAME = r"""SELECT producer_id AS id, json_extract(digest, '$[0]') AS startedAtMs, json_extract(digest, '$[1]') AS final, to_ms AS lastReportedMs FROM observe_frame_digests WHERE service = ? ORDER BY from_ms DESC LIMIT 1"""

## Incident query overflow.
export const OVERFLOW = r"""SELECT COALESCE(SUM(json_extract(digest, '$[5]')), 0) AS events FROM observe_frame_digests WHERE service = ? AND from_ms >= ? AND from_ms < ?"""

## Incident query sampledSince.
export const SAMPLED_SINCE = r"""SELECT MIN(first_event_at) AS atMs FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND sampled_out = 1"""

## Incident query recentSenders.
export const RECENT_SENDERS = r"""SELECT producer_id AS id, sampled_out AS sampled FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ?"""

## Incident query activity.
export const ACTIVITY = r"""SELECT EXISTS (SELECT 1 FROM observe_application_rollups WHERE service = ? AND resolution = 60000 AND bucket >= ? AND bucket < ? AND operation_present = 1) OR EXISTS (SELECT 1 FROM observe_frame_digests WHERE service = ? AND from_ms >= ? AND from_ms < ? AND (json_array_length(digest, '$[7]') > 0 OR json_extract(digest, '$[5]') > 0)) AS active"""
