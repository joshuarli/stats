##! Registered collection cadence and rollup completeness.

enum Family { Cpu, Load, Memory, Uptime, Disks, Nets, Psi, Filesystems, Block, Gpu, Power, Services }
type Settings = {sample: Int, upload: Int, timeout: Int, queue: Int}

pure family(value: Str) -> Result[Family, Error] {
  match value {
    "cpu" => Ok(.Cpu)
    "load" => Ok(.Load)
    "mem" => Ok(.Memory)
    "uptime" => Ok(.Uptime)
    "disks" => Ok(.Disks)
    "nets" => Ok(.Nets)
    "psi" => Ok(.Psi)
    "filesystems" => Ok(.Filesystems)
    "block" => Ok(.Block)
    "gpu" => Ok(.Gpu)
    "power" => Ok(.Power)
    "services" => Ok(.Services)
    else => { fail "invalid collection family" }
  }
}

pure setting(value: Any, minimum: Int, maximum: Int) -> Result[Int, Error] {
  if let Ok(integer) = value.require(Int) {
    fail "invalid collection setting" if integer < minimum or integer > maximum
    return Ok(integer)
  }
  let decimal = value.require(Float)?
  fail "invalid collection setting" if decimal < minimum.float() or decimal > maximum.float()
  let integer = decimal.floor()?
  fail "invalid collection setting" if integer.float() != decimal
  Ok(integer)
}

pure override(row: Map[Any], key: Str, fallback: Int, minimum: Int, maximum: Int) -> Result[Int, Error] {
  if let Ok(value) = row.get(key) { return setting(value, minimum, maximum) }
  Ok(fallback)
}

## Parse and validate registered settings, returning the resolved sample interval.
export pure interval(raw: Str?) -> Result[Int?, Error] {
  guard raw != null else { return Ok(null) }
  let row = json.decode(raw)?.require(Map[Any])?
  for {key, value: _} in row {
    fail "unknown collection setting" unless key in ["profile", "sampleIntervalMs", "uploadIntervalMs", "requestTimeoutMs", "maxQueueSamples", "families"]
  }
  let profile = row.get("profile")?.require(Str)?
  let defaults: Settings = match profile {
    "persistent" => {sample: 15000, upload: 30000, timeout: 10000, queue: 16}
    "economical" => {sample: 60000, upload: 300000, timeout: 10000, queue: 120}
    "ephemeral" => {sample: 15000, upload: 20000, timeout: 5000, queue: 64}
    else => { fail "invalid collection profile" }
  }
  let sample = override(row, "sampleIntervalMs", defaults.sample, 15000, 3600000)?
  let upload = override(row, "uploadIntervalMs", defaults.upload, 10000, 3600000)?
  let _ = override(row, "requestTimeoutMs", defaults.timeout, 100, 30000)?
  let queue = override(row, "maxQueueSamples", defaults.queue, 1, 256)?
  fail "invalid collection upload interval" if upload < sample + 5000
  fail "invalid collection queue" if queue * sample < upload
  if let Ok(input) = row.get("families") {
    let values = input.require(List[Str])?
    var selected: List[Family] = []
    var base = false
    for value in values {
      let name = family(value)?
      fail "duplicate collection family" if name in selected
      selected += [name]
      base = base or name is (Cpu | Load | Memory | Uptime)
    }
    fail "missing base collection family" unless base
  }
  Ok(sample)
}

## Judge whether coverage falls below 80% of whole expected sample intervals.
export pure partial(coverage_ms: Int, span_ms: Int, interval_ms: Int?) -> Bool {
  var full = span_ms
  if let cadence = interval_ms {
    let count = span_ms / cadence
    full = (if count < 1 { 1 } else { count }) * cadence
  }
  let threshold = full / 5 * 4 + (full % 5 * 4 + 4) / 5
  coverage_ms < threshold
}
