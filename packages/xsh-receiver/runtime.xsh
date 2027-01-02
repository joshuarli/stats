##! Receiver runtime snapshot values and native metric payloads.
use metrics_store

## Process measurements in the Node snapshot field names.
export type ProcessInfo = {cpuUserUs: Int, cpuSystemUs: Int, rssBytes: Int, heapUsedBytes: Int, heapTotalBytes: Int, externalBytes: Int, arrayBuffersBytes: Int, openFds: Int?, startTimeMs: Int}
## Event-loop delay statistics; zero when unavailable.
export type EventLoopInfo = {delayP50Ns: Int, delayP99Ns: Int, delayMaxNs: Int, utilization: Float}
## One checkpoint result for a database.
export type CheckpointInfo = {busy: Int, log: Int, checkpointed: Int}
## Per-database counters included in the runtime snapshot.
export type SqliteState = {name: Str, statements: Int, statementUs: Int, transactions: Int, transactionUs: Int, busy: Int, mainBytes: Int?, walBytes: Int?, checkpoint: CheckpointInfo?, retentionLatenessMs: Int?}
## Desktop telemetry counters when application events are attached.
export type TelemetryInfo = {admitted: Int, sent: Int, dropped: Int, retries: Int, queueHigh: Int}
## Complete runtime snapshot before JSON rendering.
export type RuntimeSnapshot = {atMs: Int, identity: Any, process: ProcessInfo, eventLoop: EventLoopInfo, gc: Map[Any], activeRequests: Int, inflightStreams: Int, responseBytes: Int, sqlite: List[SqliteState], telemetry: TelemetryInfo?, exportFailures: Int}

## Zeroed process measurements, filled by platform probes when available.
export pure empty_process(start_time_ms: Int) -> ProcessInfo {
  ProcessInfo(cpuUserUs: 0, cpuSystemUs: 0, rssBytes: 0, heapUsedBytes: 0, heapTotalBytes: 0, externalBytes: 0, arrayBuffersBytes: 0, openFds: null, startTimeMs: start_time_ms)
}

## Empty event-loop statistics.
export pure empty_event_loop() -> EventLoopInfo {
  EventLoopInfo(delayP50Ns: 0, delayP99Ns: 0, delayMaxNs: 0, utilization: 0.0)
}

## Build a snapshot from measured parts.
export pure make_snapshot(at_ms: Int, identity: Any, process: ProcessInfo, active_requests: Int, inflight_streams: Int, response_bytes: Int, sqlite: List[SqliteState], telemetry: TelemetryInfo?, export_failures: Int) -> RuntimeSnapshot {
  RuntimeSnapshot(atMs: at_ms, identity:, process:, eventLoop: empty_event_loop(), gc: {}, activeRequests: active_requests, inflightStreams: inflight_streams, responseBytes: response_bytes, sqlite:, telemetry:, exportFailures: export_failures)
}

pure optional_int(value: Any) -> Int? {
  if value == null { return null }
  value.require(Int)?
}

pure render_sqlite(db: SqliteState) -> Result[Map[Any], Error] {
  var checkpoint: Any = null
  if let item = db.checkpoint {
    checkpoint = {busy: item.busy, log: item.log, checkpointed: item.checkpointed}
  }
  Ok({
    statements: db.statements, statementUs: db.statementUs, transactions: db.transactions,
    transactionUs: db.transactionUs, busy: db.busy, rowsRead: null,
    mainBytes: if let value = db.mainBytes { value } else { null },
    walBytes: if let value = db.walBytes { value } else { null },
    checkpoint: checkpoint,
    retentionLatenessMs: if let value = db.retentionLatenessMs { value } else { null }
  })
}

## Render the runtime snapshot JSON returned by /api/v1/runtime.
export proc snapshot_json(snapshot: RuntimeSnapshot) -> Result[Str, Error] {
  let process = {
    cpuUserUs: snapshot.process.cpuUserUs, cpuSystemUs: snapshot.process.cpuSystemUs,
    rssBytes: snapshot.process.rssBytes, heapUsedBytes: snapshot.process.heapUsedBytes,
    heapTotalBytes: snapshot.process.heapTotalBytes, externalBytes: snapshot.process.externalBytes,
    arrayBuffersBytes: snapshot.process.arrayBuffersBytes,
    openFds: if let value = snapshot.process.openFds { value } else { null },
    startTimeMs: snapshot.process.startTimeMs
  }
  let event_loop = {
    delayP50Ns: snapshot.eventLoop.delayP50Ns, delayP99Ns: snapshot.eventLoop.delayP99Ns,
    delayMaxNs: snapshot.eventLoop.delayMaxNs, utilization: snapshot.eventLoop.utilization
  }
  var databases: Map[Any] = {}
  for entry in snapshot.sqlite {
    databases = databases.set(entry.name, render_sqlite(entry)?)
  }
  var telemetry: Any = null
  if let item = snapshot.telemetry {
    telemetry = {admitted: item.admitted, sent: item.sent, dropped: item.dropped, retries: item.retries, queueHigh: item.queueHigh, queued: 0, lastError: null, flushed: 0}
  }
  json.encode({
    atMs: snapshot.atMs, identity: snapshot.identity, process: process, eventLoop: event_loop,
    gc: snapshot.gc, activeRequests: snapshot.activeRequests, inflightStreams: snapshot.inflightStreams,
    responseBytes: snapshot.responseBytes, sqlite: databases, telemetry: telemetry,
    exportFailures: snapshot.exportFailures
  })
}

