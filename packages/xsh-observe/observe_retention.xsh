##! Bounded retention caps for events, states and eviction helpers.
use observe_model

## SQL returning the newest removed event time floor for one service.
export const REMOVED_THROUGH = r"""SELECT removed_through FROM observe_external_retention WHERE service = ?"""

## Result of one bounded removal pass.
export type BoundedRemoval = {removed: Int, more: Bool}

type Count = {n: Int}
type MinAt = {at: Int?}
type ServiceCounts = {service: Str, events: Int, payload_bytes: Int}
type EventBytes = {event_id: Str, bytes: Int}
type ServiceFrames = {service: Str, frames: Int, payload_bytes: Int}
type FrameCandidate = {producer_id: Str, sequence: Int, bytes: Int}
type ServiceName = {service: Str}
type EvictStep = {removed: Int, excessRows: Int, excessBytes: Int}

proc evict_outcome(db: SqliteDb, service: Str, outcome: Str, most: Int, received_by: Int, excess_rows: Int, excess_bytes: Int, quota: Int) -> Result[EvictStep, Error] {
  if most <= 0 or quota <= 0 { return Ok(EvictStep(removed: 0, excessRows: excess_rows, excessBytes: excess_bytes)) }
  let query = f"SELECT p.event_id AS event_id, LENGTH(CAST(e.payload AS BLOB)) AS bytes FROM observe_application_projection p CROSS JOIN observe_external_events e ON e.service = p.service AND e.event_id = p.event_id WHERE p.service = ? AND p.event_at <= ? AND {outcome} AND e.received_at <= ? ORDER BY p.event_at, p.event_id LIMIT ?"
  let rows = sqlite.rows(db, query, [service, received_by + observe_model.MAX_FUTURE_SKEW_MS, received_by, min(most, quota)])?.require(List[EventBytes])?
  var chosen: List[Str] = []
  var rows_left = excess_rows
  var bytes_left = excess_bytes
  for row in rows {
    if rows_left <= 0 and bytes_left <= 0 { break }
    chosen += [row.event_id]
    rows_left -= 1
    bytes_left -= row.bytes
  }
  if !chosen.is_empty() {
    let _ = db.execute("DELETE FROM observe_external_events WHERE service = ? AND event_id IN (SELECT value FROM json_each(?))", [service, json.encode(chosen) ?? "[]"])?
  }
  Ok(EvictStep(removed: chosen.len(), excessRows: rows_left, excessBytes: bytes_left))
}

