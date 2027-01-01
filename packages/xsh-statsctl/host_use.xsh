##! Validate host usage and derive the reference constraint judgments.
use display

type Level = {mean: Float, peak: Float}
type Timing = {hostId: Str, fromMs: Any, toMs: Any, bucketMs: Any, buckets: Any, coveredMs: Any, expectedMs: Any, unavailable: List[Any]}
enum Resource { CpuUsed, CpuSteal, CpuWaiting, MemoryUsed, MemoryWaiting, IoWaiting, Disk, Filesystem }
enum Measure { Mean, Peak }
type Threshold = {resource: Resource, measure: Measure, value: Int}
## A malformed or mismatched usage endpoint response.
export error UsageError = Invalid | InvalidField(field: Str) | Identity(described: Str)

pure resource_key(resource: Resource) -> Str {
  match resource { CpuUsed => "cpuUsedPct", CpuSteal => "cpuStealPct", CpuWaiting => "cpuWaitingPct", MemoryUsed => "memoryUsedPct", MemoryWaiting => "memoryWaitingPct", IoWaiting => "ioWaitingPct", Disk => "disk", Filesystem => "filesystem" }
}

pure thresholds() -> List[Threshold] {
  [{resource: .CpuUsed, measure: .Mean, value: 80}, {resource: .CpuSteal, measure: .Mean, value: 10}, {resource: .CpuWaiting, measure: .Mean, value: 25}, {resource: .MemoryUsed, measure: .Peak, value: 90}, {resource: .MemoryWaiting, measure: .Mean, value: 10}, {resource: .IoWaiting, measure: .Mean, value: 25}, {resource: .Disk, measure: .Mean, value: 80}, {resource: .Filesystem, measure: .Peak, value: 90}]
}

## The reference thresholds for machine-level constraints.
export pure rule() -> Map[Any] {
  var result: Map[Any] = {}
  for threshold in thresholds() {
    let label = match threshold.measure { Mean => "mean", Peak => "peak" }
    var field: Map[Int] = {[label]: threshold.value}
    result = result.set(resource_key(threshold.resource), field)
  }
  result
}

pure number(value: Any) -> Result[Float, Error] {
  if let Ok(n) = value.require(Int) { return Ok(n.float()) }
  Ok(value.require()?)
}

pure time_value(value: Any) -> Result[Int, Error] {
  if let Ok(n) = value.require(Int) {
    fail "invalid usage time" if n < 0 or n > 9007199254740991
    return Ok(n)
  }
  let n = value.require(Float)?
  fail "invalid usage time" if n < 0.0 or n > 9007199254740991.0
  let whole = n.floor()?
  fail "invalid usage time" if whole.float() != n
  Ok(whole)
}

pure level(value: Any) -> Result[Level?, Error] {
  guard value != null else { return Ok(null) }
  let fields = value.require(Map[Any])?
  Ok(Level(mean: number(fields.get("mean")?)?, peak: number(fields.get("peak")?)?))
}

pure device(row: Map[Any], key: Str, fields: List[Str]) -> Result[Map[Any]?, Error] {
  let item = row.get(key)?
  return Ok(null) when item == null
  let data = item.require(Map[Any])?
  let _ = data.get("id")?.require(Str)?
  for field in fields { fail "missing device level" if level(data.get(field)?)? == null }
  Ok(data)
}

## Recover only a diagnostic when Node parses an overflowing float as infinity.
## The pinned JSON codec supplies a byte offset but no field path. The probe
## must never supply response data to the caller.
export pure overflow_field(body: Str, end: Int, host_id: Str) -> Str? {
  let encoded = bytes.from_text(body)
  return null if end <= 0 or end > encoded.len()
  var start = end
  while start > 0 {
    let byte = encoded.byte_at(start - 1) ?? 0
    break unless (byte >= 48 and byte <= 57) or byte in [43, 45, 46, 69, 101]
    start -= 1
  }
  return null when start == end
  let probe = bytes.concat([encoded[..start], b"false", encoded[end..]])
  guard let value = json.decode(probe.utf8() ?? "") else { return null }
  if let Err(UsageError.InvalidField {field, ..}) = decode(value, host_id) { return field }
  null
}

