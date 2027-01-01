##! Binary summary history for CPU-only synthetic samples.
type Host = {collection: Str?}
type Collection = {sampleIntervalMs: Int}
type Row = {at_ms: Int, delta: Str, payload: Str}
type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
type Sample = {seq: Str?, atMs: Str?, monoMs: Str?, cpu: Cpu?, cpuCount: Int?, uptimeMs: Str?}
type Delta = {intervalMs: Int, cpu: Cpu?}
type Column = {name: Str, is_byte: Bool, values: List[Float?]}

pure number(value: Str, total: Float) -> Result[Float, Error] {
  let share = value.parse_float()? / total * 100.0
  Ok((share * 1000.0 + 0.5).floor().float() / 1000.0)
}

pure column(name: Str, is_byte: Bool, values: List[Float?]) -> Column {
  Column(name:, is_byte:, values:)
}

pure encode_column(item: Column) -> Result[Bytes, Error] {
  var chunks: List[Bytes] = []
  var nullable = false
  for value in item.values { if value == null { nullable = true } }
  if nullable {
    var mask: List[Int] = []
    var current = 0
    var bit = 1
    for value in item.values {
      if value != null { current += bit }
      bit *= 2
      if bit == 256 { mask += [current]; current = 0; bit = 1 }
    }
    if bit != 1 { mask += [current] }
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

## Reads a one-hour CPU-only summary frame from a migrated disposable database.
export proc summary(database: Path, host_id: Str, now_ms: Int) -> Result[Bytes, Error] {
  fail "invalid clock" if now_ms < 3600000
  let to_ms = now_ms / 15000 * 15000
  let from_ms = to_ms - 3600000
  let loaded = with db = sqlite.open(database, mode: .ReadOnly)? {
    let hosts = sqlite.rows(db, "SELECT collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[Host])?
    fail "host not found" if hosts.len() != 1
    let rows = sqlite.rows(db, "SELECT at_ms, delta, payload FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms <= ? ORDER BY at_ms ASC, mono_ms ASC", [host_id, from_ms, to_ms])?.require(List[Row])?
    {host: hosts[0], rows}
  }?
  var interval = 15000
  var has_collection = false
  if loaded.host.collection != null {
    interval = json.decode(loaded.host.collection)?.require(Collection)?.sampleIntervalMs
    has_collection = true
  }
  fail "invalid collection interval" if interval <= 0
  let needed_stride = (loaded.rows.len() + 899) / 900
  let stride = if needed_stride < 1 { 1 } else { needed_stride }
  var ats: List[Float?] = []
  var coverage: List[Float?] = []
  var partial: List[Float?] = []
  var counts: List[Float?] = []
  var uptimes: List[Float?] = []
  var presence: List[Float?] = []
  var users: List[Float?] = []
  var systems: List[Float?] = []
  var idles: List[Float?] = []
  var waits: List[Float?] = []
  var steals: List[Float?] = []
  for i in range(loaded.rows.len()) {
    if i % stride != 0 { continue }
    let row = loaded.rows[i]
    let delta = json.decode(row.delta)?.require(Delta)?
    let sample = json.decode(row.payload)?.require_exact(Sample)?
    ats += [row.at_ms.float()]
    let covered = if has_collection and delta.intervalMs > interval { interval } else { delta.intervalMs }
    coverage += [covered.float()]
    partial += [0.0]
    counts += [if sample.cpuCount == null { null } else { sample.cpuCount.float() }]
    uptimes += [if sample.uptimeMs == null { null } else { sample.uptimeMs.parse_float()? }]
    var user: Float? = null
    var system: Float? = null
    var idle: Float? = null
    var wait_value: Float? = null
    var steal: Float? = null
    if delta.cpu != null {
      let cpu = delta.cpu
      let total = cpu.total.parse_float()?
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
  }
  var columns: List[Column] = []
  if !ats.is_empty() {
    columns += [column("atMs", false, ats), column("coverageMs", false, coverage), column("partial", true, partial)]
    for item in [column("cpuCount", false, counts), column("uptimeMs", false, uptimes), column("cpu", true, presence), column("cpu.user", false, users), column("cpu.system", false, systems), column("cpu.idle", false, idles), column("cpu.iowait", false, waits), column("cpu.steal", false, steals)] {
      var found = false
      for value in item.values { if value != null { found = true } }
      if found { columns += [item] }
    }
  }
  var descriptors: List[Str] = []
  var payload: List[Bytes] = []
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
  let meta = f"""{{"metadata":{{"format":"stats-history","node":{{"form":"points","metadata":{{"hostId":{host_json},"range":"1h","kind":"summary","fromMs":{from_ms},"toMs":{to_ms},"resolution":"raw","stepMs":{step}}},"series":[{{"metadata":{{}},"table":"0"}}]}}}},"tables":[{{"name":"0","rows":{count},"columns":[{fields}]}}]}}"""
  let metadata = bytes.from_text(meta)
  let padding = (8 - (16 + metadata.len()) % 8) % 8
  let body = bytes.concat(payload)
  let length = 16 + metadata.len() + padding + body.len()
  fail "frame too large" if length > 33554432 or metadata.len() > 4194304 or count > 16384
  bytes.concat([b"STC1", bytes.pack_le(1, 2)?, bytes.zero(2)?, bytes.pack_le(metadata.len(), 4)?, bytes.pack_le(length, 4)?, metadata, bytes.zero(padding)?, body])
}
