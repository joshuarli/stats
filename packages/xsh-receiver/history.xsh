##! Binary summary history for supported synthetic samples.
use block_metrics
use disk_metrics
use energy_history
use energy_metrics
use filesystem_metrics
use group_mask
use net_metrics
use pressure_history
use psi_metrics
use rolled_rows
use rolled_summary
use sample_record
use service_metrics

type Host = {collection: Str?}
type Collection = {sampleIntervalMs: Int}
type Row = {at_ms: Int, delta: Str, payload: Str}
type Loaded = {host: Host, rows: List[Row], payloads: List[Str]}
enum Resolution { Raw, Minute, Hourly }
enum Pressure { Normal, Warn, Critical }
type Sample = {seq: Str?, atMs: Str?, monoMs: Str?, cpu: sample_record.Cpu?, cpuCount: Int?, uptimeMs: Str?, load: sample_record.Load?, mem: sample_record.Memory?, disks: List[disk_metrics.Disk]?, nets: List[net_metrics.Net]?, psi: psi_metrics.Psi?, filesystems: List[filesystem_metrics.Filesystem]?, block: block_metrics.Block?, gpu: energy_metrics.Gpu?, power: energy_metrics.Power?, services: List[service_metrics.Service]?, unavailable: List[group_mask.Group]?}
type Delta = {intervalMs: Int, cpu: sample_record.Cpu?, swap: sample_record.Swap?, gpu: energy_metrics.Gpu?, power: energy_metrics.Power?}
type Column = {name: Str, is_byte: Bool, values: List[Float?]}
## History ranges supported by the receiver.
export enum Range: Str { Hour = "1h", SixHours = "6h", Day = "24h", Week = "7d", Month = "30d" }

pure rolled_resource(group: rolled_summary.PsiGroup?) -> List[Float?] {
  return [null, null, null, null, null, null, null] when group == null
  [1.0, rounded_optional(group.some10), rounded_optional(group.some60), rounded_optional(group.some300), rounded_optional(group.full10), rounded_optional(group.full60), rounded_optional(group.full300)]
}

pure rolled_psi(value: rolled_summary.Psi?) -> List[Float?] {
  return [null] + rolled_resource(null) + rolled_resource(null) + rolled_resource(null) when value == null
  [1.0] + rolled_resource(value.cpu) + rolled_resource(value.memory) + rolled_resource(value.io)
}

pure rolled_energy(gpu: rolled_summary.Gpu?, power: rolled_summary.Power?) -> List[Float?] {
  let present_gpu = if gpu == null { null } else { 1.0 }
  let busy = gpu?.busyPct
  let present_power = if power == null { null } else { 1.0 }
  return [present_gpu, busy, present_power, null, null, null, null] when power == null
  [present_gpu, busy, present_power, power.gpuWatts, power.systemWatts, power.cpuWatts, power.batteryWatts]
}

pure number(value: Str, total: Float) -> Result[Float, Error] {
  let share = value as Float / total * 100.0
  Ok((share * 1000.0 + 0.5).floor().float() / 1000.0)
}

pure rounded(value: Float) -> Float {
  return value when value >= 4503599627370496.0 or value <= -4503599627370496.0
  return value when value == value.floor().float()
  (value * 1000.0 + 0.5).floor().float() / 1000.0
}

pure rounded_optional(value: Float?) -> Float? {
  if value == null { null } else { rounded(value) }
}

pure pressure_level(value: Str) -> Result[Pressure, Error] {
  match value {
    "normal" => Ok(.Normal)
    "warn" => Ok(.Warn)
    "critical" => Ok(.Critical)
    else => fail "invalid memory pressure"
  }
}

pure column(name: Str, is_byte: Bool, values: List[Float?]) -> Column {
  Column(name:, is_byte:, values:)
}

