##! CPU and gauge minute rollups within an existing ingest transaction.

type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
type Load = {one: Str, five: Str, fifteen: Str}
type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Cpu?, cpuCount: Int?, uptimeMs: Str?, load: Load?}
enum GaugeOrder { LoadGauge, UptimeGauge, CpuCountGauge }
type Delta = {intervalMs: Int, cpu: Cpu?, disks: Map[Any], nets: Map[Any]}
type Raw = {payload: Str, delta: Str}
type Host = {collection: Str?}

pure uptime_number(value: Str) -> Result[Float, Error] {
  fail "invalid uptime" when value.is_empty() or value.byte_len() > 20
  fail "invalid uptime" when value.byte_len() > 1 and value.starts_with("0")
  for digit in bytes.from_text(value) { fail "invalid uptime" when digit < 48 or digit > 57 }
  fail "invalid uptime" when value.byte_len() == 20 and value > "18446744073709551615"
  Ok(value as Float)
}

pure load_number(value: Str) -> Result[Float, Error] {
  let size = value.byte_len()
  fail "invalid load" if size < 5 or size > 10
  let whole = value[0..size - 4]
  fail "invalid load" if whole.byte_len() > 1 and whole.starts_with("0")
  fail "invalid load" unless value[size - 4..size - 3] == "."
  for digit in bytes.from_text(whole + value[size - 3..size]) {
    fail "invalid load" when digit < 48 or digit > 57
  }
  Ok(value as Float)
}

pure number_json(value: Float) -> Str {
  let digits = f"{value}"
  return digits when digits.byte_len() <= 21
  var end = digits.byte_len()
  while end > 1 and digits[end - 1..end] == "0" { end -= 1 }
  let exponent = digits.byte_len() - 1
  return f"{digits[0..1]}e+{exponent}" when end == 1
  f"{digits[0..1]}.{digits[1..end]}e+{exponent}"
}

pure add(a: Str, b: Str) -> Result[Str, Error] {
  var result = ""
  var carry = 0
  let size = if a.byte_len() > b.byte_len() { a.byte_len() } else { b.byte_len() }
  for i in range(size) {
    var value = carry
    if i < a.byte_len() { value += a[a.byte_len() - i - 1..a.byte_len() - i] as Int }
    if i < b.byte_len() { value += b[b.byte_len() - i - 1..b.byte_len() - i] as Int }
    result = f"{value % 10}{result}"
    carry = value / 10
  }
  if carry > 0 { result = f"{carry}{result}" }
  Ok(result)
}

pure sum_cpu(a: Cpu, b: Cpu) -> Result[Cpu, Error] {
  var iowait = null
  var steal = null
  if a.iowait != null and b.iowait != null { iowait = add(a.iowait, b.iowait)? }
  if a.steal != null and b.steal != null { steal = add(a.steal, b.steal)? }
  Ok(Cpu(user: add(a.user, b.user)?, system: add(a.system, b.system)?, idle: add(a.idle, b.idle)?, total: add(a.total, b.total)?, iowait:, steal:))
}

