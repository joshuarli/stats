##! Combine supported minute rollups into an hour.
use collection
use counters
use energy_metrics
use gauge_json
use linux_rollup
use sample_record

type Swap = {swapIn: Str, swapOut: Str, coveredMs: Int}
type Power = {cpuNj: Str?, cpuCoveredMs: Int?, batteryMwSum: Str?, batteryReadings: Str?, gpuNj: Str?, gpuCoveredMs: Int?, systemMwSum: Str?, systemReadings: Str?}
type Block = {buckets: List[Str], count: Str, totalUs: Str, minUs: Str, maxUs: Str}
type Minute = {v: Int, bucketMs: Int, samples: Int, coverageMs: Int, partial: Bool, cpu: sample_record.Cpu?, swap: Swap?, gpu: energy_metrics.Gpu?, power: Power?, gauges: Map[Any], psi: Map[Any], disks: Map[Any], nets: Map[Any], filesystems: Map[Any], block: Block?, services: Map[Any]?}
type Gauge = {name: Str, sum: Float, count: Int}
type GaugeGroup = {name: Str, fields: List[Gauge]}
type Counter = {name: Str, value: Str}
type Device = {name: Str, fields: List[Counter]}
type Filesystem = {name: Str, total: Gauge, available: Gauge}
type ServiceCpu = {usec: Str, coveredMs: Int}
type ServiceIo = {readBytes: Str, writeBytes: Str, coveredMs: Int}
type Service = {name: Str, cpu: ServiceCpu?, io: ServiceIo?, memory: Gauge?}
type Indexed = {number: Int, name: Str}
enum DeviceKind { Disk, Net }

pure valid_counter(value: Str) -> Bool { rx"\A(0|[1-9][0-9]*)\z".matches(value) }

pure safe_add(a: Int, b: Int) -> Result[Int, Error] {
  fail "invalid rollup count" when a < 0 or b < 0
  Ok(linux_rollup.js_add(a, b))
}

pure keys(text: Str, path: List[Str]) -> Result[List[Str], Error] {
  let original = json.declared_keys(text, path:)?
  var indexed: List[Indexed] = []
  var named = []
  for name in original {
    if rx"\A(0|[1-9][0-9]{0,9})\z".matches(name) and (name.byte_len() < 10 or name <= "4294967294") {
      indexed += [Indexed(name as Int, name)]
    } else { named += [name] }
  }
  Ok([item.name for item in indexed |> sort-by .number] + named)
}

pure numeric(value: Any) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) { return Ok(integer.float()) }
  value.require()
}

pure gauge(name: Str, value: Any) -> Result[Gauge, Error] {
  let item = value.require(Record)?
  fail "invalid gauge" unless item.keys().len() == 2 and "sum" in item and "count" in item
  let count = item.get("count")?.require(Int)?
  fail "invalid gauge count" when count < 0
  Ok(Gauge(name, numeric(item.get("sum")?)?, count))
}

pure merge_gauge(values: List[Gauge], change: Gauge) -> Result[List[Gauge], Error] {
  var result = values
  for i in range(result.len()) {
    if result[i].name == change.name {
      let old = result[i]
      result[i] = Gauge(old.name, old.sum + change.sum, safe_add(old.count, change.count)?)
      return Ok(result)
    }
  }
  Ok([@result, change])
}

pure gauges(values: List[Gauge], item: Map[Any], text: Str, path: List[Str]) -> Result[List[Gauge], Error] {
  var result = values
  for name in keys(text, path)? {
    if path.len() == 1 {
      fail "unsupported gauge" unless name in ["load.one", "load.five", "load.fifteen", "mem.total", "mem.available", "mem.swapUsed", "mem.pressureWarnPct", "mem.pressureCriticalPct", "uptimeMs", "cpuCount"]
    } else {
      fail "unsupported psi field" unless name in ["some10", "some60", "some300", "full10", "full60", "full300"]
    }
    result = merge_gauge(result, gauge(name, item.get(name)?)?)?
  }
  Ok(result)
}