pure min(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max(left: Int, right: Int) -> Int { if left > right { left } else { right } }

## Evicts events beyond per-service row or payload caps, protecting recent receipts.
export proc evict_external_events(db: SqliteDb, now_ms: Int) -> Result[BoundedRemoval, Error] {
  let limit = observe_model.CAP_EVICTIONS_PER_PASS
  let received_by = now_ms - observe_model.CAP_PROTECTED_MS
  var removed = 0
  let services = sqlite.rows(db, "SELECT service, events, payload_bytes FROM observe_external_retention WHERE events > ? OR payload_bytes > ? ORDER BY service", [observe_model.EXTERNAL_CAP_ROWS, observe_model.EXTERNAL_CAP_PAYLOAD_BYTES])?.require(List[ServiceCounts])?
  for item in services {
    var rows_left = item.events - observe_model.EXTERNAL_CAP_ROWS
    var bytes_left = item.payload_bytes - observe_model.EXTERNAL_CAP_PAYLOAD_BYTES
    let quota = limit - removed
    if quota <= 0 { return Ok(BoundedRemoval(removed:, more: true)) }
    let failures_over_share = sqlite.rows(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_application_projection WHERE service = ? AND outcome IS NOT 'ok' ORDER BY event_at DESC, event_id DESC LIMIT ? OFFSET ?)", [item.service, quota, observe_model.EXTERNAL_CAP_FAILED_ROWS])?.require(List[Count])?[0].n
    var step = evict_outcome(db, item.service, "p.outcome IS NOT 'ok'", failures_over_share, received_by, rows_left, bytes_left, limit - removed)?
    removed += step.removed
    rows_left = step.excessRows
    bytes_left = step.excessBytes
    if rows_left > 0 or bytes_left > 0 {
      step = evict_outcome(db, item.service, "p.outcome IS 'ok'", limit, received_by, rows_left, bytes_left, limit - removed)?
      removed += step.removed
      rows_left = step.excessRows
      bytes_left = step.excessBytes
    }
    if rows_left > 0 or bytes_left > 0 {
      step = evict_outcome(db, item.service, "p.outcome IS NOT 'ok'", limit, received_by, rows_left, bytes_left, limit - removed)?
      removed += step.removed
      rows_left = step.excessRows
      bytes_left = step.excessBytes
    }
    if (rows_left > 0 or bytes_left > 0) and removed == limit {
      return Ok(BoundedRemoval(removed:, more: true))
    }
  }
  Ok(BoundedRemoval(removed:, more: false))
}

## Expires minute rollups older than the retention cutoff in bounded passes.
export proc expire_minute_rollups(db: SqliteDb, cutoff_ms: Int) -> Result[BoundedRemoval, Error] {
  var removed = 0
  let services = sqlite.rows(db, "SELECT service FROM observe_external_retention ORDER BY service")?.require(List[ServiceName])?
  for item in services {
    let remaining = observe_model.CLEANUP_BATCH - removed
    if remaining <= 0 { return Ok(BoundedRemoval(removed:, more: true)) }
    let expired = sqlite.rows(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_application_rollups WHERE service = ? AND resolution = 60000 AND bucket < ? LIMIT ?)", [item.service, cutoff_ms - 60000, remaining])?.require(List[Count])?[0].n
    if expired == 0 { continue }
    let _ = db.execute("DELETE FROM observe_application_rollups WHERE (service, resolution, bucket, operation_present, operation) IN (SELECT service, resolution, bucket, operation_present, operation FROM observe_application_rollups WHERE service = ? AND resolution = 60000 AND bucket < ? ORDER BY bucket LIMIT ?)", [item.service, cutoff_ms - 60000, expired])?
    removed += expired
    if removed == observe_model.CLEANUP_BATCH { return Ok(BoundedRemoval(removed:, more: true)) }
  }
  Ok(BoundedRemoval(removed:, more: false))
}

## Earliest minute rollup expiry time, or null when none are retained.
export proc oldest_minute_rollup_expiry_ms(db: SqliteDb) -> Result[Int?, Error] {
  let oldest = sqlite.rows(db, "SELECT MIN((SELECT MIN(bucket) FROM observe_application_rollups r WHERE r.service = s.service AND r.resolution = 60000)) AS at FROM observe_external_retention s")?.require(List[MinAt])?
  if oldest.is_empty() or oldest[0].at == null { return Ok(null) }
  Ok((oldest[0].at ?? 0) + 60000 + observe_model.RETENTION_MS + 1)
}

## Evicts interval frames beyond per-service row or payload caps, protecting recent receipts.
export proc evict_interval_frames(db: SqliteDb, now_ms: Int) -> Result[BoundedRemoval, Error] {
  let limit = observe_model.CAP_EVICTIONS_PER_PASS
  let received_by = now_ms - observe_model.CAP_PROTECTED_MS
  var removed = 0
  let over = sqlite.rows(db, "SELECT service, COUNT(*) AS frames, COALESCE(SUM(payload_bytes), 0) AS payload_bytes FROM observe_interval_frames GROUP BY service HAVING frames > ? OR COALESCE(SUM(payload_bytes), 0) > ? ORDER BY service", [observe_model.INTERVAL_CAP_ROWS, observe_model.INTERVAL_CAP_PAYLOAD_BYTES])?.require(List[ServiceFrames])?
  for item in over {
    var rows_left = item.frames - observe_model.INTERVAL_CAP_ROWS
    var bytes_left = item.payload_bytes - observe_model.INTERVAL_CAP_PAYLOAD_BYTES
    if rows_left <= 0 and bytes_left <= 0 { continue }
    let quota = limit - removed
    if quota <= 0 { return Ok(BoundedRemoval(removed:, more: true)) }
    let candidates = sqlite.rows(db, "SELECT producer_id, sequence, payload_bytes AS bytes FROM observe_interval_frames WHERE service = ? AND received_at <= ? ORDER BY to_ms, received_at, producer_id, sequence LIMIT ?", [item.service, received_by, quota])?.require(List[FrameCandidate])?
    var chosen: List[List[Any]] = []
    for row in candidates {
      if rows_left <= 0 and bytes_left <= 0 { break }
      chosen += [[row.producer_id, row.sequence]]
      rows_left -= 1
      bytes_left -= row.bytes
    }
    if !chosen.is_empty() {
      let _ = db.execute("DELETE FROM observe_interval_frames WHERE service = ? AND (producer_id, sequence) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?))", [item.service, json.encode(chosen) ?? "[]"])?
      removed += chosen.len()
    }
    if removed >= limit and (rows_left > 0 or bytes_left > 0) { return Ok(BoundedRemoval(removed:, more: true)) }
  }
  Ok(BoundedRemoval(removed:, more: false))
}

## True when any service is above half the interval frame cap.
export proc near_interval_frame_cap(db: SqliteDb) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, "SELECT service FROM observe_interval_frames GROUP BY service HAVING COUNT(*) > ? OR COALESCE(SUM(payload_bytes), 0) > ? LIMIT 1", [observe_model.INTERVAL_CAP_ROWS / 2, observe_model.INTERVAL_CAP_PAYLOAD_BYTES / 2])?
  Ok(!rows.is_empty())
}

## True when any service is above half the external event cap.
export proc near_external_cap(db: SqliteDb) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, "SELECT 1 FROM observe_external_retention WHERE events > ? OR payload_bytes > ? LIMIT 1", [observe_model.EXTERNAL_CAP_ROWS / 2, observe_model.EXTERNAL_CAP_PAYLOAD_BYTES / 2])?
  Ok(!rows.is_empty())
}
