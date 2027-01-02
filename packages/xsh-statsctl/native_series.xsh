##! Decode and render the native runtime series produced by the Node receiver.
use display

## A native-series response is invalid or outside the supported producer subset.
export error NativeSeriesError = InvalidSeries | InvalidSample | Unsupported

## Native metric family names shared by the query, decoder, and help.
export enum NativeFamily: Str {
  CpuUser = "cpu_user_us", CpuSystem = "cpu_system_us", Rss = "rss_bytes", HeapUsed = "heap_used_bytes", HeapTotal = "heap_total_bytes", External = "external_bytes", ArrayBuffers = "array_buffers_bytes", OpenFds = "open_fds", StartTime = "start_time_ms", LoopP50 = "event_loop_delay_p50_ns", LoopP99 = "event_loop_delay_p99_ns", LoopMax = "event_loop_delay_max_ns", LoopUtilization = "event_loop_utilization", GcCount = "gc_count", GcPause = "gc_pause_us", ActiveRequests = "active_requests", InflightStreams = "inflight_streams", ResponseBytes = "response_bytes", SqliteStatements = "sqlite_statements", SqliteStatementUs = "sqlite_statement_us", SqliteTransactions = "sqlite_transactions", SqliteTransactionUs = "sqlite_transaction_us", SqliteBusy = "sqlite_busy", SqliteMainBytes = "sqlite_main_bytes", SqliteWalBytes = "sqlite_wal_bytes", SqliteRetention = "sqlite_retention_lateness_ms", SqliteCheckpointBusy = "sqlite_checkpoint_busy", SqliteCheckpointLog = "sqlite_checkpoint_log", SqliteCheckpointed = "sqlite_checkpoint_checkpointed", TelemetryAdmitted = "telemetry_admitted", TelemetrySent = "telemetry_sent", TelemetryDropped = "telemetry_dropped", TelemetryRetried = "telemetry_retried", TelemetryQueueHigh = "telemetry_queue_high"
}

## Families in the incumbent catalog's display order.
export pure families() -> List[NativeFamily] {
  [.CpuUser, .CpuSystem, .Rss, .HeapUsed, .HeapTotal, .External, .ArrayBuffers, .OpenFds, .StartTime, .LoopP50, .LoopP99, .LoopMax, .LoopUtilization, .GcCount, .GcPause, .ActiveRequests, .InflightStreams, .ResponseBytes, .SqliteStatements, .SqliteStatementUs, .SqliteTransactions, .SqliteTransactionUs, .SqliteBusy, .SqliteMainBytes, .SqliteWalBytes, .SqliteRetention, .SqliteCheckpointBusy, .SqliteCheckpointLog, .SqliteCheckpointed, .TelemetryAdmitted, .TelemetrySent, .TelemetryDropped, .TelemetryRetried, .TelemetryQueueHigh]
}

## Resolve one catalog family at the JSON or CLI boundary.
export pure parse_family(value: Str) -> NativeFamily? {
  guard let family = value.require(NativeFamily) else { return null }
  family
}

enum Number { Whole(Int), Fraction(Float) }
enum Value { NullValue, Scalar(Number), Fields(List[MetricField]) }
enum StringField { Missing, NullString, Present(Str) }
enum TimeField { MissingTime, NullTime, PresentTime(Int) }
enum SchemaField: Str { Installation = "installation", ApplicationEvents = "applicationEvents", Metrics = "metrics", MetricsCatalog = "metricsCatalog", Observations = "observations" }
enum SchemaValue { NullSchema, StringSchema(Str), NumberSchema(Number), BoolSchema(Bool) }
enum SchemaFields { MissingSchemas, NullSchemas, PresentSchemas(List[SchemaEntry]) }
type MetricField = {name: Str, value: Number?}
type SchemaEntry = {name: SchemaField, value: SchemaValue}
type Identity = {release: StringField, source_commit: StringField, node: StringField, process_start: TimeField, schemas: SchemaFields}
type Point = {atMs: Int, identity: Identity?, value: Value}
type Series = {family: NativeFamily, fromMs: Int, toMs: Int, points: List[Point]}

pure integer(value: Any) -> Result[Int, Error] {
  if let Ok(number) = value.require(Int) {
    fail "integer outside JavaScript safe range" if number < -9007199254740991 or number > 9007199254740991
    return Ok(number)
  }
  let number = value.require(Float)?
  fail "integer outside JavaScript safe range" if number < -9007199254740991.0 or number > 9007199254740991.0
  let result = number.floor()?
  fail "expected integer" if number != result.float()
  Ok(result)
}

pure numeric(value: Any) -> Result[Float, Error] {
  if let Ok(integer_value) = value.require(Int) {
    fail "unsupported native series number" if integer_value < -9007199254740991 or integer_value > 9007199254740991
    return Ok(integer_value.float())
  }
  value.require()
}

