##! Host ingest admission and accounting.
use meter

## A host's stored request window.
export type Window = {window_start_ms: Int, window_count: Int}
## The window and timestamp to commit with an admitted frame.
export type Charge = {window_start_ms: Int, window_count: Int, now_ms: Int}

## Returns no charge when the host has exhausted its current minute.
export pure check(window: Window, now_ms: Int) -> Charge? {
  let remainder = (now_ms % 60000 + 60000) % 60000
  let start = now_ms - remainder
  return null when window.window_start_ms == start and window.window_count >= 6
  let count = if window.window_start_ms == start { window.window_count + 1 } else { 1 }
  Charge(window_start_ms: start, window_count: count, now_ms:)
}

## Commits the charge in the same transaction as the frame's sample changes.
export proc charge(db: SqliteDb, host_id: Str, charge: Charge, received: Bool, tally: SqliteDb? = null) -> Result[Unit, Error] {
  guard db.in_transaction() else { fail "host charge requires an active transaction" }
  let changed = if received {
    meter.execute(db, tally, "UPDATE hosts SET window_start_ms = ?, window_count = ?, last_received_at_ms = ? WHERE host_id = ?", [charge.window_start_ms, charge.window_count, charge.now_ms, host_id])?
  } else {
    meter.execute(db, tally, "UPDATE hosts SET window_start_ms = ?, window_count = ?, last_rejected_at_ms = ? WHERE host_id = ?", [charge.window_start_ms, charge.window_count, charge.now_ms, host_id])?
  }
  if changed != 1 { fail "host charge requires an existing host" }
}
