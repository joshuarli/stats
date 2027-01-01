##! Bounded minute and hour rows for an existing host.
use rollups

## Stored rollup resolution.
export enum Resolution { Minute, Hour }
## The host's stored collection profile and ordered rollup payloads.
export type Window = {collection: Str?, payloads: List[Str]}

type Host = {collection: Str?, valid: Int}
type Row = {payload: Str, valid: Int}

## Read an inclusive window, finalizing the host's pending hours before hourly reads.
export proc load(database: Path, host_id: Str, from_ms: Int, to_ms: Int, resolution: Resolution) -> Result[Window, Error] {
  fail "invalid rollup window" if from_ms < 0 or to_ms > 9007199254740991 or from_ms > to_ms or to_ms - from_ms > 2592000000
  let mode: sqlite.OpenMode = if resolution == .Minute { .ReadOnly } else { .ReadWrite }
  with db = sqlite.open(database, mode:)? {
    let hosts = sqlite.rows(db, "SELECT collection, CASE WHEN collection IS NULL THEN 1 ELSE json_valid(collection) END AS valid FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
    fail "unknown host" unless hosts.len() == 1
    fail "invalid collection JSON" unless hosts[0].valid == 1
    let collection = hosts[0].collection
    if resolution == .Hour {
      db.begin(mode: .Immediate)
      defer { if db.in_transaction() { db.rollback() } }
      let _ = rollups.finalize_hours(db, host_id)?
      db.commit()
    }
    let interval = match resolution { Minute => "1m", Hour => "1h" }
    let rows = sqlite.rows(db, "SELECT payload, json_valid(payload) AS valid FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms <= ? ORDER BY bucket_ms ASC", [host_id, interval, from_ms, to_ms])?.require(List[Row])?
    let payloads = collect {
      for row in rows {
        fail "invalid rollup JSON" unless row.valid == 1
        yield row.payload
      }
    }
    Window(collection:, payloads:)
  }?
}
