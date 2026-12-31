##! Synthetic receiver storage prototype for an already migrated Stats database.
use wire

## Refuses unauthorized hosts and data outside the supported prototype slice.
export error StorageError = Unauthorized | Unsupported
## Counts committed sample outcomes.
export type Outcome = {accepted: Int, duplicates: Int, conflicts: List[Str]}
## Raw stored history row.
export type HistoryRow = {boot_id: Str, seq: Str, at_ms: Int, received_at_ms: Int, mono_ms: Int, elapsed_ms: Int, delta: Str, payload: Str}
type Host = {token_hash: Str, revoked_at_ms: Int?, retired_at_ms: Int?}
type Payload = {payload: Str}

proc authorize(db: SqliteDb, token: Str, host_id: Str) -> Result[Unit, Error] {
  let hosts = sqlite.rows(db, "SELECT token_hash, revoked_at_ms, retired_at_ms FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
  if hosts.len() != 1 { return Err(StorageError.Unauthorized("host credential rejected")) }
  let host = hosts[0]
  let digest = hash.sha256(bytes.from_text(token)).hex()
  if host.revoked_at_ms != null or host.retired_at_ms != null or !crypto.constant_time_equal(bytes.from_text(host.token_hash), bytes.from_text(digest)) {
    return Err(StorageError.Unauthorized("host credential rejected"))
  }
}

## Writes one initial sample per boot to a disposable database, without rollups.
export proc ingest(database: Path, token: Str, batch: wire.Batch, received_at_ms: Int) -> Result[Outcome, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    db.begin(mode: .Immediate)
    defer { if db.in_transaction() { db.rollback() } }
    authorize(db, token, batch.host_id)
    if batch.samples.len() != 1 { return Err(StorageError.Unsupported("only single-sample batches are supported")) }
    let sample = batch.samples[0]
    let existing = sqlite.rows(db, "SELECT payload FROM samples WHERE host_id = ? AND boot_id = ? AND seq = ?", [batch.host_id, batch.boot_id, sample.seq])?.require(List[Payload])?
    var outcome = Outcome(accepted: 0, duplicates: 0, conflicts: [])
    if existing.len() > 0 {
      if existing[0].payload == sample.payload { outcome.duplicates = 1 } else { outcome.conflicts = [sample.seq] }
    } else {
      let prior = sqlite.rows(db, "SELECT payload FROM samples WHERE host_id = ? AND boot_id = ? LIMIT 1", [batch.host_id, batch.boot_id])?.require(List[Payload])?
      if !prior.is_empty() { return Err(StorageError.Unsupported("successive samples require delta and rollup support")) }
      let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)", [batch.host_id, batch.boot_id, sample.seq, sample.at_ms, received_at_ms, sample.mono_ms, "{\"intervalMs\":0,\"disks\":{},\"nets\":{}}", sample.payload])?
      outcome.accepted = 1
    }
    if outcome.accepted + outcome.duplicates > 0 {
      let _ = db.execute("UPDATE hosts SET last_received_at_ms = ? WHERE host_id = ?", [received_at_ms, batch.host_id])?
      let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES (?, 1) ON CONFLICT(host_id) DO UPDATE SET version = version + 1", [batch.host_id])?
    }
    db.commit()
    outcome
  }?
}

## Reads raw rows for a host from a disposable database; the caller authenticates reads.
export proc history(database: Path, host_id: Str) -> Result[List[HistoryRow], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload FROM samples WHERE host_id = ? ORDER BY at_ms, boot_id, seq", [host_id])?.require(List[HistoryRow])?
  }?
}