pure groups(values: List[GaugeGroup], item: Map[Any], text: Str) -> Result[List[GaugeGroup], Error] {
  var result = values
  for name in keys(text, ["psi"])? {
    fail "unsupported psi group" unless name in ["cpu", "memory", "io"]
    let fields = item.get(name)?.require(Map[Any])?
    var at = -1
    for i in range(result.len()) { if result[i].name == name { at = i; break } }
    if at < 0 { result += [GaugeGroup(name, [])]; at = result.len() - 1 }
    result[at] = GaugeGroup(name, gauges(result[at].fields, fields, text, ["psi", name])?)
  }
  Ok(result)
}

pure merge_counter(fields: List[Counter], name: Str, value: Str) -> Result[List[Counter], Error] {
  fail "invalid rollup counter" unless valid_counter(value)
  var result = fields
  for i in range(result.len()) {
    if result[i].name == name {
      result[i] = Counter(name:, value: counters.add(result[i].value, value)?)
      return Ok(result)
    }
  }
  Ok([@result, Counter(name:, value:)])
}

pure devices(values: List[Device], item: Map[Any], text: Str, kind: DeviceKind) -> Result[List[Device], Error] {
  let prefix = match kind { Disk => "disks", Net => "nets" }
  var result = values
  for name in keys(text, [prefix])? {
    let source = item.get(name)?.require(Map[Any])?
    var at = -1
    for i in range(result.len()) { if result[i].name == name { at = i; break } }
    if at < 0 { result += [Device(name, [])]; at = result.len() - 1 }
    var fields = result[at].fields
    for field in keys(text, [prefix, name])? {
      let allowed = match kind { Disk => ["reads", "readSectors", "writes", "writeSectors", "ioMs", "readMs", "writeMs", "weightedIoMs", "readsTimed", "writesTimed", "weightedCoveredMs", "coveredMs"], Net => ["rxBytes", "rxPackets", "rxDrops", "rxErrors", "txBytes", "txPackets", "txDrops", "txErrors", "coveredMs"] }
      fail "unsupported device rollup field" unless field in allowed
      fields = merge_counter(fields, field, source.get(field)?.require()?)?
    }
    result[at] = Device(name, fields)
  }
  Ok(result)
}

pure filesystems(values: List[Filesystem], item: Map[Any], text: Str) -> Result[List[Filesystem], Error] {
  var result = values
  for name in keys(text, ["filesystems"])? {
    let source = item.get(name)?.require(Record)?
    fail "invalid filesystem rollup" unless source.keys().len() == 2 and "total" in source and "available" in source
    let total = gauge("total", source.get("total")?)?
    let available = gauge("available", source.get("available")?)?
    var at = -1
    for i in range(result.len()) { if result[i].name == name { at = i; break } }
    if at < 0 { result += [Filesystem(name:, total:, available:)] } else {
      let old = result[at]
      let new_total = merge_gauge([old.total], total)?
      let new_available = merge_gauge([old.available], available)?
      result[at] = Filesystem(name:, total: new_total[0], available: new_available[0])
    }
  }
  Ok(result)
}

pure add(a: Str?, b: Str?) -> Result[Str?, Error] {
  if let value = b {
    fail "invalid counter" unless valid_counter(value)
    return Ok(counters.add(a ?? "0", value)?)
  }
  Ok(a)
}

pure add_required(a: Str, b: Str) -> Result[Str, Error] {
  fail "invalid counter" unless valid_counter(a) and valid_counter(b)
  counters.add(a, b)
}

pure merge_cpu(old: sample_record.Cpu?, next: sample_record.Cpu) -> Result[sample_record.Cpu, Error] {
  for value in [next.user, next.system, next.idle, next.total] { fail "invalid cpu" unless valid_counter(value) }
  if let value = next.iowait { fail "invalid cpu" unless valid_counter(value) }
  if let value = next.steal { fail "invalid cpu" unless valid_counter(value) }
  if let prior = old {
    let iowait = if prior.iowait != null and next.iowait != null { add(prior.iowait, next.iowait)? } else { null }
    let steal = if prior.steal != null and next.steal != null { add(prior.steal, next.steal)? } else { null }
    return Ok(sample_record.Cpu(user: add_required(prior.user, next.user)?, system: add_required(prior.system, next.system)?, idle: add_required(prior.idle, next.idle)?, total: add_required(prior.total, next.total)?, iowait:, steal:))
  }
  Ok(next)
}

