##! Native runtime metrics catalog, store, and HTTP reads.
use query
use transport

const RETENTION_MS = 86400000
const EXPIRY_INTERVAL_MS = 3600000
const NATIVE_SERIES_CAP = 8640
const RUNTIME_METRICS_SERVICE = "stats-infra"

## Unknown native metric family.
export error MetricError = UnknownFamily

## In-memory expiry bookkeeping for a store handle.
export type StoreState = {trimmed: Bool, expiredAt: Int?}
# A stored native sample row.
type SampleRow = {at_ms: Int, payload: Str}

type MetricEntry = {name: Str, kind: Str}

## Metric names and their types in catalog order.
export pure catalog() -> List[MetricEntry] {
  [
    MetricEntry(name: "cpu_user_us", kind: "counter"), MetricEntry(name: "cpu_system_us", kind: "counter"), MetricEntry(name: "rss_bytes", kind: "gauge"),
    MetricEntry(name: "heap_used_bytes", kind: "gauge"), MetricEntry(name: "heap_total_bytes", kind: "gauge"), MetricEntry(name: "external_bytes", kind: "gauge"),
    MetricEntry(name: "array_buffers_bytes", kind: "gauge"), MetricEntry(name: "open_fds", kind: "gauge"), MetricEntry(name: "start_time_ms", kind: "gauge"),
    MetricEntry(name: "event_loop_delay_p50_ns", kind: "gauge"), MetricEntry(name: "event_loop_delay_p99_ns", kind: "gauge"),
    MetricEntry(name: "event_loop_delay_max_ns", kind: "gauge"), MetricEntry(name: "event_loop_utilization", kind: "gauge"),
    MetricEntry(name: "gc_count", kind: "counter"), MetricEntry(name: "gc_pause_us", kind: "counter"), MetricEntry(name: "active_requests", kind: "gauge"),
    MetricEntry(name: "inflight_streams", kind: "gauge"), MetricEntry(name: "response_bytes", kind: "counter"), MetricEntry(name: "sqlite_statements", kind: "counter"),
    MetricEntry(name: "sqlite_statement_us", kind: "counter"), MetricEntry(name: "sqlite_transactions", kind: "counter"),
    MetricEntry(name: "sqlite_transaction_us", kind: "counter"), MetricEntry(name: "sqlite_busy", kind: "counter"), MetricEntry(name: "sqlite_main_bytes", kind: "gauge"),
    MetricEntry(name: "sqlite_wal_bytes", kind: "gauge"), MetricEntry(name: "sqlite_retention_lateness_ms", kind: "gauge"),
    MetricEntry(name: "sqlite_checkpoint_busy", kind: "gauge"), MetricEntry(name: "sqlite_checkpoint_log", kind: "gauge"),
    MetricEntry(name: "sqlite_checkpoint_checkpointed", kind: "gauge"), MetricEntry(name: "telemetry_admitted", kind: "counter"),
    MetricEntry(name: "telemetry_sent", kind: "counter"), MetricEntry(name: "telemetry_dropped", kind: "counter"),
    MetricEntry(name: "telemetry_retried", kind: "counter"), MetricEntry(name: "telemetry_queue_high", kind: "gauge"),
  ]
}

## Whether the native metrics catalog names this family.
export pure known_family(name: Str) -> Bool {
  [item for item in catalog() if item.name == name].len() > 0
}

## Catalog as JSON for the runtime identity's schema catalog count.
export pure catalog_json() -> Result[Str, Error] {
  var entries: List[Str] = []
  for item in catalog() {
    let kind = if item.kind == "counter" { "counter" } else { "gauge" }
    entries += [f"{json.encode(item.name)?}:{{\"source\":\"node\",\"type\":\"{kind}\",\"form\":\"decimal\"}}"]
  }
  Ok("{" + entries.join(",") + "}")
}

## Fresh per-handle expiry state.
export pure default_state() -> StoreState {
  StoreState(trimmed: false, expiredAt: null)
}

## Create the native runtime sample table when absent.
export proc initialize(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute("CREATE TABLE IF NOT EXISTS native_runtime_samples (at_ms INTEGER PRIMARY KEY, payload TEXT NOT NULL)")?
}