pure map_or_empty(value: Any) -> Map[Any] {
  let empty: Map[Any] = {}
  match value.require(Map[Any]) {
    Ok(found) => found
    Err(_) => empty
  }
}

## Build the payload stored for one native runtime sample.
export proc native_payload(snapshot: RuntimeSnapshot) -> Result[Str, Error] {
  var identity = map_or_empty(snapshot.identity)
  identity = identity.set("processStartMs", snapshot.process.startTimeMs)
  var metrics: Map[Any] = {}
  metrics = metrics.set("cpu_user_us", snapshot.process.cpuUserUs)
  metrics = metrics.set("cpu_system_us", snapshot.process.cpuSystemUs)
  metrics = metrics.set("rss_bytes", snapshot.process.rssBytes)
  metrics = metrics.set("heap_used_bytes", snapshot.process.heapUsedBytes)
  metrics = metrics.set("heap_total_bytes", snapshot.process.heapTotalBytes)
  metrics = metrics.set("external_bytes", snapshot.process.externalBytes)
  metrics = metrics.set("array_buffers_bytes", snapshot.process.arrayBuffersBytes)
  metrics = metrics.set("open_fds", if let value = snapshot.process.openFds { value } else { null })
  metrics = metrics.set("start_time_ms", snapshot.process.startTimeMs)
  metrics = metrics.set("event_loop_delay_p50_ns", snapshot.eventLoop.delayP50Ns)
  metrics = metrics.set("event_loop_delay_p99_ns", snapshot.eventLoop.delayP99Ns)
  metrics = metrics.set("event_loop_delay_max_ns", snapshot.eventLoop.delayMaxNs)
  metrics = metrics.set("event_loop_utilization", snapshot.eventLoop.utilization)
  var counts: Map[Any] = {}
  var pauses: Map[Any] = {}
  for {key, value} in snapshot.gc {
    let item = value.require(Map[Any])?
    counts = counts.set(key, item.get("count") ?? 0)
    pauses = pauses.set(key, item.get("pauseUs") ?? 0)
  }
  metrics = metrics.set("gc_count", counts)
  metrics = metrics.set("gc_pause_us", pauses)
  metrics = metrics.set("active_requests", snapshot.activeRequests)
  metrics = metrics.set("inflight_streams", snapshot.inflightStreams)
  metrics = metrics.set("response_bytes", snapshot.responseBytes)
  var statements: Map[Any] = {}
  var statement_us: Map[Any] = {}
  var transactions: Map[Any] = {}
  var transaction_us: Map[Any] = {}
  var busy: Map[Any] = {}
  var main_bytes: Map[Any] = {}
  var wal_bytes: Map[Any] = {}
  var lateness: Map[Any] = {}
  var checkpoint_busy: Map[Any] = {}
  var checkpoint_log: Map[Any] = {}
  var checkpoint_done: Map[Any] = {}
  for entry in snapshot.sqlite {
    statements = statements.set(entry.name, entry.statements)
    statement_us = statement_us.set(entry.name, entry.statementUs)
    transactions = transactions.set(entry.name, entry.transactions)
    transaction_us = transaction_us.set(entry.name, entry.transactionUs)
    busy = busy.set(entry.name, entry.busy)
    main_bytes = main_bytes.set(entry.name, if let value = entry.mainBytes { value } else { null })
    wal_bytes = wal_bytes.set(entry.name, if let value = entry.walBytes { value } else { null })
    lateness = lateness.set(entry.name, if let value = entry.retentionLatenessMs { value } else { null })
    if let check = entry.checkpoint {
      checkpoint_busy = checkpoint_busy.set(entry.name, check.busy)
      checkpoint_log = checkpoint_log.set(entry.name, check.log)
      checkpoint_done = checkpoint_done.set(entry.name, check.checkpointed)
    } else {
      checkpoint_busy = checkpoint_busy.set(entry.name, null)
      checkpoint_log = checkpoint_log.set(entry.name, null)
      checkpoint_done = checkpoint_done.set(entry.name, null)
    }
  }
  metrics = metrics.set("sqlite_statements", statements)
  metrics = metrics.set("sqlite_statement_us", statement_us)
  metrics = metrics.set("sqlite_transactions", transactions)
  metrics = metrics.set("sqlite_transaction_us", transaction_us)
  metrics = metrics.set("sqlite_busy", busy)
  metrics = metrics.set("sqlite_main_bytes", main_bytes)
  metrics = metrics.set("sqlite_wal_bytes", wal_bytes)
  metrics = metrics.set("sqlite_retention_lateness_ms", lateness)
  metrics = metrics.set("sqlite_checkpoint_busy", checkpoint_busy)
  metrics = metrics.set("sqlite_checkpoint_log", checkpoint_log)
  metrics = metrics.set("sqlite_checkpoint_checkpointed", checkpoint_done)
  if let item = snapshot.telemetry {
    metrics = metrics.set("telemetry_admitted", item.admitted)
    metrics = metrics.set("telemetry_sent", item.sent)
    metrics = metrics.set("telemetry_dropped", item.dropped)
    metrics = metrics.set("telemetry_retried", item.retries)
    metrics = metrics.set("telemetry_queue_high", item.queueHigh)
  } else {
    metrics = metrics.set("telemetry_admitted", null)
    metrics = metrics.set("telemetry_sent", null)
    metrics = metrics.set("telemetry_dropped", null)
    metrics = metrics.set("telemetry_retried", null)
    metrics = metrics.set("telemetry_queue_high", null)
  }
  json.encode({identity: identity, families: metrics})
}