proc minute(db: SqliteDb, host_id: Str, bucket: Int) {
  let rows = sqlite.rows(db, "SELECT payload, delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ? ORDER BY mono_ms", [host_id, bucket, bucket + 60000])?.require(List[Raw])?
  if rows.is_empty() {
    let _ = db.execute("DELETE FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms = ?", [host_id, bucket])?
    return
  }
  var coverage = 0
  var cpu: Cpu? = null
  var cpu_count_sum = 0
  var cpu_count_samples = 0
  var uptime_sum = 0.0
  var uptime_samples = 0
  var gauge_order: List[GaugeOrder] = []
  var load_one = 0.0
  var load_five = 0.0
  var load_fifteen = 0.0
  var load_samples = 0
  for row in rows {
    let decoded = json.decode(row.payload)?
    let sample = decoded.require_exact(Sample)?
    let fields = decoded.require(Record)?
    fail "invalid load" if "load" in fields and sample.load == null
    if sample.load != null {
      if load_samples == 0 { gauge_order += [.LoadGauge] }
      load_one += load_number(sample.load.one)?
      load_five += load_number(sample.load.five)?
      load_fifteen += load_number(sample.load.fifteen)?
      load_samples += 1
    }
    if sample.uptimeMs != null {
      if uptime_samples == 0 { gauge_order += [.UptimeGauge] }
      uptime_sum += uptime_number(sample.uptimeMs)?
      uptime_samples += 1
    }
    if sample.cpuCount != null {
      if cpu_count_samples == 0 { gauge_order += [.CpuCountGauge] }
      fail "invalid cpu count" if sample.cpuCount < 1 or sample.cpuCount > 4096
      fail "cpu count sum exceeds exact range" if cpu_count_sum > 9007199254740991 - sample.cpuCount
      cpu_count_sum += sample.cpuCount
      cpu_count_samples += 1
    }
    let delta = json.decode(row.delta)?.require_exact(Delta)?
    fail "unsupported device delta" unless delta.disks.is_empty() and delta.nets.is_empty()
    fail "negative interval" if delta.intervalMs < 0
    coverage += delta.intervalMs
    if delta.cpu != null {
      if cpu == null { cpu = delta.cpu } else { cpu = sum_cpu(cpu, delta.cpu)? }
    }
  }
  let partial = coverage < 48000
  var cpu_json = ""
  if cpu != null {
    var optional = ""
    if cpu.iowait != null { optional += f""",\"iowait\":\"{cpu.iowait}\"""" }
    if cpu.steal != null { optional += f""",\"steal\":\"{cpu.steal}\"""" }
    cpu_json = f""",\"cpu\":{{\"user\":\"{cpu.user}\",\"system\":\"{cpu.system}\",\"idle\":\"{cpu.idle}\",\"total\":\"{cpu.total}\"{optional}}}"""
  }
  let partial_json = if partial { "true" } else { "false" }
  let count = rows.len()
  let uptime_value = number_json(uptime_sum)
  let uptime_gauge = f"""\"uptimeMs\":{{\"sum\":{uptime_value},\"count\":{uptime_samples}}}"""
  let cpu_gauge = f"""\"cpuCount\":{{\"sum\":{cpu_count_sum},\"count\":{cpu_count_samples}}}"""
  let load_one_json = number_json(load_one)
  let load_five_json = number_json(load_five)
  let load_fifteen_json = number_json(load_fifteen)
  let load_gauges = f"""\"load.one\":{{\"sum\":{load_one_json},\"count\":{load_samples}}},\"load.five\":{{\"sum\":{load_five_json},\"count\":{load_samples}}},\"load.fifteen\":{{\"sum\":{load_fifteen_json},\"count\":{load_samples}}}"""
  let fields: List[Str] = collect {
    for item in gauge_order {
      yield match item { LoadGauge => load_gauges, UptimeGauge => uptime_gauge, CpuCountGauge => cpu_gauge }
    }
  }
  let gauges = f"{{{fields.join(",")}}}"
  let payload = f"""{{\"v\":1,\"bucketMs\":{bucket},\"samples\":{count},\"coverageMs\":{coverage},\"partial\":{partial_json}{cpu_json},\"gauges\":{gauges},\"psi\":{{}},\"disks\":{{}},\"nets\":{{}},\"filesystems\":{{}}}}"""
  let partial_int = if partial { 1 } else { 0 }
  let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, ?, ?, ?) ON CONFLICT (host_id, resolution, bucket_ms) DO UPDATE SET coverage_ms = excluded.coverage_ms, partial = excluded.partial, payload = excluded.payload", [host_id, bucket, coverage, partial_int, payload])?
}

## Rebuilds minute buckets and schedules hours in the caller's transaction.
export proc rebuild(db: SqliteDb, host_id: Str, minutes: List[Int]) -> Result[Unit, Error] {
  fail "rollup rebuild requires a transaction" unless db.in_transaction()
  let hosts = sqlite.rows(db, "SELECT collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
  fail "unsupported collection profile" if hosts.len() != 1 or hosts[0].collection != null
  for bucket in minutes |> unique-by . |> sort() {
    fail "invalid minute bucket" if bucket < 0 or bucket % 60000 != 0
    minute(db, host_id, bucket)
    let hour = bucket / 3600000 * 3600000
    let _ = db.execute("INSERT OR IGNORE INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, ?)", [host_id, hour])?
  }
}
