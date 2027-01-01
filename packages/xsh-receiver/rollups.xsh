##! CPU-only minute rollups within an existing ingest transaction.

type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Cpu?, cpuCount: Int?}
type Delta = {intervalMs: Int, cpu: Cpu?, disks: Map[Any], nets: Map[Any]}
type Raw = {payload: Str, delta: Str}
type Host = {collection: Str?}

pure add(a: Str, b: Str) -> Result[Str, Error] {
  var result = ""
  var carry = 0
  let size = if a.byte_len() > b.byte_len() { a.byte_len() } else { b.byte_len() }
  for i in range(size) {
    var value = carry
    if i < a.byte_len() { value += a[a.byte_len() - i - 1..a.byte_len() - i].parse_int()? }
    if i < b.byte_len() { value += b[b.byte_len() - i - 1..b.byte_len() - i].parse_int()? }
    result = f"{value % 10}{result}"
    carry = value / 10
  }
  if carry > 0 { result = f"{carry}{result}" }
  Ok(result)
}

pure sum_cpu(a: Cpu, b: Cpu) -> Result[Cpu, Error] {
  var iowait: Str? = null
  var steal: Str? = null
  if a.iowait != null and b.iowait != null { iowait = add(a.iowait, b.iowait)? }
  if a.steal != null and b.steal != null { steal = add(a.steal, b.steal)? }
  Ok(Cpu(user: add(a.user, b.user)?, system: add(a.system, b.system)?, idle: add(a.idle, b.idle)?, total: add(a.total, b.total)?, iowait:, steal:))
}

proc minute(db: SqliteDb, host_id: Str, bucket: Int) -> Result[Unit, Error] {
  let rows = sqlite.rows(db, "SELECT payload, delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ? ORDER BY mono_ms", [host_id, bucket, bucket + 60000])?.require(List[Raw])?
  if rows.is_empty() {
    let _ = db.execute("DELETE FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms = ?", [host_id, bucket])?
    return
  }
  var coverage = 0
  var cpu: Cpu? = null
  var cpu_count_sum = 0
  var cpu_count_samples = 0
  for row in rows {
    let sample = json.decode(row.payload)?.require_exact(Sample)?
    if sample.cpuCount != null {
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
  var gauges = "{}"
  if cpu_count_samples > 0 { gauges = f"""{{\"cpuCount\":{{\"sum\":{cpu_count_sum},\"count\":{cpu_count_samples}}}}}""" }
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
    let hour = (bucket / 3600000) * 3600000
    let _ = db.execute("INSERT OR IGNORE INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, ?)", [host_id, hour])?
  }
}
