##! Host history byte volumes and their exact boundary coverage.
use gauge_json
use history_data
use volume_totals

## History resolution chosen by the caller for this window.
export enum Resolution { Raw, Minute, Hourly }
## Host byte totals and an optional uptime on the latest sample.
export type Volume = {window: volume_totals.Totals, boundaryLimited: Bool, sinceBoot: volume_totals.Totals, uptimeMs: Str?}
type DeltaRow = {delta: Str}
type PayloadRow = {payload: Str}
type Aggregate = {sum: volume_totals.Sum, limited: Bool}
type Boot = {totals: volume_totals.Totals, uptime: Str?}
enum Device { Disk, Net }

pure optional_text(fields: Record, key: Str) -> Result[Str?, Error] {
  return Ok(null) when key not in fields
  let value = fields.get(key)?
  fail "null volume counter" when value == null
  Ok(value.require(Str)?)
}

pure add_item(sum: volume_totals.Sum, value: Any, kind: Device) -> Result[volume_totals.Sum, Error] {
  let fields = value.require(Record)?
  match kind {
    Disk => volume_totals.disk(sum, optional_text(fields, "readSectors")?, optional_text(fields, "writeSectors")?)
    Net => volume_totals.network(sum, optional_text(fields, "rxBytes")?, optional_text(fields, "txBytes")?)
  }
}

pure devices(sum: volume_totals.Sum, value: Any, kind: Device) -> Result[volume_totals.Sum, Error] {
  let entries = value.require(Map[Any])?
  var result = sum
  for {key: _, value: item} in entries { result = add_item(result, item, kind)? }
  Ok(result)
}

pure delta(sum: volume_totals.Sum, text: Str, require_interval: Bool) -> Result[volume_totals.Sum, Error] {
  let fields = json.decode(text)?.require(Record)?
  if require_interval {
    let interval = (fields.get("intervalMs") ?? 0).require(Int)?
    return Ok(sum) when interval <= 0
  }
  var result = sum
  for key in ["disks", "nets"] {
    if key in fields {
      let value = fields.get(key)?
      fail "null volume device group" when value == null
      result = devices(result, value, if key == "disks" { .Disk } else { .Net })?
    }
  }
  Ok(result)
}

pure rollup(sum: volume_totals.Sum, text: Str) -> Result[volume_totals.Sum, Error] {
  let fields = gauge_json.decode(text)?.value.require(Record)?
  let disks = fields.get("disks")?
  let nets = fields.get("nets")?
  let with_disks = devices(sum, disks, .Disk)?
  devices(with_disks, nets, .Net)
}

pure bucket(text: Str) -> Result[Int, Error] {
  let fields = gauge_json.decode(text)?.value.require(Record)?
  let value = fields.get("bucketMs")?.require(Int)?
  fail "invalid volume bucket" when value < 0 or value > 9007199254740991
  Ok(value)
}

proc raw_edge(db: SqliteDb, host_id: Str, from_ms: Int, to_ms: Int, sum: volume_totals.Sum) -> Result[volume_totals.Sum, Error] {
  let rows = sqlite.rows(db, "SELECT delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ?", [host_id, from_ms, to_ms])?.require(List[DeltaRow])?
  var result = sum
  for row in rows { result = delta(result, row.delta, false)? }
  Ok(result)
}

proc edge(db: SqliteDb, host_id: Str, from_ms: Int, to_ms: Int, kind: Resolution, now_ms: Int, sum: volume_totals.Sum) -> Result[Aggregate, Error] {
  return Ok(Aggregate(sum:, limited: false)) when from_ms >= to_ms
  if kind == .Minute {
    return Ok(Aggregate(sum:, limited: true)) when from_ms < now_ms - 172800000
    return Ok(Aggregate(raw_edge(db, host_id, from_ms, to_ms, sum)?, false))
  }
  fail "invalid rolled resolution" unless kind == .Hourly
  return Ok(Aggregate(sum:, limited: true)) when from_ms < now_ms - 604800000
  let rows = sqlite.rows(db, "SELECT payload FROM rollups WHERE host_id = ? AND resolution = '1m' AND bucket_ms >= ? AND bucket_ms < ?", [host_id, from_ms, to_ms])?.require(List[PayloadRow])?
  let payloads = [row.payload for row in rows]
  window(db, host_id, from_ms, to_ms, .Minute, now_ms, sum, payloads)
}