pure merge_power(old: Power?, next: Power) -> Result[Power, Error] {
  fail "invalid power pair" unless next.cpuNj == null == (next.cpuCoveredMs == null) and next.gpuNj == null == (next.gpuCoveredMs == null) and next.batteryMwSum == null == (next.batteryReadings == null) and next.systemMwSum == null == (next.systemReadings == null)
  let prior = old ?? Power(cpuNj: null, cpuCoveredMs: null, batteryMwSum: null, batteryReadings: null, gpuNj: null, gpuCoveredMs: null, systemMwSum: null, systemReadings: null)
  let cpu_coverage = if let coverage = next.cpuCoveredMs { safe_add(prior.cpuCoveredMs ?? 0, coverage)? } else { prior.cpuCoveredMs }
  let gpu_coverage = if let coverage = next.gpuCoveredMs { safe_add(prior.gpuCoveredMs ?? 0, coverage)? } else { prior.gpuCoveredMs }
  Ok(Power(cpuNj: add(prior.cpuNj, next.cpuNj)?, cpuCoveredMs: cpu_coverage, batteryMwSum: add(prior.batteryMwSum, next.batteryMwSum)?, batteryReadings: add(prior.batteryReadings, next.batteryReadings)?, gpuNj: add(prior.gpuNj, next.gpuNj)?, gpuCoveredMs: gpu_coverage, systemMwSum: add(prior.systemMwSum, next.systemMwSum)?, systemReadings: add(prior.systemReadings, next.systemReadings)?))
}

pure merge_block(old: Block?, next: Block) -> Result[Block, Error] {
  fail "invalid block buckets" unless next.buckets.len() == 16
  for value in [@next.buckets, next.count, next.totalUs, next.minUs, next.maxUs] { fail "invalid block counter" unless valid_counter(value) }
  if let prior = old {
    var buckets = [add_required(prior.buckets[i], next.buckets[i])? for i in range(16)]
    let min = if counters.decimal_difference(next.minUs, prior.minUs)? == null { next.minUs } else { prior.minUs }
    let max = if counters.decimal_difference(prior.maxUs, next.maxUs)? == null { next.maxUs } else { prior.maxUs }
    return Ok(Block(buckets:, count: add_required(prior.count, next.count)?, totalUs: add_required(prior.totalUs, next.totalUs)?, minUs: min, maxUs: max))
  }
  Ok(next)
}

pure services(values: List[Service], source: Map[Any], text: Str) -> Result[List[Service], Error] {
  var result = values
  for name in keys(text, ["services"])? {
    let item = source.get(name)?.require(Record)?
    for field in item.keys() { fail "unsupported service field" unless field in ["cpu", "io", "memoryCurrent"] }
    var at = -1
    for i in range(result.len()) { if result[i].name == name { at = i; break } }
    if at < 0 { result += [Service(name:, cpu: null, io: null, memory: null)]; at = result.len() - 1 }
    let old = result[at]
    var cpu = old.cpu
    var io = old.io
    var memory = old.memory
    if "cpu" in item {
      let next = item.get("cpu")?.require_exact(ServiceCpu)?
      let prior = cpu ?? ServiceCpu("0", 0)
      cpu = ServiceCpu(add_required(prior.usec, next.usec)?, safe_add(prior.coveredMs, next.coveredMs)?)
    }
    if "io" in item {
      let next = item.get("io")?.require_exact(ServiceIo)?
      let prior = io ?? ServiceIo(readBytes: "0", writeBytes: "0", coveredMs: 0)
      io = ServiceIo(readBytes: add_required(prior.readBytes, next.readBytes)?, writeBytes: add_required(prior.writeBytes, next.writeBytes)?, coveredMs: safe_add(prior.coveredMs, next.coveredMs)?)
    }
    if "memoryCurrent" in item {
      let next = gauge("memoryCurrent", item.get("memoryCurrent")?)?
      if let prior = memory { memory = merge_gauge([prior], next)?[0] } else { memory = next }
    }
    result[at] = Service(name:, cpu:, io:, memory:)
  }
  Ok(result)
}

pure ordered(names: List[Str]) -> List[Str] {
  var indexed: List[Indexed] = []
  var named = []
  for name in names {
    if rx"\A(0|[1-9][0-9]{0,9})\z".matches(name) and (name.byte_len() < 10 or name <= "4294967294") { indexed += [Indexed(name as Int, name)] } else { named += [name] }
  }
  [item.name for item in indexed |> sort-by .number] + named
}