## Record one snapshot into the native metrics store.
export proc sample_snapshot(db: SqliteDb, state: metrics_store.StoreState, snapshot: RuntimeSnapshot) -> Result[metrics_store.StoreState, Error] {
  let payload = native_payload(snapshot)?
  metrics_store.record(db, state, snapshot.atMs, payload)
}

proc read_number(path: Path) -> Int? {
  match path.read_text() {
    Ok(text) => text.trim().parse_int()?
    Err(_) => null
  }
}

proc boot_time_ms() -> Int? {
  match p"/proc/stat".read_text() {
    Ok(text) => {
      var found: Int? = null
      for line in text.lines() {
        if line.starts_with("btime ") {
          found = line[6..].trim().parse_int()? * 1000
        }
      }
      found
    }
    Err(_) => null
  }
}

## Measure this process on Linux from procfs, with honest fallbacks elsewhere.
export proc measure_process(now_ms: Int) -> ProcessInfo {
  var start_time = now_ms
  let stat = match p"/proc/self/stat".read_text() {
    Ok(text) => text
    Err(_) => null
  }
  guard let content = stat else {
    return empty_process(now_ms)
  }
  var close: Int? = null
  for i in range(content.count_chars()) {
    if content[i..i + 1] == ")" { close = i }
  }
  guard let end = close else { return empty_process(now_ms) }
  let tail = content[end + 1..].trim()
  let fields = tail.fields()
  var cpu_user = 0
  var cpu_system = 0
  var rss = 0
  if let Ok(limit) = system.execution_units() {
    if fields.len() > 21 {
      let ticks = limit.clock_ticks_per_second
      if let Ok(utime) = fields[11].parse_int() { cpu_user = utime * 1000000 / ticks }
      if let Ok(stime) = fields[12].parse_int() { cpu_system = stime * 1000000 / ticks }
      if let Ok(pages) = fields[21].parse_int() { rss = pages * limit.page_size_bytes }
      if let Ok(launched) = fields[19].parse_int() {
        if let boot = boot_time_ms() { start_time = boot + launched * 1000 / ticks }
      }
    }
  }
  let open_fds: Int? = match fs.children(p"/proc/self/fd") {
    Ok(items) => items |> count()
    Err(_) => null
  }
  ProcessInfo(cpuUserUs: cpu_user, cpuSystemUs: cpu_system, rssBytes: rss, heapUsedBytes: 0, heapTotalBytes: 0, externalBytes: 0, arrayBuffersBytes: 0, openFds: open_fds, startTimeMs: start_time)
}

## File size matching Node's size(): 0 when missing, null on other errors.
export proc file_size(path: Path) -> Int? {
  match path.metadata() {
    Ok(info) => info.size
    Err(_) => {
      match path.exists() {
        Ok(true) => null
        Ok(false) => 0
        Ok(_) => null
        Err(_) => null
      }
    }
  }
}

## Build one sqlite database snapshot entry including main and WAL sizes.
export proc sqlite_entry(name: Str, path: Path, statements: Int, statement_us: Int, transactions: Int, transaction_us: Int, busy: Int, checkpoint: CheckpointInfo?, retention_lateness_ms: Int?) -> SqliteState {
  let main = file_size(path)
  let wal = file_size(fp"{path}-wal")
  SqliteState(name:, statements:, statementUs: statement_us, transactions:, transactionUs: transaction_us, busy:, mainBytes: main, walBytes: wal, checkpoint:, retentionLatenessMs: retention_lateness_ms)
}
