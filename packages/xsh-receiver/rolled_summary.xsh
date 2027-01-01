##! Convert a persisted minute or hour rollup to a summary history point.

type CpuInput = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
type SwapInput = {swapIn: Str, swapOut: Str, coveredMs: Int}
type GpuInput = {active: Str, total: Str}
type PowerInput = {cpuNj: Str?, cpuCoveredMs: Int?, batteryMwSum: Str?, batteryReadings: Str?, gpuNj: Str?, gpuCoveredMs: Int?, systemMwSum: Str?, systemReadings: Str?}
type Payload = {v: Int, bucketMs: Int, samples: Int, coverageMs: Int, partial: Bool, cpu: CpuInput?, swap: SwapInput?, gpu: GpuInput?, power: PowerInput?, gauges: Map[Any], psi: Map[Any], disks: Map[Any], nets: Map[Any], filesystems: Map[Any]}

## Optional fields correspond to absent properties in the Node summary point.
export type Cpu = {user: Float, system: Float, idle: Float, iowait: Float?, steal: Float?}
## Averaged load.
export type Load = {one: Float, five: Float?, fifteen: Float?}
## Memory pressure shares.
export type Pressure = {warnPct: Float, criticalPct: Float?}
## Averaged memory and swap rates.
export type Memory = {total: Float, available: Float?, swapUsed: Float?, swapInBytesPerSec: Float?, swapOutBytesPerSec: Float?, pressure: Pressure?}
## Averaged PSI fields.
export type PsiGroup = {some10: Float?, some60: Float?, some300: Float?, full10: Float?, full60: Float?, full300: Float?}
## PSI groups.
export type Psi = {cpu: PsiGroup?, memory: PsiGroup?, io: PsiGroup?}
## GPU utilization.
export type Gpu = {busyPct: Float}
## Power rates and averages.
export type Power = {cpuWatts: Float?, batteryWatts: Float?, gpuWatts: Float?, systemWatts: Float?}
## One summary point; null members represent omitted properties.
export type Point = {atMs: Int, coverageMs: Int, partial: Bool, cpu: Cpu?, load: Load?, mem: Memory?, psi: Psi?, gpu: Gpu?, power: Power?, cpuCount: Int?, uptimeMs: Float?}

pure numeric(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  value.require()
}

# Node persists gauge sums as JSON numbers, including integers beyond i64.
# Spell long integer tokens as floats for the decoder without touching strings.
pure json_numbers(text: Str) -> Str {
  var output = ""
  var i = 0
  var quoted = false
  var escaped = false
  while i < text.count_chars() {
    let char = text[i..i + 1]
    if quoted {
      output += char
      if escaped { escaped = false } else if char == "\\" { escaped = true } else if char == "\"" { quoted = false }
      i += 1
    } else if char == "\"" {
      quoted = true
      output += char
      i += 1
    } else if char in "-0123456789" {
      let start = i
      while i < text.count_chars() and text[i..i + 1] in "0123456789+-.eE" { i += 1 }
      let number = text[start..i]
      output += number
      if number.byte_len() >= 19 and "." not in number and "e" not in number and "E" not in number { output += ".0" }
    } else {
      output += char
      i += 1
    }
  }
  output
}

pure counter(value: Str) -> Result[Float, Error] {
  fail "invalid rollup counter" unless rx"\A(0|[1-9][0-9]*)\z".matches(value)
  let number = value as Float
  fail "rollup counter out of range" if number > 1e100
  Ok(number)
}

pure average(gauges: Map[Any], key: Str) -> Result[Float?, Error] {
  return Ok(null) when key not in gauges
  let item = gauges.get(key)?.require(Record)?
  fail "invalid rollup gauge" unless item.keys().len() == 2 and "sum" in item and "count" in item
  let sum = numeric(item.get("sum")?)?
  let count = item.get("count")?.require(Int)?
  fail "invalid rollup count" if count < 0 or count > 9007199254740991
  if count == 0 { Ok(null) } else { Ok(sum / count.float()) }
}

pure psi_group(gauges: Map[Any]) -> Result[PsiGroup, Error] {
  for key in gauges.keys() { fail "unsupported psi field" unless key in ["some10", "some60", "some300", "full10", "full60", "full300"] }
  let some10 = average(gauges, "some10")?
  let some60 = average(gauges, "some60")?
  let some300 = average(gauges, "some300")?
  let full10 = average(gauges, "full10")?
  let full60 = if full10 == null { null } else { average(gauges, "full60")? }
  let full300 = if full10 == null { null } else { average(gauges, "full300")? }
  Ok(PsiGroup(some10:, some60:, some300:, full10:, full60:, full300:))
}

pure optional_group(groups: Map[Any], name: Str) -> Result[PsiGroup?, Error] {
  return Ok(null) when name not in groups
  Ok(psi_group(groups.get(name)?.require()?)?)
}

