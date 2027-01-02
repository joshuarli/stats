##! Strict statsctl-policy/1 parsing for verify.
use display
use paths
use remote

const POLICY_SCHEMA = "statsctl-policy/1"
const MIN_CHANGE_PERCENT = 10
const MAX_POLICY_BYTES = 65536

# Level metrics in the reference order: metric, floor, source.
pure level_metrics() -> List[List[Any]] {
  [
    ["host.cpu", 2, "hosts"], ["service.cpu", 0.02, "cgroup"], ["host.memory", 2, "hosts"],
    ["service.memory", 1048576, "cgroup"], ["host.pressure.cpu", 1, "hosts"],
    ["host.pressure.memory", 1, "hosts"], ["host.pressure.io", 1, "hosts"],
    ["host.net", 1024, "hosts"], ["host.disk", 1024, "hosts"], ["service.io", 1024, "cgroup"],
    ["probe.health.ms", 10, "probe"], ["probe.health.failure", 1, "probe"],
  ]
}

# Work metrics in the reference order: metric, floor, needs_work.
pure work_metrics() -> List[List[Any]] {
  [
    ["application.duration", 1, false], ["application.failure", 1, false],
    ["application.durationPerWork", 0.01, true], ["application.cpuPerWork", 0.0001, true],
    ["application.ioPerWork", 1, true],
  ]
}

pure metric_names() -> List[Str] {
  [item[0].require(Str) ?? "" for item in level_metrics()] + [item[0].require(Str) ?? "" for item in work_metrics()]
}

pure floor_for(metric: Str) -> Float? {
  for item in level_metrics() { if item[0].require(Str)? == metric { return item[1].require(Float) ?? (item[1].require(Int)?.float()) } }
  for item in work_metrics() { if item[0].require(Str)? == metric { return item[1].require(Float) ?? (item[1].require(Int)?.float()) } }
  null
}

## The data source a level policy metric names, or null for a work metric.
export pure source_for(metric: Str) -> Str? {
  for item in level_metrics() { if item[0].require(Str)? == metric { return item[2].require(Str)? } }
  null
}

## Whether a work metric takes a work key.
export pure needs_work(metric: Str) -> Bool {
  for item in work_metrics() { if item[0].require(Str)? == metric { return item[2].require(Bool)? } }
  false
}

pure number(value: Any, name: Str) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  guard let decimal = value.require(Float) else { fail f"{name} must be a finite number" }
  fail f"{name} must be a finite number" if decimal - decimal != 0.0
  Ok(decimal)
}

pure record(value: Any, where: Str) -> Result[Map[Any], Error] {
  guard let fields = value.require(Map[Any]) else { fail f"{where} must be an object" }
  Ok(fields)
}

pure text_field(fields: Map[Any], key: Str, min: Int, max: Int) -> Result[Str, Error] {
  guard let value = (fields.get(key) ?? null).require(Str) ?? null else {
    fail f"{key} must be a trimmed string of {min} to {max} characters"
  }
  fail f"{key} must be a trimmed string of {min} to {max} characters" if value.trim() != value or display.width(value) < min or display.width(value) > max
  Ok(value)
}

pure one_of(value: Any, allowed: List[Str], name: Str) -> Result[Str, Error] {
  if let text = value.require(Str) ?? null {
    if text in allowed { return Ok(text) }
  }
  let joined = allowed.join(", ")
  Err(remote.usage(f"{name} must be one of {joined}"))
}