## Validate an endpoint response and attach coverage and inferred constraints.
export pure decode(value: Any, host_id: Str) -> Result[Map[Any], Error] {
  guard let timing = value.require(Timing) else { return Err(UsageError.Invalid("invalid host usage")) }
  let times: List[Int] = collect {
    for stamp in [timing.fromMs, timing.toMs, timing.bucketMs, timing.buckets, timing.coveredMs, timing.expectedMs] {
      guard let n = time_value(stamp) else { return Err(UsageError.Invalid("invalid host usage")) }
      yield n
    }
  }
  guard let row = value.require(Map[Any]) else { return Err(UsageError.Invalid("invalid host usage")) }
  for key in ["cpuUsedPct", "cpuStealPct", "cpuWaitingPct", "memoryUsedPct", "memoryWaitingPct", "ioWaitingPct"] {
    guard let raw = row.get(key) else { return Err(UsageError.InvalidField(field: key)) }
    return Err(UsageError.InvalidField(field: key)) when level(raw) is Err(_)
  }
  guard let disk = device(row, "disk", ["busyPct", "bytesPerSec"]) else {
    return Err(UsageError.InvalidField(field: "disk"))
  }
  guard let filesystem = device(row, "filesystem", ["usedPct"]) else {
    return Err(UsageError.InvalidField(field: "filesystem"))
  }
  if device(row, "network", ["bytesPerSec", "faultsPerSec"]) is Err(_) {
    return Err(UsageError.InvalidField(field: "network"))
  }

  let constraints: List[Map[Any]] = collect {
    for threshold in thresholds() {
      let key = resource_key(threshold.resource)
      let field: Any = match threshold.resource {
        Disk => if let found = disk { found.get("busyPct")? } else { null },
        Filesystem => if let found = filesystem { found.get("usedPct")? } else { null },
        else => row.get(key)?,
      }
      let item = level(field)?
      if let measured = item {
        let n = match threshold.measure { Mean => measured.mean, Peak => measured.peak }
        let label = match threshold.measure { Mean => "mean", Peak => "peak" }
        if n >= threshold.value.float() {
          yield {resource: key, measure: label, value: field.require(Map[Any])?.get(label)?, threshold: threshold.value}
        }
      }
    }
  }
  return Err(UsageError.Identity(described: timing.hostId)) when timing.hostId != host_id
  let covered = times[4]
  let expected = times[5]
  var normalized = row.remove("hostId")
  for i in range(times.len()) { normalized = normalized.set(["fromMs", "toMs", "bucketMs", "buckets", "coveredMs", "expectedMs"][i], times[i]) }
  if expected == 0 { normalized = normalized.set("coverage", null) } else if covered >= expected { normalized = normalized.set("coverage", 1) } else if covered == 0 { normalized = normalized.set("coverage", 0) } else { normalized = normalized.set("coverage", covered.float() / expected.float()) }
  Ok(normalized.set("constraints", constraints))
}

pure percent(value: Any) -> Result[Str, Error] {
  let measured = level(value)?
  return Ok("-") when measured == null
  Ok(f"{fixed(measured.mean, 0)?}/{fixed(measured.peak, 0)?}%")
}

pure fixed(value: Float, precision: Int) -> Result[Str, Error] {
  return Ok(if precision == 0 { "0" } else { "0.0" }) when value == 0.0
  return Ok(json.encode(value)?) when value.abs() >= 1e21
  if value.abs() < 1000000000000000.0 {
    let integer = value.abs().floor()?.float()
    let fraction = value.abs() - integer
    return Ok(f"{value.round()?}") when precision == 0 and fraction == 0.5
    if precision == 1 and (fraction == 0.25 or fraction == 0.75) {
      let scaled = (value * 10.0).round()?
      let sign = if scaled < 0 { "-" } else { "" }
      let absolute = if scaled < 0 { 0 - scaled } else { scaled }
      return Ok(f"{sign}{absolute / 10}.{absolute % 10}")
    }
  }
  Ok(value.format(precision:))
}

pure device_level(usage: Map[Any], key: Str, field: Str) -> Result[Any, Error] {
  let value = usage.get(key)?
  return Ok(null) when value == null
  Ok(value.require(Map[Any])?.get(field)?)
}

## Render the machine-use table with the reference labels and limits.
export proc render(payload: Map[Any]) -> Result[Unit, Error] {
  let window = payload.get("window")?.require(Map[Any])?
  let span = window.get("span")?.require(Str)?
  let from = display.timestamp(window.get("fromMs")?.require(Int)?)?
  let to = display.timestamp(window.get("toMs")?.require(Int)?)?
  print f"use of each machine, last {span}: [{from}, {to}); mean/peak"
  var rows = [["host", "name", "state", "covered", "cpu", "cpu wait", "memory", "io wait", "disk busy", "filesystem", "network", "constrained by"]]
  for host in payload.get("hosts")?.require(List[Map[Any]])? {
    var cells = [host.get("hostId")?.require(Str)?, host.get("name")?.require(Str)?, host.get("state")?.require(Str)?]
    let value = host.get("use")?
    if value == null { rows += [[@cells, "not read"]]; continue }
    let usage = value.require(Map[Any])?
    if usage.get("buckets")?.require(Int)? == 0 { rows += [[@cells, "no samples"]]; continue }
    let coverage = usage.get("coverage")?
    let covered = if coverage == null { "-" } else { f"{(number(coverage)? * 100.0).floor()?}%" }
    let disk = device_level(usage, "disk", "busyPct")?
    let filesystem = device_level(usage, "filesystem", "usedPct")?
    let net = level(device_level(usage, "network", "bytesPerSec")?)?
    let rate = if net == null { "-" } else { f"{fixed(net.mean / 1000.0, 1)?}/{fixed(net.peak / 1000.0, 1)?} kB/s" }
    let constraints = usage.get("constraints")?.require(List[Map[Any]])?
    let names = [item.get("resource")?.require(Str)? for item in constraints]
    cells += [covered, percent(usage.get("cpuUsedPct")?)?, percent(usage.get("cpuWaitingPct")?)?, percent(usage.get("memoryUsedPct")?)?, percent(usage.get("ioWaitingPct")?)?, percent(disk)?, percent(filesystem)?, rate, if names.is_empty() { "nothing measured" } else { names.join(", ") }]
    rows += [cells]
  }
  display.table(rows)
  let retired = payload.get("retiredHosts")?.require(Int)?
  if retired > 0 { print f"{retired} retired, not listed; see --retired" }
  for item in payload.get("cannotKnow")?.require(List[Map[Any]])? {
    let question = item.get("question")?.require(Str)?
    let because = item.get("because")?.require(Str)?
    print f"cannot be known: {question}, because {because}"
  }
  Ok(())
}
