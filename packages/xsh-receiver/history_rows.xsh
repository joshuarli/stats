##! Read all series and optional volume for one window from a single snapshot.
use history_data
use history_volume
use history_window
use maintenance
use rollups

## Unsampled rows and the host collection profile used to interpret them.
export type Snapshot = {collection: Str?, source: history_data.Source, volume: history_volume.Volume?}

type Host = {collection: Str?, valid: Int}
type Row = {bucket_ms: Int, payload: Str, valid: Int}

proc profile(db: SqliteDb, host_id: Str) -> Result[Host, Error] {
  let hosts = sqlite.rows(db, "SELECT collection, CASE WHEN collection IS NULL THEN 1 ELSE json_valid(collection) END AS valid FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
  fail "unknown host" unless hosts.len() == 1
  fail "invalid collection JSON" unless hosts[0].valid == 1
  hosts[0]
}

proc rows(db: SqliteDb, host_id: Str, window: history_window.Window) -> Result[history_data.Source, Error] {
  let {from_ms, to_ms, ..} = window
  if window.resolution == .Raw {
    let samples = sqlite.rows(db, "SELECT at_ms, delta, payload FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms <= ? ORDER BY at_ms ASC, mono_ms ASC", [host_id, from_ms, to_ms])?.require(List[history_data.Row])?
    return .Raw(samples)
  }
  let interval = f"{window.resolution}"
  let stored = sqlite.rows(db, "SELECT bucket_ms, payload, json_valid(payload) AS valid FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms <= ? ORDER BY bucket_ms ASC", [host_id, interval, from_ms, to_ms])?.require(List[Row])?
  let payloads = collect {
    for row in stored {
      fail "invalid negative rollup bucket" if row.bucket_ms < 0
      fail "invalid rollup JSON" unless row.valid == 1
      yield row.payload
    }
  }
  (.Rolled(payloads))
}

## Hourly reads commit pending buckets before parsing the selected rows, as Node does.
export proc load_open(db: SqliteDb, host_id: Str, window: history_window.Window, now_ms: Int, with_volume: Bool) -> Result[Snapshot, Error] {
  let {from_ms, to_ms, ..} = window
  fail "invalid history window" if now_ms < 0 or from_ms < -2592000000 or (from_ms < 0 and window.range == null) or to_ms < 0 or to_ms > 9007199254740991 or from_ms > to_ms or to_ms - from_ms > 2592000000
  defer { if db.in_transaction() { let _ = db.rollback() } }
  if window.resolution == .Hourly {
    db.begin(mode: .Immediate)
    maintenance.check(db, false)?
    let _ = profile(db, host_id)?
    let _ = rollups.finalize_hours(db, host_id)?
    db.commit()
  }
  db.begin()
  maintenance.check(db, false)?
  let host = profile(db, host_id)?
  let source = rows(db, host_id, window)?
  let volume = if with_volume { history_volume.load(db, host_id, source, from_ms, to_ms, window.resolution, now_ms)? } else { null }
  db.commit()
  Ok(Snapshot(collection: host.collection, source:, volume:))
}

## Load history for one window from a disposable database path.
export proc load(database: Path, host_id: Str, window: history_window.Window, now_ms: Int, with_volume: Bool) -> Result[Snapshot, Error] {
  let mode: sqlite.OpenMode = if window.resolution == .Hourly { .ReadWrite } else { .ReadOnly }
  with db = sqlite.open(database, mode:)? {
    load_open(db, host_id, window, now_ms, with_volume)?
  }?
}