## Record one runtime sample, expiring old rows at most once an hour and trimming the initial overflow.
export proc record(db: SqliteDb, current: StoreState, at_ms: Int, payload: Str) -> Result[StoreState, Error] {
  let expire = if let previous = current.expiredAt { at_ms - previous >= EXPIRY_INTERVAL_MS or previous - at_ms >= EXPIRY_INTERVAL_MS } else { true }
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let _ = db.execute("INSERT OR REPLACE INTO native_runtime_samples VALUES (?, ?)", [at_ms, payload])?
  if expire {
    let _ = db.execute("DELETE FROM native_runtime_samples WHERE at_ms <= ?", [at_ms - RETENTION_MS])?
  }
  if !current.trimmed {
    let _ = db.execute(f"DELETE FROM native_runtime_samples WHERE at_ms IN (SELECT at_ms FROM native_runtime_samples ORDER BY at_ms DESC LIMIT -1 OFFSET {NATIVE_SERIES_CAP})")?
  }
  db.commit()
  let expired_at = if expire { at_ms } else { current.expiredAt }
  Ok(StoreState(trimmed: true, expiredAt: expired_at))
}

## Validate and serialize one native series read; unknown families fail typed.
export proc series_json(db: SqliteDb, family: Str, from_ms: Int, to_ms: Int) -> Result[Str, Error] {
  if !known_family(family) { return Err(MetricError.UnknownFamily("unknown native metric family")) }
  let stored = sqlite.rows(db, "SELECT at_ms, payload FROM native_runtime_samples WHERE at_ms >= ? AND at_ms <= ? ORDER BY at_ms DESC LIMIT ?", [from_ms, to_ms, NATIVE_SERIES_CAP])?.require(List[SampleRow])?
  let rows = [stored[stored.len() - 1 - i] for i in range(stored.len())]
  var identities: List[Any] = []
  var index_of: Map[Int] = {}
  var points: List[Str] = []
  for row in rows {
    let decoded = json.decode(row.payload)?
    guard let payload = decoded.require(Map[Any]) else { fail "invalid native runtime payload" }
    let identity: Any = if "identity" in payload { payload.get("identity")? } else { null }
    let identity_key = json.encode(identity)?
    var index = -1
    if identity_key in index_of {
      index = index_of.get(identity_key)?
    } else {
      index = identities.len()
      identities += [identity]
      index_of = index_of.set(identity_key, index)
    }
    var value: Any = null
    if "families" in payload {
      let raw_families = payload.get("families")?
      if let Ok(families) = raw_families.require(Map[Any]) {
        if family in families { value = families.get(family)? }
      }
    }
    points += [f"{{\"atMs\":{row.at_ms},\"identity\":{index},\"value\":{json.encode(value)?}}}"]
  }
  let identity_items = [json.encode(identity)? for identity in identities]
  Ok(f"{{\"family\":{json.encode(family)?},\"fromMs\":{from_ms},\"toMs\":{to_ms},\"identities\":[{identity_items.join(",")}],\"points\":[{points.join(",")}]}}")
}

pure error_body(code: Str, message: Str) -> transport.Response {
  let body = f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}"
  transport.Response(status: 400, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

## Handle metrics health and native series requests after external authorization.
export proc handle(db: SqliteDb, method: Str, target: Str) -> Result[transport.Response, Error] {
  let path = target.split("?")[0]
  if method == "GET" and path == "/health" {
    let _ = sqlite.rows(db, "SELECT at_ms FROM native_runtime_samples LIMIT 1")?
    return Ok(transport.Response(status: 200, media: "application/json", body: b"{\"status\":\"ok\"}", retry_after_seconds: null))
  }
  if method == "GET" and path == "/native" {
    let items = query.params(target)
    let family = query.first(items, "family")
    let keys = query.keys(items)
    let has_from = "from" in keys
    let has_to = "to" in keys
    guard let chosen = family else {
      return Ok(error_body("invalid_request", "invalid native series window"))
    }
    if !has_from or !has_to {
      return Ok(error_body("invalid_request", "invalid native series window"))
    }
    let from_text = query.first(items, "from") ?? ""
    let to_text = query.first(items, "to") ?? ""
    guard let from_ms = query.number_value(from_text) else {
      return Ok(error_body("invalid_request", "invalid native series window"))
    }
    guard let to_ms = query.number_value(to_text) else {
      return Ok(error_body("invalid_request", "invalid native series window"))
    }
    if from_ms < 0 or to_ms < from_ms {
      return Ok(error_body("invalid_request", "invalid native series window"))
    }
    match series_json(db, chosen, from_ms, to_ms) {
      Ok(body) => Ok(transport.Response(status: 200, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null))
      Err(MetricError.UnknownFamily {..}) => Ok(error_body("unknown_family", "unknown native metric family"))
      Err(error) => Err(error)
    }
  } else {
    Ok(transport.Response(status: 404, media: "application/json", body: b"", retry_after_seconds: null))
  }
}