pure watt(value: Str?, denominator: Float, divisor: Float) -> Result[Float?, Error] {
  guard value != null else { return Ok(null) }
  let amount = counter(value)?
  if denominator <= 0.0 { Ok(null) } else { Ok(amount / denominator / divisor) }
}

## Convert one persisted rollup; null output members represent absent Node properties.
export pure point(payload: Str) -> Result[Point, Error] {
  let raw = json.decode(json_numbers(payload))?
  let fields = raw.require(Record)?
  let item = raw.require(Payload)?
  fail "invalid rollup metadata" if item.v != 1 or item.bucketMs < 0 or item.coverageMs < 0 or item.samples < 0
  for key in item.gauges.keys() { fail "unsupported summary gauge" unless key in ["load.one", "load.five", "load.fifteen", "mem.total", "mem.available", "mem.swapUsed", "mem.pressureWarnPct", "mem.pressureCriticalPct", "cpuCount", "uptimeMs"] }
  for name in ["cpu", "swap", "gpu", "power"] {
    fail "null optional rollup" if name in fields and fields.get(name)? == null
  }
  var cpu = null
  if let value = item.cpu {
    let total = counter(value.total)?
    let user = counter(value.user)?
    let system = counter(value.system)?
    let idle = counter(value.idle)?
    let iowait = if value.iowait == null { null } else { counter(value.iowait)? }
    let steal = if value.steal == null { null } else { counter(value.steal)? }
    if total > 0.0 { cpu = Cpu(user: user / total * 100.0, system: system / total * 100.0, idle: idle / total * 100.0, iowait: if iowait == null { null } else { iowait / total * 100.0 }, steal: if steal == null { null } else { steal / total * 100.0 }) }
  }
  let one = average(item.gauges, "load.one")?
  let load: Load? = if one == null { null } else { Load(one:, five: average(item.gauges, "load.five")?, fifteen: average(item.gauges, "load.fifteen")?) }
  let total = average(item.gauges, "mem.total")?
  var swap_in = null
  var swap_out = null
  if let value = item.swap {
    fail "invalid swap coverage" if value.coveredMs < 0
    let incoming = counter(value.swapIn)?
    let outgoing = counter(value.swapOut)?
    if value.coveredMs > 0 { swap_in = incoming * 1000.0 / value.coveredMs.float(); swap_out = outgoing * 1000.0 / value.coveredMs.float() }
  }
  let warn = average(item.gauges, "mem.pressureWarnPct")?
  let pressure: Pressure? = if warn == null { null } else { Pressure(warnPct: warn, criticalPct: average(item.gauges, "mem.pressureCriticalPct")?) }
  let mem: Memory? = if total == null { null } else { Memory(total:, available: average(item.gauges, "mem.available")?, swapUsed: average(item.gauges, "mem.swapUsed")?, swapInBytesPerSec: swap_in, swapOutBytesPerSec: swap_out, pressure:) }
  for key in item.psi.keys() { fail "unsupported psi group" unless key in ["cpu", "memory", "io"] }
  let psi: Psi? = if item.psi.is_empty() { null } else { Psi(cpu: optional_group(item.psi, "cpu")?, memory: optional_group(item.psi, "memory")?, io: optional_group(item.psi, "io")?) }
  var gpu = null
  if let value = item.gpu {
    let active = counter(value.active)?
    let gpu_total = counter(value.total)?
    if gpu_total > 0.0 { gpu = Gpu(active / gpu_total * 100.0) }
  }
  var power = null
  if let value = item.power {
    let gpu_covered = value.gpuCoveredMs ?? 0
    let cpu_covered = value.cpuCoveredMs ?? 0
    fail "invalid power coverage" if gpu_covered < 0 or cpu_covered < 0
    let cpu_watts = watt(value.cpuNj, cpu_covered.float(), 1000000.0)?
    let gpu_watts = watt(value.gpuNj, gpu_covered.float(), 1000000.0)?
    let battery_count = if value.batteryReadings == null { 0.0 } else { counter(value.batteryReadings)? }
    let system_count = if value.systemReadings == null { 0.0 } else { counter(value.systemReadings)? }
    let battery_watts = watt(value.batteryMwSum, battery_count, 1000.0)?
    let system_watts = watt(value.systemMwSum, system_count, 1000.0)?
    if cpu_watts != null or gpu_watts != null or battery_watts != null or system_watts != null { power = Power(cpuWatts: cpu_watts, batteryWatts: battery_watts, gpuWatts: gpu_watts, systemWatts: system_watts) }
  }
  let count = average(item.gauges, "cpuCount")?
  let cpu_count = if count == null { null } else { (count + 0.5).floor()? }
  let uptime = average(item.gauges, "uptimeMs")?
  Ok(Point(atMs: item.bucketMs, coverageMs: item.coverageMs, partial: item.partial, cpu:, load:, mem:, psi:, gpu:, power:, cpuCount: cpu_count, uptimeMs: uptime))
}
