##! Shared worker state and native runtime snapshots.

## Request worker count; the last slot runs scheduled jobs.
export const REQUEST_WORKERS = 8
## Worker slot that runs scheduled jobs.
export const SCHEDULER_SLOT = 8
## Total slots in the shared runtime state file.
export const WORKER_SLOTS = 9
## Shared state file size in bytes.
export const STATE_BYTES = 256
const OFF_SHUTDOWN = 0
const OFF_DONE = 4
const OFF_ACTIVE = 44
const OFF_BYTES_LO = 84
const OFF_BYTES_HI = 120
const OFF_STATEMENTS = 160
const OFF_CHECKPOINT_VALID = 200
const OFF_CKPT_BUSY = 204
const OFF_CKPT_LOG = 208
const OFF_CKPT_CHECKPOINTED = 212

## Schema versions exposed in the startup identity.
export type Schemas = {installation: Int, applicationEvents: Int, observations: Int?}
## Process identity exposed by startup logs, health and runtime snapshots.
export type Identity = {release: Str?, sourceCommit: Str?, node: Str, schemas: Schemas}
type SampleIdentity = {release: Str?, sourceCommit: Str?, node: Str, processStartMs: Int, schemas: Schemas}
type ProcessInfo = {cpuUserUs: Int, cpuSystemUs: Int, rssBytes: Int, heapUsedBytes: Int, heapTotalBytes: Int, externalBytes: Int, arrayBuffersBytes: Int, openFds: Int?, startTimeMs: Int}
type EventLoopInfo = {delayP50Ns: Int, delayP99Ns: Int, delayMaxNs: Int, utilization: Float}
type Checkpoint = {busy: Int, log: Int, checkpointed: Int}
type SqliteInfo = {statements: Int, statementUs: Int, transactions: Int, transactionUs: Int, busy: Int, rowsRead: Int?, mainBytes: Int, walBytes: Int, checkpoint: Checkpoint?, retentionLatenessMs: Int?}
type Snapshot = {atMs: Int, identity: Identity, process: ProcessInfo, eventLoop: EventLoopInfo, gc: Map[Int], activeRequests: Int, inflightStreams: Int, responseBytes: Int, sqlite: Map[SqliteInfo], telemetry: Int?, exportFailures: Int}
type Measure = {atMs: Int, active: Int, bytes: Int, statements: Int, process: ProcessInfo, checkpoint: Checkpoint?, mainBytes: Int, walBytes: Int, metricsMainBytes: Int, metricsWalBytes: Int}
type SamplePayload = {identity: SampleIdentity, families: Map[Any]}
type SelfInfo = {rss: Int, user_us: Int, system_us: Int}

pure state_u32(data: Bytes, offset: Int) -> Int {
  match bytes.unpack_le(data, 4, offset: offset as UInt) {
    Ok(value) => value
    Err(_) => 0
  }
}

pure done_offset(slot: Int) -> Int { OFF_DONE + slot * 4 }
pure active_offset(slot: Int) -> Int { OFF_ACTIVE + slot * 4 }
pure bytes_lo_offset(slot: Int) -> Int { OFF_BYTES_LO + slot * 4 }
pure bytes_hi_offset(slot: Int) -> Int { OFF_BYTES_HI + slot * 4 }
pure statements_offset(slot: Int) -> Int { OFF_STATEMENTS + slot * 4 }

## Create or reset the shared runtime state file.
export proc create_state(path: Path) -> Result[Unit, Error] {
  path.write(bytes.zero(STATE_BYTES)?, mode: 0o600)
}

## Ask every worker to stop accepting new requests and exit.
export proc request_shutdown(map: SharedMap) -> Result[Unit, Error] {
  map.store_u32(offset: OFF_SHUTDOWN as UInt, value: 1 as UInt, order: .Release)
}

## Whether shutdown has been requested in a shared state snapshot.
export pure shutdown_requested(data: Bytes) -> Bool {
  state_u32(data, OFF_SHUTDOWN) != 0
}

## Whether shutdown has been requested, read through a worker mapping.
export proc shutdown_flag(map: SharedMap) -> Result[Bool, Error] {
  let flag: Int = map.load_u32(offset: OFF_SHUTDOWN as UInt, order: .Acquire)?
  Ok(flag != 0)
}

## Mark one worker slot finished.
export proc mark_done(map: SharedMap, slot: Int) -> Result[Unit, Error] {
  map.store_u32(offset: done_offset(slot) as UInt, value: 1 as UInt, order: .Release)
}

## Whether every worker slot has finished, read from the state file.
export proc workers_done(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(WORKER_SLOTS) {
    guard state_u32(data, done_offset(slot)) != 0 else { return Ok(false) }
  }
  Ok(true)
}

## Whether every request worker slot has finished.
export proc request_workers_done(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(REQUEST_WORKERS) {
    guard state_u32(data, done_offset(slot)) != 0 else { return Ok(false) }
  }
  Ok(true)
}

## Whether every request worker is either draining a request or already done.
export proc accept_drained(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(REQUEST_WORKERS) {
    if state_u32(data, done_offset(slot)) == 0 and state_u32(data, active_offset(slot)) == 0 { return Ok(false) }
  }
  Ok(true)
}