pure normalize_number(value: Any) -> Result[Number, Error] {
  if let Ok(integer_value) = value.require(Int) { let _ = numeric(value)?; return Ok(.Whole(integer_value)) }
  let number = numeric(value)?
  if number >= -9007199254740991.0 and number <= 9007199254740991.0 {
    let integer_value = number.floor()?
    return Ok(.Whole(integer_value)) when integer_value.float() == number
  }
  Ok(.Fraction(number))
}

pure number_json(value: Number) -> Any {
  match value { Whole(number) => number, Fraction(number) => number }
}

# JS uses fixed notation in [1e-6, 1e21) and scientific notation outside it.
pure number_text(value: Float) -> Result[Str, Error] {
  return Ok("0") when value == 0.0
  let sign = if value < 0.0 { "-" } else { "" }
  let magnitude = value.abs()
  let digits = f"{magnitude}"
  return Ok(sign + digits) when magnitude >= 0.000001 and magnitude < 1e21
  if magnitude < 0.000001 {
    var start = 2
    while start < digits.byte_len() and digits[start..start + 1] == "0" { start += 1 }
    fail "unsupported number" if start >= digits.byte_len()
    let exponent = start - 1
    let tail = digits[start + 1..]
    let fraction = if tail.is_empty() { "" } else { "." + tail }
    return Ok(f"{sign}{digits[start..start + 1]}{fraction}e-{exponent}")
  }
  var end = digits.byte_len()
  while end > 1 and digits[end - 1..end] == "0" { end -= 1 }
  let exponent = digits.byte_len() - 1
  let fraction = if end == 1 { "" } else { "." + digits[1..end] }
  Ok(f"{sign}{digits[0..1]}{fraction}e+{exponent}")
}

pure normalize_value(value: Any, names: List[Str]?) -> Result[Value, Error] {
  return Ok(.NullValue) when value == null
  return Ok(.Scalar(normalize_number(value)?)) when value is Int or value is Float
  let fields = value.require(Map[Any])?
  let keys = if names != null { names } else { collect { for {key, value: _} in fields { yield key } } }
  var seen = []
  let result: List[MetricField] = collect {
    for name in keys {
      fail "unsupported duplicate metric key" if name in seen
      seen += [name]
      let item = fields.get(name)?
      yield MetricField(name:, value: if item == null { null } else { normalize_number(item)? })
    }
  }
  Ok(.Fields(result))
}

pure string_field(fields: Map[Any], key: Str) -> Result[StringField, Error] {
  return Ok(.Missing) unless key in fields
  let value = fields.get(key)?
  return Ok(.NullString) when value == null
  Ok(.Present(value.require()?))
}

pure decode_identity(value: Any) -> Result[Identity?, Error] {
  return Ok(null) when value == null
  let fields = value.require(Map[Any])?
  for {key, value: _} in fields {
    fail "unsupported native identity field" if key not in ["release", "sourceCommit", "node", "processStartMs", "schemas"]
  }
  let started_value: TimeField = if "processStartMs" not in fields { .MissingTime } else if fields.get("processStartMs")? == null { .NullTime } else { .PresentTime(integer(fields.get("processStartMs")?)?) }
  var schemas: SchemaFields = .MissingSchemas
  if "schemas" in fields {
    let raw = fields.get("schemas")?
    if raw == null { schemas = .NullSchemas } else {
      let values = raw.require(Map[Any])?
      let entries: List[SchemaEntry] = collect {
        for {key, value: item} in values {
          let name = key.require(SchemaField)?
          let typed: SchemaValue = if item == null { .NullSchema } else if let Ok(text) = item.require(Str) { .StringSchema(text) } else if let Ok(flag) = item.require(Bool) { .BoolSchema(flag) } else { .NumberSchema(normalize_number(item)?) }
          yield SchemaEntry(name:, value: typed)
        }
      }
      schemas = .PresentSchemas(entries)
    }
  }
  Ok(Identity(release: string_field(fields, "release")?, source_commit: string_field(fields, "sourceCommit")?, node: string_field(fields, "node")?, process_start: started_value, schemas:))
}