pure quote(value: Str) -> Str { json.encode(value) ?? "\"\"" }
pure render_gauge(value: Gauge) -> Str { f"{{\"sum\":{linux_rollup.number_json(value.sum)},\"count\":{linux_rollup.js_int(value.count)}}}" }

pure gauges_json(values: List[Gauge]) -> Str {
  var entries: List[Str] = [
    quote(name) + ":" + render_gauge(value)
    for name in ordered([value.name for value in values])
    for value in values
    if value.name == name
  ]
  "{" + entries.join(",") + "}"
}

pure groups_json(values: List[GaugeGroup]) -> Str {
  var entries: List[Str] = [
    quote(name) + ":" + gauges_json(value.fields)
    for name in ordered([value.name for value in values])
    for value in values
    if value.name == name
  ]
  "{" + entries.join(",") + "}"
}

pure devices_json(values: List[Device]) -> Str {
  let entries = collect {
    for name in ordered([value.name for value in values]) {
      for device in values { if device.name == name {
        var fields: List[Str] = [quote(field.name) + ":" + quote(field.value) for field in device.fields]
        yield quote(name) + ":{" + fields.join(",") + "}"
      } }
    }
  }
  "{" + entries.join(",") + "}"
}

pure filesystems_json(values: List[Filesystem]) -> Str {
  var entries: List[Str] = [
    quote(name) + ":{\"total\":" + render_gauge(value.total) + ",\"available\":" + render_gauge(value.available) + "}"
    for name in ordered([value.name for value in values])
    for value in values
    if value.name == name
  ]
  "{" + entries.join(",") + "}"
}

pure services_json(values: List[Service]) -> Str {
  var entries = []
  for name in ordered([value.name for value in values]) {
    for service in values { if service.name == name {
      let fields: List[Str] = collect {
        if let cpu = service.cpu { yield f"\"cpu\":{{\"usec\":\"{cpu.usec}\",\"coveredMs\":{linux_rollup.js_int(cpu.coveredMs)}}}" }
        if let io = service.io {
          yield f"\"io\":{{\"readBytes\":\"{io.readBytes}\",\"writeBytes\":\"{io.writeBytes}\",\"coveredMs\":{linux_rollup.js_int(io.coveredMs)}}}"
        }

        if let memory = service.memory { yield "\"memoryCurrent\":" + render_gauge(memory) }
      }
      entries += [quote(name) + ":{" + fields.join(",") + "}"]
    } }
  }
  "{" + entries.join(",") + "}"
}

## Persisted hour and the columns indexed alongside it.
export type Combined = {payload: Str, coverage_ms: Int, partial: Bool}