proc parse_text(source: Str) -> Result[Map[Any], Error] {
  let size = bytes.from_text(source).len()
  if size > MAX_POLICY_BYTES { return Err(remote.usage(f"the policy is larger than {MAX_POLICY_BYTES} bytes")) }
  let decoded = json.decode(source)
  if decoded is Err(_) { return Err(remote.usage("the policy is not valid JSON")) }
  let parsed = decoded?
  let fields = match record(parsed, "the policy") {
    Ok(value) => value
    Err(problem) => { return Err(remote.usage(problem.message)) }
  }
  let allowed = ["schema", "id", "hypothesis", "service", "metric", "operation", "work", "direction", "minChangePercent", "floor", "window"]
  for {key, value: _} in fields {
    if key not in allowed { return Err(remote.usage(f"the policy has unknown field {key}")) }
  }
  if (fields.get("schema") ?? null) != POLICY_SCHEMA { return Err(remote.usage(f"schema must be {POLICY_SCHEMA}")) }
  let id = match text_field(fields, "id", 1, 64) { Ok(value) => value, Err(problem) => { return Err(remote.usage(problem.message)) } }
  if !rx"^[a-z][a-z0-9-]*$".matches(id) { return Err(remote.usage("id must be lowercase letters, digits, and hyphens, starting with a letter")) }
  let hypothesis = match text_field(fields, "hypothesis", 10, 500) { Ok(value) => value, Err(problem) => { return Err(remote.usage(problem.message)) } }
  let service = match text_field(fields, "service", 1, 32) { Ok(value) => value, Err(problem) => { return Err(remote.usage(problem.message)) } }
  if !rx"^[a-z][a-z0-9-]{0,31}$".matches(service) { return Err(remote.usage("service must be a service name such as stats-node")) }
  let raw_metric = fields.get("metric") ?? null
  let metric: Str = if let text = raw_metric.require(Str) ?? null { text } else { "" }
  let is_level = floor_for(metric) != null and source_for(metric) != null
  let is_work = ![item for item in work_metrics() if item[0].require(Str)? == metric].is_empty()
  if !is_level and !is_work {
    let joined = metric_names().join(", ")
    return Err(remote.usage(f"metric must be one of {joined}"))
  }
  var operation: Str? = null
  var work_key: Str? = null
  if is_level {
    if "operation" in fields or "work" in fields {
      return Err(remote.usage(f"{metric} is a resource-level metric; remove operation and work"))
    }
  } else {
    let raw_operation = fields.get("operation") ?? null
    guard let op_text = raw_operation.require(Str) ?? null else {
      return Err(remote.usage("operation must be a 1-64 character lowercase operation label starting with a letter"))
    }
    if !rx"^[a-z][A-Za-z0-9_.-]{0,63}$".matches(op_text) {
      return Err(remote.usage("operation must be a 1-64 character lowercase operation label starting with a letter"))
    }
    operation = op_text
    if needs_work(metric) {
      let raw_work = fields.get("work") ?? null
      guard let work_text = raw_work.require(Str) ?? null else {
        return Err(remote.usage("work must be a 1-32 character lowercase work key starting with a letter"))
      }
      if !rx"^[a-z][a-z0-9_]{0,31}$".matches(work_text) {
        return Err(remote.usage("work must be a 1-32 character lowercase work key starting with a letter"))
      }
      work_key = work_text
    } else if "work" in fields {
      return Err(remote.usage(f"{metric} is per successful event; remove work"))
    }
  }
  let direction = match one_of(fields.get("direction") ?? null, ["decrease", "increase"], "direction") {
    Ok(value) => value
    Err(problem) => { return Err(remote.usage(problem.message)) }
  }
  let min_change = match number(fields.get("minChangePercent") ?? null, "minChangePercent") {
    Ok(value) => value
    Err(problem) => { return Err(remote.usage(problem.message)) }
  }
  if min_change < MIN_CHANGE_PERCENT.float() {
    return Err(remote.usage(f"minChangePercent must be at least {MIN_CHANGE_PERCENT}; a lower bar is not evidence"))
  }
  if min_change > 1000.0 { return Err(remote.usage("minChangePercent must be at most 1000")) }
  let window = match one_of(fields.get("window") ?? null, ["1h", "6h", "24h"], "window") {
    Ok(value) => value
    Err(problem) => { return Err(remote.usage(problem.message)) }
  }
  let minimum = floor_for(metric) ?? 0.0
  let floor_value = match number(fields.get("floor") ?? null, "floor") {
    Ok(value) => value
    Err(problem) => { return Err(remote.usage(problem.message)) }
  }
  if floor_value < minimum {
    let shown = if minimum == (minimum.floor()?.float() ?? 0.0) { f"{minimum.floor()?}" } else { f"{minimum}" }
    return Err(remote.usage(f"floor for {metric} must be at least its default {shown}"))
  }
  Ok({
    schema: POLICY_SCHEMA, id: id, hypothesis: hypothesis, service: service, metric: metric,
    operation: operation, work: work_key, direction: direction, minChangePercent: min_change, floor: floor_value, window: window,
  })
}

## Read and validate one policy file relative to the invocation directory.
export proc read_policy(file: Str) -> Result[Map[Any], Error] {
  let path = paths.resolve(file)?
  let shown = path.display()
  let inspected = fs.stat(path, follow_symlinks: true)
  if inspected is Err(_) { return Err(remote.usage(f"cannot open the policy file {shown}")) }
  let info = inspected?
  if info.kind != "file" or info.size > MAX_POLICY_BYTES {
    return Err(remote.usage(f"the policy file {shown} must be a regular file of at most {MAX_POLICY_BYTES} bytes"))
  }
  let raw = match path.read_bytes() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(f"cannot open the policy file {shown}")) }
  }
  let text = match raw.utf8() {
    Ok(value) => value
    Err(_) => { return Err(remote.failure(2, "policy_invalid", f"{shown}: the policy is not valid JSON")) }
  }
  match parse_text(text) {
    Ok(value) => Ok(value)
    Err(problem) => Err(remote.failure(2, "policy_invalid", f"{shown}: {problem.message}"))
  }
}