pure encode_column(item: Column) -> Result[Bytes, Error] {
  var chunks = []
  var nullable = false
  for value in item.values { if value == null { nullable = true } }
  if nullable {
    var current = 0
    var bit = 1
    let mask: List[Int] = collect {
      for value in item.values {
        if value != null { current += bit }
        bit *= 2
        if bit == 256 { yield current; current = 0; bit = 1 }
      }
      yield current when bit != 1
    }
    chunks += [bytes.from_ints(mask)?, bytes.zero((8 - mask.len() % 8) % 8)?]
  }
  for value in item.values {
    let v = value ?? 0.0
    if item.is_byte { chunks += [bytes.pack_le(v.floor()?, 1)?] } else { chunks += [bytes.pack_float(v, "binary64", "little")?] }
  }
  let size = item.values.len() * (if item.is_byte { 1 } else { 8 })
  chunks += [bytes.zero((8 - size % 8) % 8)?]
  Ok(bytes.concat(chunks))
}

## Reads a summary frame for supported fields from a migrated disposable database.
export proc summary(database: Path, host_id: Str, now_ms: Int, range: Range = .Hour) -> Result[Bytes, Error] {
  let span = match range { Hour => 3600000, SixHours => 21600000, Day => 86400000, Week => 604800000, Month => 2592000000 }
  fail "invalid clock" if now_ms < 0
  let to_ms = now_ms / 15000 * 15000
  let from_ms = to_ms - span
  let resolution: Resolution = if span <= 21600000 { .Raw } else if from_ms >= now_ms - 604800000 { .Minute } else { .Hourly }
  let loaded = if resolution == .Raw {
    with db = sqlite.open(database, mode: .ReadOnly)? {
      let hosts = sqlite.rows(db, "SELECT collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
      fail "host not found" if hosts.len() != 1
      let rows = sqlite.rows(db, "SELECT at_ms, delta, payload FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms <= ? ORDER BY at_ms ASC, mono_ms ASC", [host_id, from_ms, to_ms])?.require(List[Row])?
      Loaded(host: hosts[0], rows:, payloads: [])
    }?
  } else {
    let kind: rolled_rows.Resolution = if resolution == .Minute { .Minute } else { .Hour }
    if from_ms < 0 {
      let bucket_resolution = if resolution == .Minute { "1m" } else { "1h" }
      with db = sqlite.open(database, mode: .ReadOnly)? {
        let invalid = sqlite.rows(db, "SELECT bucket_ms FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms < 0 LIMIT 1", [host_id, bucket_resolution, from_ms])?
        fail "invalid negative rollup bucket" unless invalid.is_empty()
      }
    }
    # Valid persisted bucket timestamps are nonnegative even across the epoch.
    let load_from = if from_ms < 0 { 0 } else { from_ms }
    let window = rolled_rows.load(database, host_id, load_from, to_ms, kind)?
    Loaded(host: Host(window.collection), rows: [], payloads: window.payloads)
  }
  let unit = match resolution { Raw => 15000, Minute => 60000, Hourly => 3600000 }
  var interval = unit
  var has_collection = false
  if loaded.host.collection != null {
    let configured = json.decode(loaded.host.collection)?.require(Collection)?.sampleIntervalMs
    fail "invalid collection interval" if configured <= 0 or configured > 3600000
    if resolution == .Raw { interval = configured } else { interval = ((if configured > unit { configured } else { unit }) + unit - 1) / unit * unit }
    has_collection = true
  }
  fail "invalid collection interval" if interval <= 0
  let roll_points: List[rolled_summary.Point] = collect { for value in loaded.payloads { yield rolled_summary.point(value)? } }
  let row_count = if resolution == .Raw { loaded.rows.len() } else { roll_points.len() }
  let needed_stride = (row_count + 899) / 900
  let stride = if needed_stride < 1 { 1 } else { needed_stride }
  var ats: List[Float?] = []
  var coverage: List[Float?] = []
  var partial: List[Float?] = []
  var counts: List[Float?] = []
  var uptimes: List[Float?] = []
  var presence: List[Float?] = []
  var users = []
  var systems = []
  var idles = []
  var waits = []
  var steals = []
  var loads: List[Float?] = []
  var load_one: List[Float?] = []
  var load_five: List[Float?] = []
  var load_fifteen: List[Float?] = []
  var memories: List[Float?] = []
  var mem_total: List[Float?] = []
  var mem_available: List[Float?] = []
  var mem_swap_used: List[Float?] = []
  var mem_swap_in: List[Float?] = []
  var mem_swap_out: List[Float?] = []
  var pressures: List[Float?] = []
  var pressure_warn: List[Float?] = []
  var pressure_critical: List[Float?] = []
  var psi_rows = []
  var energy_rows = []
  for i in range(loaded.rows.len()) {
    let row = loaded.rows[i]
    fail "invalid negative sample timestamp" when row.at_ms < 0
    guard i % stride == 0 else { continue }
    let raw_delta = json.decode(row.delta)?
    let delta = raw_delta.require(Delta)?
    let delta_fields = raw_delta.require(Record)?
    fail "invalid GPU delta" if "gpu" in delta_fields and delta.gpu == null
    fail "invalid power delta" if "power" in delta_fields and delta.power == null
    if delta.gpu != null {
      let raw_gpu = delta_fields.get("gpu")?.require_exact(Record)?
      fail "invalid GPU delta" unless energy_metrics.valid_gpu(delta.gpu, raw_gpu)
    }
    if delta.power != null {
      let raw_power = delta_fields.get("power")?.require_exact(Record)?
      fail "invalid power delta" unless energy_metrics.valid_power(delta.power, raw_power)
    }
    energy_rows += [energy_history.point(delta.gpu, delta.power, delta.intervalMs)]
    fail "invalid swap delta" if "swap" in delta_fields and delta.swap == null
    if delta.swap != null {
      let swap = delta_fields.get("swap")?.require_exact(sample_record.Swap)?
      fail "invalid swap delta" unless sample_record.valid_swap(swap)
    }
    let raw = json.decode(row.payload)?
    let sample = raw.require_exact(Sample)?
    let fields = raw.require(Record)?
    fail "invalid load" if "load" in fields and sample.load == null
    fail "invalid memory" if "mem" in fields and sample.mem == null
    fail "invalid psi" if "psi" in fields and sample.psi == null
    fail "invalid GPU" if "gpu" in fields and sample.gpu == null
    fail "invalid power" if "power" in fields and sample.power == null
    fail "invalid services" if "services" in fields and sample.services == null
    fail "invalid unavailable groups" if "unavailable" in fields and sample.unavailable == null
    if sample.gpu != null {
      fail "invalid GPU" unless energy_metrics.valid_gpu(sample.gpu, fields.get("gpu")?.require(Record)?)
    }
    if sample.power != null {
      fail "invalid power" unless energy_metrics.valid_power(sample.power, fields.get("power")?.require(Record)?)
    }
    if sample.services != null {
      fail "invalid services" unless service_metrics.valid(sample.services, fields.get("services")?.require()?)
    }
    if sample.unavailable != null {
      fail "invalid unavailable groups" unless group_mask.valid(sample.unavailable)
      for item in sample.unavailable {
        let key = if item == .Uptime { "uptimeMs" } else { f"{item}" }
        fail "unavailable group is present" when key in fields
      }
    }
    if sample.psi != null {
      fail "invalid psi" unless psi_metrics.valid(sample.psi, fields.get("psi")?.require(Record)?)
    }
    psi_rows += [pressure_history.point(sample.psi)]
    ats += [row.at_ms.float()]
    let covered = if has_collection and delta.intervalMs > interval { interval } else { delta.intervalMs }
    coverage += [covered.float()]
    partial += [0.0]
    counts += [if sample.cpuCount == null { null } else { sample.cpuCount.float() }]
    uptimes += [if sample.uptimeMs == null { null } else { sample.uptimeMs as Float }]
    var user = null
    var system = null
    var idle = null
    var wait_value = null
    var steal = null
    if delta.cpu != null {
      let cpu = delta.cpu
      let total = cpu.total as Float
      if total > 0.0 {
        user = number(cpu.user, total)?
        system = number(cpu.system, total)?
        idle = number(cpu.idle, total)?
        if cpu.iowait != null { wait_value = number(cpu.iowait, total)? }
        if cpu.steal != null { steal = number(cpu.steal, total)? }
      }
    }
    presence += [if user == null { null } else { 1.0 }]
    users += [user]; systems += [system]; idles += [idle]; waits += [wait_value]; steals += [steal]
    if sample.load == null {
      loads += [null]; load_one += [null]; load_five += [null]; load_fifteen += [null]
    } else {
      let load = sample.load
      loads += [1.0]
      load_one += [sample_record.load_number(load.one)?]
      load_five += [sample_record.load_number(load.five)?]
      load_fifteen += [sample_record.load_number(load.fifteen)?]
    }
    if sample.mem == null {
      memories += [null]; mem_total += [null]; mem_available += [null]; mem_swap_used += [null]
      mem_swap_in += [null]; mem_swap_out += [null]
      pressures += [null]; pressure_warn += [null]; pressure_critical += [null]
    } else {
      let mem = sample.mem
      let raw_mem = fields.get("mem")?.require(Record)?
      fail "invalid memory" unless sample_record.valid_memory(mem, raw_mem)
      memories += [1.0]
      mem_total += [mem.total as Float]
      mem_available += [mem.available as Float]
      mem_swap_used += [mem.swapTotal as Float - mem.swapFree as Float]
      if delta.swap != null and delta.intervalMs > 0 {
        let swap = delta.swap
        mem_swap_in += [rounded(swap.swapIn as Float * 1000.0 / delta.intervalMs.float())]
        mem_swap_out += [rounded(swap.swapOut as Float * 1000.0 / delta.intervalMs.float())]
      } else {
        mem_swap_in += [null]; mem_swap_out += [null]
      }
      if mem.pressure == null {
        pressures += [null]; pressure_warn += [null]; pressure_critical += [null]
      } else {
        let level = pressure_level(mem.pressure)?
        pressures += [1.0]
        pressure_warn += [if level == .Normal { 0.0 } else { 100.0 }]
        pressure_critical += [if level == .Critical { 100.0 } else { 0.0 }]
      }
    }
  }
  for i in range(roll_points.len()) {
    guard i % stride == 0 else { continue }
    let point = roll_points[i]
    ats += [point.atMs.float()]
    coverage += [point.coverageMs.float()]
    partial += [if point.partial { 1.0 } else { 0.0 }]
    counts += [if point.cpuCount == null { null } else { point.cpuCount.float() }]
    uptimes += [rounded_optional(point.uptimeMs)]
    let cpu = point.cpu
    presence += [if cpu == null { null } else { 1.0 }]
    users += [if cpu == null { null } else { rounded(cpu.user) }]
    systems += [if cpu == null { null } else { rounded(cpu.system) }]
    idles += [if cpu == null { null } else { rounded(cpu.idle) }]
    waits += [if cpu == null { null } else { rounded_optional(cpu.iowait) }]
    steals += [if cpu == null { null } else { rounded_optional(cpu.steal) }]
    let load = point.load
    loads += [if load == null { null } else { 1.0 }]
    load_one += [if load == null { null } else { rounded(load.one) }]
    load_five += [if load == null { null } else { rounded_optional(load.five) }]
    load_fifteen += [if load == null { null } else { rounded_optional(load.fifteen) }]
    let memory = point.mem
    memories += [if memory == null { null } else { 1.0 }]
    mem_total += [if memory == null { null } else { rounded(memory.total) }]
    mem_available += [if memory == null { null } else { rounded_optional(memory.available) }]
    mem_swap_used += [if memory == null { null } else { rounded_optional(memory.swapUsed) }]
    mem_swap_in += [if memory == null { null } else { rounded_optional(memory.swapInBytesPerSec) }]
    mem_swap_out += [if memory == null { null } else { rounded_optional(memory.swapOutBytesPerSec) }]
    let pressure = memory?.pressure
    pressures += [if pressure == null { null } else { 1.0 }]
    pressure_warn += [if pressure == null { null } else { rounded(pressure.warnPct) }]
    pressure_critical += [if pressure == null { null } else { rounded_optional(pressure.criticalPct) }]
    psi_rows += [rolled_psi(point.psi)]
    energy_rows += [rolled_energy(point.gpu, point.power)]
  }
  let columns: List[Column] = collect {
    if ! ats.is_empty() {
      yield @[column("atMs", false, ats), column("coverageMs", false, coverage), column("partial", true, partial)]
      for item in [
        column("cpuCount", false, counts),
        column("uptimeMs", false, uptimes),
        column("cpu", true, presence),
        column("cpu.user", false, users),
        column("cpu.system", false, systems),
        column("cpu.idle", false, idles),
        column("cpu.iowait", false, waits),
        column("cpu.steal", false, steals),
        column("load", true, loads),
        column("load.one", false, load_one),
        column("load.five", false, load_five),
        column("load.fifteen", false, load_fifteen),
        column("mem", true, memories),
        column("mem.total", false, mem_total),
        column("mem.available", false, mem_available),
        column("mem.swapUsed", false, mem_swap_used),
        column("mem.swapInBytesPerSec", false, mem_swap_in),
        column("mem.swapOutBytesPerSec", false, mem_swap_out),
        column("mem.pressure", true, pressures),
        column("mem.pressure.warnPct", false, pressure_warn),
        column("mem.pressure.criticalPct", false, pressure_critical),
      ] {
        var found = false
        for value in item.values { if value != null { found = true } }
        yield item when found
      }
      let names = pressure_history.names()
      for index in range(names.len()) {
        let values = [row[index] for row in psi_rows]
        var found = false
        for value in values { if value != null { found = true } }
        yield column(names[index], index in [0, 1, 8, 15], values) when found
      }
      let energy_names = energy_history.names()
      for index in range(energy_names.len()) {
        let values = [rounded_optional(row[index]) for row in energy_rows]
        var found = false
        for value in values { if value != null { found = true } }
        yield column(energy_names[index], index in [0, 2], values) when found
      }
    }
  }
  var descriptors = []
  var payload = []
  for item in columns {
    var nullable = false
    for value in item.values { if value == null { nullable = true } }
    let name = json.encode(item.name)?
    let null_text = if nullable { "true" } else { "false" }
    let wire_type = if item.is_byte { "u8" } else { "f64" }
    descriptors += [f"""{{"name":{name},"type":"{wire_type}","nullable":{null_text}}}"""]
    payload += [encode_column(item)?]
  }
  let host_json = json.encode(host_id)?
  let fields = descriptors.join(",")
  let count = ats.len()
  let step = interval * stride
  let resolution_text = match resolution { Raw => "raw", Minute => "1m", Hourly => "1h" }
  let meta = f"""{{"metadata":{{"format":"stats-history","node":{{"form":"points","metadata":{{"hostId":{host_json},"range":"{range}","kind":"summary","fromMs":{from_ms},"toMs":{to_ms},"resolution":"{resolution_text}","stepMs":{step}}},"series":[{{"metadata":{{}},"table":"0"}}]}}}},"tables":[{{"name":"0","rows":{count},"columns":[{fields}]}}]}}"""
  let metadata = bytes.from_text(meta)
  let padding = (8 - (16 + metadata.len()) % 8) % 8
  let body = bytes.concat(payload)
  let length = 16 + metadata.len() + padding + body.len()
  fail "frame too large" if length > 33554432 or metadata.len() > 4194304 or count > 16384
  bytes.concat([b"STC1", bytes.pack_le(1, 2)?, bytes.zero(2)?, bytes.pack_le(metadata.len(), 4)?, bytes.pack_le(length, 4)?, metadata, bytes.zero(padding)?, body])
}