## Combine complete, supported minute payloads. Unknown or malformed data is rejected.
export pure combine(rows: List[Str], bucket_ms: Int, interval_ms: Int?) -> Result[Combined?, Error] {
  return Ok(null) when rows.is_empty()
  fail "invalid hour bucket" when bucket_ms < 0 or bucket_ms > 9007199254740991 or bucket_ms % 3600000 != 0
  if let interval = interval_ms { fail "invalid cadence" when interval <= 0 or interval > 9007199254740991 }
  var samples = 0
  var coverage = 0
  var cpu: sample_record.Cpu? = null
  var swap: Swap? = null
  var gpu: energy_metrics.Gpu? = null
  var power: Power? = null
  var gauge_values: List[Gauge] = []
  var psi_values: List[GaugeGroup] = []
  var disk_values: List[Device] = []
  var net_values: List[Device] = []
  var filesystem_values: List[Filesystem] = []
  var block: Block? = null
  var service_values: List[Service] = []
  for input in rows {
    let decoded = gauge_json.decode(input)?
    let {text, value: raw, ..} = decoded
    let fields = raw.require(Record)?
    let value = raw.require_exact(Minute)?
    fail "invalid minute" when value.v != 1 or value.bucketMs < 0 or value.bucketMs > 9007199254740991
    for key in ["cpu", "swap", "gpu", "power", "block", "services"] { if key in fields { fail "null optional field" if fields.get(key)? == null } }
    for key in ["cpu", "power"] {
      if key in fields {
        let nested = fields.get(key)?.require(Record)?
        for field in nested.keys() { fail "null optional field" if nested.get(field)? == null }
      }
    }
    samples = safe_add(samples, value.samples)?
    coverage = safe_add(coverage, value.coverageMs)?
    if let next = value.cpu { cpu = merge_cpu(cpu, next)? }
    if let next = value.swap {
      let prior = swap ?? Swap(swapIn: "0", swapOut: "0", coveredMs: 0)
      swap = Swap(swapIn: add_required(prior.swapIn, next.swapIn)?, swapOut: add_required(prior.swapOut, next.swapOut)?, coveredMs: safe_add(prior.coveredMs, next.coveredMs)?)
    }
    if let next = value.gpu {
      let prior = gpu ?? energy_metrics.Gpu(active: "0", total: "0")
      gpu = energy_metrics.Gpu(active: add_required(prior.active, next.active)?, total: add_required(prior.total, next.total)?)
    }
    if let next = value.power { power = merge_power(power, next)? }
    gauge_values = gauges(gauge_values, value.gauges, text, ["gauges"])?
    psi_values = groups(psi_values, value.psi, text)?
    disk_values = devices(disk_values, value.disks, text, .Disk)?
    net_values = devices(net_values, value.nets, text, .Net)?
    filesystem_values = filesystems(filesystem_values, value.filesystems, text)?
    if let next = value.block { block = merge_block(block, next)? }
    if let next = value.services { service_values = services(service_values, next, text)? }
  }
  let incomplete = collection.partial(coverage, 3600000, interval_ms)
  let partial = if incomplete { "true" } else { "false" }
  var out = f"{{\"v\":1,\"bucketMs\":{bucket_ms},\"samples\":{linux_rollup.js_int(samples)},\"coverageMs\":{linux_rollup.js_int(coverage)},\"partial\":{partial}"
  if let value = cpu {
    out += f",\"cpu\":{{\"user\":\"{value.user}\",\"system\":\"{value.system}\",\"idle\":\"{value.idle}\",\"total\":\"{value.total}\""
    if let n = value.iowait { out += f",\"iowait\":\"{n}\"" }
    if let n = value.steal { out += f",\"steal\":\"{n}\"" }
    out += "}"
  }
  if let value = swap { out += f",\"swap\":{{\"swapIn\":\"{value.swapIn}\",\"swapOut\":\"{value.swapOut}\",\"coveredMs\":{linux_rollup.js_int(value.coveredMs)}}}" }
  if let value = gpu { out += f",\"gpu\":{{\"active\":\"{value.active}\",\"total\":\"{value.total}\"}}" }
  if let value = power {
    let parts: List[Str] = collect {
      if let n = value.cpuNj { yield f"\"cpuNj\":\"{n}\"" }
      if let n = value.cpuCoveredMs { yield f"\"cpuCoveredMs\":{linux_rollup.js_int(n)}" }
      if let n = value.batteryMwSum { yield f"\"batteryMwSum\":\"{n}\"" }
      if let n = value.batteryReadings { yield f"\"batteryReadings\":\"{n}\"" }
      if let n = value.gpuNj { yield f"\"gpuNj\":\"{n}\"" }
      if let n = value.gpuCoveredMs { yield f"\"gpuCoveredMs\":{linux_rollup.js_int(n)}" }
      if let n = value.systemMwSum { yield f"\"systemMwSum\":\"{n}\"" }
      if let n = value.systemReadings { yield f"\"systemReadings\":\"{n}\"" }
    }
    out += ",\"power\":{" + parts.join(",") + "}"
  }
  out += ",\"gauges\":" + gauges_json(gauge_values) + ",\"psi\":" + groups_json(psi_values) + ",\"disks\":" + devices_json(disk_values) + ",\"nets\":" + devices_json(net_values) + ",\"filesystems\":" + filesystems_json(filesystem_values)
  if let value = block { out += ",\"block\":{\"buckets\":" + json.encode(value.buckets)? + f",\"count\":\"{value.count}\",\"totalUs\":\"{value.totalUs}\",\"minUs\":\"{value.minUs}\",\"maxUs\":\"{value.maxUs}\"}}" }
  if ! service_values.is_empty() { out += ",\"services\":" + services_json(service_values) }
  Ok({payload: out + "}", coverage_ms: coverage, partial: incomplete})
}