## Record that a worker slot entered or left a request.
export proc worker_active(map: SharedMap, slot: Int, active: Bool) -> Result[Unit, Error] {
  let value: UInt = if active { 1 } else { 0 }
  map.store_u32(offset: active_offset(slot) as UInt, value: value, order: .Release)
}

## Add delivered response bytes and application statements for one worker slot.
export proc worker_finish(map: SharedMap, slot: Int, response_bytes: Int, statements: Int) -> Result[Unit, Error] {
  let lo: Int = map.load_u32(offset: bytes_lo_offset(slot) as UInt, order: .Acquire)?
  let hi: Int = map.load_u32(offset: bytes_hi_offset(slot) as UInt, order: .Acquire)?
  let total = hi * 4294967296 + lo + response_bytes
  let new_lo: UInt = total % 4294967296
  let new_hi: UInt = total / 4294967296
  map.store_u32(offset: bytes_lo_offset(slot) as UInt, value: new_lo, order: .Release)?
  map.store_u32(offset: bytes_hi_offset(slot) as UInt, value: new_hi, order: .Release)?
  let prior: Int = map.load_u32(offset: statements_offset(slot) as UInt, order: .Acquire)?
  let count: UInt = prior + statements
  map.store_u32(offset: statements_offset(slot) as UInt, value: count, order: .Release)
}

## Publish the latest truncating checkpoint result for runtime snapshots.
export proc set_checkpoint(map: SharedMap, busy: Int, log: Int, checkpointed: Int) -> Result[Unit, Error] {
  map.store_u32(offset: OFF_CKPT_BUSY as UInt, value: busy as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CKPT_LOG as UInt, value: log as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CKPT_CHECKPOINTED as UInt, value: checkpointed as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CHECKPOINT_VALID as UInt, value: 1 as UInt, order: .Release)
}

proc file_size(path: Path) -> Int {
  match path.metadata() {
    Ok(info) => info.size
    Err(_) => 0
  }
}

proc self_process() [process, error] -> Result[SelfInfo, Error] {
  let pid = process.current_pid()?
  let entries = process.list()? |> collect()
  var rss: Int? = null
  var user_us = 0
  var system_us = 0
  for entry in entries {
    if entry.pid == pid {
      rss = entry.rss_bytes
      if let ticks = entry.ticks_per_second {
        if ticks > 0 {
          if let user = entry.user_ticks { user_us = user * 1000000 / ticks }
          if let system = entry.system_ticks { system_us = system * 1000000 / ticks }
        }
      }
    }
  }
  if rss == null {
    let pid_text = f"{pid}"
    let probed = match try run.capture --text ps -o rss= -p $pid_text {
      Ok(out) => (out.stdout.trim().parse_int() ?? 0) * 1024
      Err(_) => 0
    }
    rss = probed
  }
  let rss_value = rss ?? 0
  Ok(SelfInfo(rss: rss_value, user_us:, system_us:))
}

proc open_fds() [env, fs, error] -> Result[Int?, Error] {
  if (system.uname()?.sysname ?? "") != "Linux" { return Ok(null) }
  let entries = match fs.children(p"/proc/self/fd") {
    Ok(value) => value |> collect()
    Err(_) => { return Ok(null) }
  }
  Ok(entries.len())
}

proc measure(state_path: Path, database: Path, metrics_database: Path, start_time_ms: Int) [fs, env, process, time, io, error] -> Result[Measure, Error] {
  let data = match state_path.read_bytes() {
    Ok(value) => value
    Err(_) => bytes.zero(STATE_BYTES)?
  }
  var active = 0
  var total_bytes = 0
  var statements = 0
  for slot in range(WORKER_SLOTS) {
    active += state_u32(data, active_offset(slot))
    total_bytes += state_u32(data, bytes_hi_offset(slot)) * 4294967296 + state_u32(data, bytes_lo_offset(slot))
    statements += state_u32(data, statements_offset(slot))
  }
  let felt = self_process()?
  let processes = ProcessInfo(
    cpuUserUs: felt.user_us, cpuSystemUs: felt.system_us, rssBytes: felt.rss,
    heapUsedBytes: 0, heapTotalBytes: 0, externalBytes: 0, arrayBuffersBytes: 0,
    openFds: open_fds()?, startTimeMs: start_time_ms,
  )
  var checkpoint: Checkpoint? = null
  if state_u32(data, OFF_CHECKPOINT_VALID) != 0 {
    checkpoint = Checkpoint(busy: state_u32(data, OFF_CKPT_BUSY), log: state_u32(data, OFF_CKPT_LOG), checkpointed: state_u32(data, OFF_CKPT_CHECKPOINTED))
  }
  let wal_path = fp"{database}-wal"
  let metrics_wal = fp"{metrics_database}-wal"
  Ok(Measure(
    atMs: time.now(), active:, bytes: total_bytes, statements:, process: processes, checkpoint:,
    mainBytes: file_size(database), walBytes: file_size(wal_path),
    metricsMainBytes: file_size(metrics_database), metricsWalBytes: file_size(metrics_wal),
  ))
}

