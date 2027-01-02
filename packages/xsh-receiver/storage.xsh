##! Synthetic receiver storage prototype for an already migrated Stats database.
use block_metrics
use counters
use delta
use disk_metrics
use energy_metrics
use filesystem_metrics
use limits
use maintenance
use meter
use net_metrics
use psi_metrics
use rollups
use sample_record
use service_metrics
use system_row
use wire

## Refuses unauthorized hosts and data outside the supported prototype slice.
export error StorageError = Unauthorized | Unsupported | RateLimited
## Counts committed sample outcomes.
export type Outcome = {accepted: Int, duplicates: Int, rejected: List[wire.Rejection]}
## Raw stored history row.
export type HistoryRow = {boot_id: Str, seq: Str, at_ms: Int, received_at_ms: Int, mono_ms: Int, elapsed_ms: Int, delta: Str, payload: Str}
type Host = {token_hash: Str, revoked_at_ms: Int?, retired_at_ms: Int?, window_start_ms: Int, window_count: Int}
type Payload = {payload: Str}
type Neighbor = {seq: Str, at_ms: Int, mono_ms: Int, payload: Str}

proc canonical_payload(fields: Record, value: sample_record.Sample) -> Result[Str, Error] {
  guard value.disks != null else { return json.encode(fields)? }
  let names = fields.keys() |> sort()
  let parts: List[Str] = collect {
    for key in names {
      let text = if key == "disks" { disk_metrics.canonical(value.disks)? } else { json.encode(fields.get(key)?)? }
      yield json.encode(key)? + ":" + text
    }
  }
  "{" + parts.join(",") + "}"
}

proc check_payload(payload: Str) -> Result[sample_record.Sample, Error] {
  let decoded = json.decode(payload)
  if decoded is Err(_) { return Err(StorageError.Unsupported("unsupported sample payload")) }
  let sample = decoded?.require_exact(sample_record.Sample)
  return Err(StorageError.Unsupported("unsupported sample groups")) when sample is Err(_)
  let value = sample?
  if !counters.valid_decimal(value.seq) or !counters.valid_decimal(value.atMs) or !counters.valid_decimal(value.monoMs) {
    return Err(StorageError.Unsupported("unsupported sample values"))
  }
  if value.uptimeMs != null and !counters.valid_decimal(value.uptimeMs) { return Err(StorageError.Unsupported("unsupported sample values")) }
  let fields = decoded?.require(Record)?
  guard sample_record.valid_groups(value, fields) else {
    return Err(StorageError.Unsupported("invalid sample groups"))
  }
  if value.gpu != null {
    guard energy_metrics.valid_gpu(value.gpu, fields.get("gpu")?.require(Record)?) else {
      return Err(StorageError.Unsupported("unsupported gpu values"))
    }
  } else if "gpu" in fields {
    return Err(StorageError.Unsupported("null gpu"))
  }
  if value.power != null {
    guard energy_metrics.valid_power(value.power, fields.get("power")?.require(Record)?) else {
      return Err(StorageError.Unsupported("unsupported power values"))
    }
  } else if "power" in fields {
    return Err(StorageError.Unsupported("null power"))
  }
  if value.services != null {
    guard service_metrics.valid(value.services, fields.get("services")?.require()?) else {
      return Err(StorageError.Unsupported("unsupported services values"))
    }
  } else if "services" in fields {
    return Err(StorageError.Unsupported("null services"))
  }
  if value.disks != null {
    guard disk_metrics.valid(value.disks, fields.get("disks")?.require()?) else {
      return Err(StorageError.Unsupported("unsupported disk values"))
    }
  } else if "disks" in fields {
    return Err(StorageError.Unsupported("null disks"))
  }
  if value.nets != null {
    guard net_metrics.valid(value.nets, fields.get("nets")?.require()?) else {
      return Err(StorageError.Unsupported("unsupported network values"))
    }
  } else if "nets" in fields {
    return Err(StorageError.Unsupported("null nets"))
  }
  if value.psi != null {
    guard psi_metrics.valid(value.psi, fields.get("psi")?.require(Record)?) else {
      return Err(StorageError.Unsupported("unsupported pressure values"))
    }
  } else if "psi" in fields {
    return Err(StorageError.Unsupported("null pressure"))
  }
  if value.filesystems != null {
    guard filesystem_metrics.valid(value.filesystems) else {
      return Err(StorageError.Unsupported("unsupported filesystem values"))
    }
  } else if "filesystems" in fields {
    return Err(StorageError.Unsupported("null filesystems"))
  }
  if value.block != null {
    guard block_metrics.valid(value.block) else {
      return Err(StorageError.Unsupported("unsupported block values"))
    }
  } else if "block" in fields {
    return Err(StorageError.Unsupported("null block"))
  }
  if canonical_payload(fields, value)? != payload { return Err(StorageError.Unsupported("noncanonical sample payload")) }
  if value.mem != null {
    guard sample_record.valid_memory(value.mem, fields.get("mem")?.require(Record)?) else {
      return Err(StorageError.Unsupported("unsupported memory values"))
    }
  } else if "mem" in fields {
    return Err(StorageError.Unsupported("null memory"))
  }
  if value.load != null {
    let load = value.load
    if !sample_record.valid_load(load.one) or !sample_record.valid_load(load.five) or !sample_record.valid_load(load.fifteen) {
      return Err(StorageError.Unsupported("unsupported load values"))
    }
  } else if "load" in fields {
    return Err(StorageError.Unsupported("null load"))
  }
  if value.cpu != null {
    let cpu = value.cpu
    if !counters.valid_decimal(cpu.user) or !counters.valid_decimal(cpu.system) or !counters.valid_decimal(cpu.idle) or !counters.valid_decimal(cpu.total) { return Err(StorageError.Unsupported("unsupported sample values")) }
    if cpu.iowait != null and !counters.valid_decimal(cpu.iowait) { return Err(StorageError.Unsupported("unsupported sample values")) }
    if cpu.steal != null and !counters.valid_decimal(cpu.steal) { return Err(StorageError.Unsupported("unsupported sample values")) }
  }
  if value.cpuCount != null and (value.cpuCount < 1 or value.cpuCount > 4096) { return Err(StorageError.Unsupported("unsupported sample values")) }
  value
}