pure ceil_bucket(value: Int, step: Int) -> Int {
  if value >= 0 { (value + step - 1) / step * step } else { 0 - (0 - value) / step * step }
}

pure floor_bucket(value: Int, step: Int) -> Int {
  if value >= 0 { value / step * step } else { 0 - (0 - value + step - 1) / step * step }
}

proc window(db: SqliteDb, host_id: Str, from_ms: Int, to_ms: Int, kind: Resolution, now_ms: Int, initial: volume_totals.Sum, payloads: List[Str]) -> Result[Aggregate, Error] {
  let step = if kind == .Minute { 60000 } else { 3600000 }
  let rounded = ceil_bucket(from_ms, step)
  let left_end = if to_ms < rounded { to_ms } else { rounded }
  let floor_end = floor_bucket(to_ms, step)
  let right_start = if left_end > floor_end { left_end } else { floor_end }
  var sum = initial
  for payload in payloads {
    let at = bucket(payload)?
    if at >= left_end and at < right_start { sum = rollup(sum, payload)? }
  }
  let left = edge(db, host_id, from_ms, left_end, kind, now_ms, sum)?
  let right = edge(db, host_id, right_start, to_ms, kind, now_ms, left.sum)?
  Ok(Aggregate(right.sum, left.limited or right.limited))
}

proc since_boot(db: SqliteDb, host_id: Str) -> Result[Boot, Error] {
  let rows = sqlite.rows(db, "SELECT payload FROM samples WHERE host_id = ? ORDER BY at_ms DESC, received_at_ms DESC LIMIT 1", [host_id])?.require(List[PayloadRow])?
  var sum = volume_totals.empty()
  var uptime = null
  if !rows.is_empty() {
    let sample = json.decode(rows[0].payload)?.require(Record)?
    uptime = optional_text(sample, "uptimeMs")?
    if uptime != null { fail "invalid uptime" unless rx"\A(0|[1-9][0-9]*)\z".matches(uptime) }
    for key in ["disks", "nets"] {
      if key in sample {
        let values = sample.get(key)?.require(List[Any])?
        for value in values { sum = add_item(sum, value, if key == "disks" { .Disk } else { .Net })? }
      }
    }
  }
  Ok(Boot(totals: volume_totals.finish(sum)?, uptime:))
}

## Compute the unsampled window and latest boot totals using an open SQLite connection.
export proc load(db: SqliteDb, host_id: Str, source: history_data.Source, from_ms: Int, to_ms: Int, resolution: Resolution, now_ms: Int) -> Result[Volume, Error] {
  fail "invalid volume window" when from_ms < -9007199254740991 or from_ms > to_ms or to_ms > 9007199254740991 or now_ms < 0 or now_ms > 9007199254740991
  let initial = volume_totals.empty()
  let result = match source {
    history_data.Raw(rows) => {
      fail "volume resolution mismatch" unless resolution == .Raw
      var sum = initial
      for row in rows { sum = delta(sum, row.delta, true)? }
      Aggregate(sum:, limited: false)
    }
    history_data.Rolled(rows) => {
      fail "volume resolution mismatch" if resolution == .Raw
      window(db, host_id, from_ms, to_ms + 1, resolution, now_ms, initial, rows)?
    }
  }
  let latest = since_boot(db, host_id)?
  Ok(Volume(window: volume_totals.finish(result.sum)?, boundaryLimited: result.limited, sinceBoot: latest.totals, uptimeMs: latest.uptime))
}

## Serialize a volume in the same order and with the same omitted fields as Node.
export pure serialize(value: Volume) -> Result[Str, Error] {
  let window_text = volume_totals.serialize(value.window)?
  let boot = volume_totals.serialize(value.sinceBoot)?
  let limited = if value.boundaryLimited { "true" } else { "false" }
  let uptime = if let item = value.uptimeMs { ",\"uptimeMs\":" + json.encode(item)? } else { "" }
  Ok(f"{{\"window\":{window_text},\"boundaryLimited\":{limited},\"sinceBoot\":{boot}{uptime}}}")
}