pure decode(body: Str) -> Result[Series, Error] {
  let input = json.decode(body)?
  if input == null or input is Str or input is Int or input is Float or input is Bool {
    return Err(NativeSeriesError.InvalidSeries("expected a native series object"))
  }
  guard let root = input.require(Map[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let raw_family = (root.get("family") ?? null).require(Str) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let family = parse_family(raw_family) else { return Err(NativeSeriesError.Unsupported("unsupported native series value")) }
  guard let from = integer(root.get("fromMs") ?? null) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let to = integer(root.get("toMs") ?? null) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let identities = (root.get("identities") ?? null).require(List[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let values = (root.get("points") ?? null).require(List[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  fail "unsupported native series size" if values.len() > 8640
  let start = if values.len() > 50 { values.len() - 50 } else { 0 }
  let points: List[Point] = collect {
    for i in range(values.len()) {
      let value = values[i]
      guard let row = value.require(Map[Any]) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      guard let at = integer(row.get("atMs") ?? null) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      guard let index = integer(row.get("identity") ?? null) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      if index < 0 or index >= identities.len() or "value" not in row { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      guard let identity = decode_identity(identities[index]) else { return Err(NativeSeriesError.Unsupported("unsupported native series value")) }
      let raw = row.get("value")?
      let names = if i >= start and raw is Map[Any] { json.declared_keys(body, path: ["points", i, "value"])? } else { null }
      guard let metric = normalize_value(raw, names) else { return Err(NativeSeriesError.Unsupported("unsupported native series value")) }
      yield Point(atMs: at, identity:, value: metric)
    }
  }
  Ok(Series(family:, fromMs: from, toMs: to, points:))
}

pure display_number(value: Number) -> Result[Str, Error] {
  number_text(match value { Whole(number) => number.float(), Fraction(number) => number })
}

pure display_metric(value: Value) -> Result[Str, Error] {
  match value {
    NullValue => Ok("-")
    Scalar(number) => display_number(number)
    Fields(fields) => {
      let entries: List[Str] = collect {
        for field in fields {
          let text = if field.value == null { "null" } else { display_number(field.value)? }
          yield json.encode(field.name)? + ":" + text
        }
      }
      Ok("{" + entries.join(",") + "}")
    }
  }
}

proc timestamp(value: Int) -> Result[Str, Error] {
  fail "unsupported native series timestamp" if value < 0 or value > 8640000000000000
  let text = display.timestamp(value)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

pure identity_text(value: StringField) -> Str {
  match value { Missing | NullString => "-", Present(text) => text }
}

proc started(value: TimeField) -> Result[Str, Error] {
  match value { MissingTime | NullTime => Ok("-"), PresentTime(ms) => timestamp(ms) }
}

pure set_string(output: Map[Any], key: Str, value: StringField) -> Map[Any] {
  match value { Missing => output, NullString => output.set(key, null), Present(text) => output.set(key, text) }
}

pure identity_json(value: Identity?) -> Any {
  guard value != null else { return null }
  var result: Map[Any] = {}
  result = set_string(result, "release", value.release)
  result = set_string(result, "sourceCommit", value.source_commit)
  result = set_string(result, "node", value.node)
  match value.process_start {
    MissingTime => {}
    NullTime => { result = result.set("processStartMs", null) }
    PresentTime(ms) => { result = result.set("processStartMs", ms) }
  }
  match value.schemas {
    MissingSchemas => {}
    NullSchemas => { result = result.set("schemas", null) }
    PresentSchemas(entries) => {
      var schemas: Map[Any] = {}
      for entry in entries {
        let key = f"{entry.name}"
        let item: Any = match entry.value { NullSchema => null, StringSchema(text) => text, NumberSchema(number) => number_json(number), BoolSchema(flag) => flag }
        schemas[key] = item
      }
      result = result.set("schemas", schemas)
    }
  }
  result
}

pure metric_json(value: Value) -> Any {
  match value {
    NullValue => null
    Scalar(number) => number_json(number)
    Fields(fields) => {
      var result: Map[Any] = {}
      for field in fields { result[field.name] = if field.value == null { null } else { number_json(field.value) } }
      result
    }
  }
}

## Decode a raw native series and print the reference text unless machine output is requested.
export proc render(body: Str, machine: Bool) -> Result[Map[Any], Error] {
  let series = decode(body)?
  let from = timestamp(series.fromMs)?
  let to = timestamp(series.toMs)?
  # The Node command renders even for JSON, so validate all displayed timestamps first.
  let start = if series.points.len() > 50 { series.points.len() - 50 } else { 0 }
  var rows = [["time", "value", "release", "source", "node", "started"]]
  for i in range(series.points.len()) {
    guard i >= start else { continue }
    let point = series.points[i]
    let identity = point.identity
    rows += [[timestamp(point.atMs)?, display_metric(point.value)?, if identity == null { "-" } else { identity_text(identity.release) }, if identity == null { "-" } else { identity_text(identity.source_commit) }, if identity == null { "-" } else { identity_text(identity.node) }, if identity == null { "-" } else { started(identity.process_start)? }]]
  }
  if !machine {
    if series.points.is_empty() { print f"no native {series.family} samples from {from} to {to}" } else {
      let count = series.points.len()
      print f"native {series.family} from {from} to {to}, {count} sample(s), newest last"
      display.table(rows)
    }
  }
  let points: List[Map[Any]] = [{atMs: point.atMs, identity: identity_json(point.identity), value: metric_json(point.value)} for point in series.points]
  Ok({family: series.family, fromMs: series.fromMs, toMs: series.toMs, points: points})
}