proc authorize(db: SqliteDb, token: Str, host_id: Str, tally: SqliteDb?) -> Result[Host, Error] {
  let hosts = meter.rows(db, tally, "SELECT token_hash, revoked_at_ms, retired_at_ms, window_start_ms, window_count FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
  return Err(StorageError.Unauthorized("host credential rejected")) when hosts.len() != 1
  let host = hosts[0]
  let digest = hash.sha256(bytes.from_text(token)).hex()
  if host.revoked_at_ms != null or host.retired_at_ms != null or !crypto.constant_time_equal(bytes.from_text(host.token_hash), bytes.from_text(digest)) {
    return Err(StorageError.Unauthorized("host credential rejected"))
  }
  host
}

## Writes supported samples through an already opened connection in one transaction.
export proc ingest_open(db: SqliteDb, token: Str, batch: wire.Batch, received_at_ms: Int, tally: SqliteDb? = null) -> Result[Outcome, Error] {
  db.begin(mode: .Immediate)
    defer { if db.in_transaction() { db.rollback() } }
    let host = authorize(db, token, batch.host_id, tally)?
    maintenance.check(db, true, tally:)
    let charge = limits.check(limits.Window(window_start_ms: host.window_start_ms, window_count: host.window_count), received_at_ms)
    return Err(StorageError.RateLimited("host request rate exceeded")) when charge == null
    if batch.samples.is_empty() or batch.samples.len() > 16 { return Err(StorageError.Unsupported("unsupported batch size")) }
    meter.admit(tally, batch.samples.len())
    var outcome = Outcome(accepted: 0, duplicates: 0, rejected: [])
    var valid: List[wire.Sample] = []
    var minutes = []
    for entry in batch.samples {
      guard let sample = entry.sample else { outcome.rejected += [wire.Rejection(entry.seq, .InvalidSample)]; continue }
      if entry.seq != sample.seq { return Err(StorageError.Unsupported("inconsistent sample identity")) }
      let payload = check_payload(sample.payload)?
      if payload.seq != sample.seq or payload.atMs != f"{sample.at_ms}" or payload.monoMs != f"{sample.mono_ms}" { return Err(StorageError.Unsupported("inconsistent sample identity")) }
      if sample.at_ms > received_at_ms + 300000 {
        outcome.rejected += [wire.Rejection(sample.seq, .InvalidSample)]
      } else if sample.at_ms < received_at_ms - 172800000 {
        outcome.rejected += [wire.Rejection(sample.seq, .TooOld)]
      } else { valid += [sample] }
    }
    for sample in valid |> sort-by .mono_ms {
      let existing = meter.rows(db, tally, "SELECT payload FROM samples WHERE host_id = ? AND boot_id = ? AND seq = ?", [batch.host_id, batch.boot_id, sample.seq])?.require(List[Payload])?
      if ! existing.is_empty() {
        if existing[0].payload == sample.payload { outcome.duplicates += 1 } else { outcome.rejected += [wire.Rejection(sample.seq, .Conflict)] }
        continue
      }
      let same = meter.rows(db, tally, "SELECT payload FROM samples WHERE host_id = ? AND boot_id = ? AND mono_ms = ? LIMIT 1", [batch.host_id, batch.boot_id, sample.mono_ms])?.require(List[Payload])?
      if !same.is_empty() { outcome.rejected += [wire.Rejection(sample.seq, .InvalidSample)]; continue }
      let previous = meter.rows(db, tally, "SELECT seq, at_ms, mono_ms, payload FROM samples WHERE host_id = ? AND boot_id = ? AND mono_ms < ? ORDER BY mono_ms DESC LIMIT 1", [batch.host_id, batch.boot_id, sample.mono_ms])?.require(List[Neighbor])?
      let next = meter.rows(db, tally, "SELECT seq, at_ms, mono_ms, payload FROM samples WHERE host_id = ? AND boot_id = ? AND mono_ms > ? ORDER BY mono_ms ASC LIMIT 1", [batch.host_id, batch.boot_id, sample.mono_ms])?.require(List[Neighbor])?
      var elapsed = 0
      var difference = "{\"intervalMs\":0,\"disks\":{},\"nets\":{}}"
      if !previous.is_empty() {
        let prior = previous[0]
        let _ = check_payload(prior.payload)?
        elapsed = sample.mono_ms - prior.mono_ms
        difference = delta.compute(prior.payload, sample.payload, prior.mono_ms, sample.mono_ms)?
      }
      let _ = meter.execute(db, tally, "INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [batch.host_id, batch.boot_id, sample.seq, sample.at_ms, received_at_ms, sample.mono_ms, elapsed, difference, sample.payload])?
      minutes += [sample.at_ms / 60000 * 60000]
      if !next.is_empty() {
        let following = next[0]
        let _ = check_payload(following.payload)?
        let following_delta = delta.compute(sample.payload, following.payload, sample.mono_ms, following.mono_ms)?
        let _ = meter.execute(db, tally, "UPDATE samples SET elapsed_ms = ?, delta = ? WHERE host_id = ? AND boot_id = ? AND seq = ?", [following.mono_ms - sample.mono_ms, following_delta, batch.host_id, batch.boot_id, following.seq])?
        minutes += [following.at_ms / 60000 * 60000]
      }
      outcome.accepted += 1
    }
    limits.charge(db, batch.host_id, charge, outcome.accepted + outcome.duplicates > 0, tally:)
    if outcome.accepted + outcome.duplicates > 0 {
      if let facts = batch.host_system {
        system_row.write(db, batch.host_id, received_at_ms, facts, tally:)
      }
      let _ = meter.execute(db, tally, "INSERT INTO host_history_versions (host_id, version) VALUES (?, 1) ON CONFLICT(host_id) DO UPDATE SET version = version + 1", [batch.host_id])?
    }
  if !minutes.is_empty() { rollups.rebuild(db, batch.host_id, minutes, tally:) }
  db.commit()
  Ok(outcome)
}

## Writes supported Linux samples to a disposable database in one transaction.
export proc ingest(database: Path, token: Str, batch: wire.Batch, received_at_ms: Int, tally: SqliteDb? = null) -> Result[Outcome, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    ingest_open(db, token, batch, received_at_ms, tally:)?
  }?
}

## Reads raw rows for a host from a disposable database; the caller authenticates reads.
export proc history(database: Path, host_id: Str) -> Result[List[HistoryRow], Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload FROM samples WHERE host_id = ? ORDER BY at_ms, boot_id, seq", [host_id])?.require(List[HistoryRow])?
  }?
}