## Render the authenticated `/api/v1/runtime` snapshot.
export proc snapshot_json(state_path: Path, database: Path, metrics_database: Path, identity: Identity, start_time_ms: Int) [fs, env, process, time, io, error] -> Result[Str, Error] {
  let measured = measure(state_path, database, metrics_database, start_time_ms)?
  let installation = SqliteInfo(
    statements: measured.statements, statementUs: 0, transactions: 0, transactionUs: 0, busy: 0, rowsRead: null,
    mainBytes: measured.mainBytes, walBytes: measured.walBytes, checkpoint: measured.checkpoint, retentionLatenessMs: null,
  )
  let metrics = SqliteInfo(
    statements: 0, statementUs: 0, transactions: 0, transactionUs: 0, busy: 0, rowsRead: null,
    mainBytes: measured.metricsMainBytes, walBytes: measured.metricsWalBytes, checkpoint: null, retentionLatenessMs: null,
  )
  var sqlite: Map[SqliteInfo] = {}
  sqlite["installation"] = installation
  sqlite["metrics:infra"] = metrics
  var gc: Map[Int] = {}
  let snapshot = Snapshot(
    atMs: measured.atMs, identity:, process: measured.process,
    eventLoop: EventLoopInfo(delayP50Ns: 0, delayP99Ns: 0, delayMaxNs: 0, utilization: 0.0),
    gc:, activeRequests: measured.active, inflightStreams: 0, responseBytes: measured.bytes,
    sqlite:, telemetry: null, exportFailures: 0,
  )
  json.encode(snapshot)
}

proc family(families: Map[Any], name: Str, value: Any) -> Map[Any] {
  var copy = families
  copy[name] = value
  copy
}

proc database_map(name: Str, value: Any) -> Map[Any] {
  var result: Map[Any] = {}
  result[name] = value
  result
}

proc empty_map() -> Map[Any] {
  var result: Map[Any] = {}
  result
}

## Render the runtime sample payload stored in the native metrics database.
export proc sample_payload_json(state_path: Path, database: Path, metrics_database: Path, identity: Identity, start_time_ms: Int) [fs, env, process, time, io, error] -> Result[Str, Error] {
  let measured = measure(state_path, database, metrics_database, start_time_ms)?
  let p = measured.process
  let ckpt = measured.checkpoint
  let busy: Any = if let value = ckpt { value.busy } else { null }
  let log: Any = if let value = ckpt { value.log } else { null }
  let checkpointed: Any = if let value = ckpt { value.checkpointed } else { null }
  var families: Map[Any] = {}
  families = family(families, "cpu_user_us", p.cpuUserUs)
  families = family(families, "cpu_system_us", p.cpuSystemUs)
  families = family(families, "rss_bytes", p.rssBytes)
  families = family(families, "heap_used_bytes", p.heapUsedBytes)
  families = family(families, "heap_total_bytes", p.heapTotalBytes)
  families = family(families, "external_bytes", p.externalBytes)
  families = family(families, "array_buffers_bytes", p.arrayBuffersBytes)
  families = family(families, "open_fds", p.openFds)
  families = family(families, "start_time_ms", p.startTimeMs)
  families = family(families, "event_loop_delay_p50_ns", 0)
  families = family(families, "event_loop_delay_p99_ns", 0)
  families = family(families, "event_loop_delay_max_ns", 0)
  families = family(families, "event_loop_utilization", 0.0)
  families = family(families, "gc_count", empty_map())
  families = family(families, "gc_pause_us", empty_map())
  families = family(families, "active_requests", measured.active)
  families = family(families, "inflight_streams", 0)
  families = family(families, "response_bytes", measured.bytes)
  families = family(families, "sqlite_statements", database_map("installation", measured.statements))
  families = family(families, "sqlite_statement_us", database_map("installation", 0))
  families = family(families, "sqlite_transactions", database_map("installation", 0))
  families = family(families, "sqlite_transaction_us", database_map("installation", 0))
  families = family(families, "sqlite_busy", database_map("installation", 0))
  families = family(families, "sqlite_main_bytes", database_map("installation", measured.mainBytes))
  families = family(families, "sqlite_wal_bytes", database_map("installation", measured.walBytes))
  families = family(families, "sqlite_retention_lateness_ms", database_map("installation", null))
  families = family(families, "sqlite_checkpoint_busy", database_map("installation", busy))
  families = family(families, "sqlite_checkpoint_log", database_map("installation", log))
  families = family(families, "sqlite_checkpoint_checkpointed", database_map("installation", checkpointed))
  families = family(families, "telemetry_admitted", null)
  families = family(families, "telemetry_sent", null)
  families = family(families, "telemetry_dropped", null)
  families = family(families, "telemetry_retried", null)
  families = family(families, "telemetry_queue_high", null)
  let sample_identity = SampleIdentity(release: identity.release, sourceCommit: identity.sourceCommit, node: identity.node, processStartMs: start_time_ms, schemas: identity.schemas)
  json.encode(SamplePayload(identity: sample_identity, families:))
}
