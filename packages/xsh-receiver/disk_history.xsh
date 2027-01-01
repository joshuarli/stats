##! Project stored disk deltas and rollups into host history series.
use disk_metrics
use gauge_json
use history_data
use history_frame
use history_series

type Sample = {atMs: Str}
type Delta = {intervalMs: Int, disks: Map[Any]}
type Rollup = {v: Int, bucketMs: Int, coverageMs: Int, disks: Map[Any]}
type Counters = {reads: Str?, readSectors: Str?, writes: Str?, writeSectors: Str?, ioMs: Str?, readMs: Str?, writeMs: Str?, weightedIoMs: Str?, readsTimed: Str?, writesTimed: Str?, weightedCoveredMs: Str?, coveredMs: Str?}

const FIELDS = ["readBytesPerSec", "writeBytesPerSec", "readsPerSec", "writesPerSec", "busyPct", "readLatencyMs", "writeLatencyMs", "queueDepth"]

pure decimal(value: Str) -> Result[Float, Error] {
  fail "invalid disk counter" unless rx"\A(0|[1-9][0-9]*)\z".matches(value)
  fail "disk counter exceeds finite range" if value.byte_len() > 100
  Ok(value as Float)
}

pure disk_id(id: Str) -> Bool {
  return false unless rx"\A(0|[1-9][0-9]{0,3}):(0|[1-9][0-9]{0,6})\z".matches(id)
  let parts = id.split(":")
  parts[0] as Int <= 4095 and parts[1] as Int <= 1048575
}

pure rate(value: Str?, coverage: Float, multiplier: Float) -> Result[Float, Error] {
  return Ok(0.0) when value == null
  let number = decimal(value)?
  if coverage <= 0.0 { Ok(0.0) } else { Ok(number * multiplier * 1000.0 / coverage) }
}

pure ratio(numerator: Str?, denominator: Str?) -> Result[Float?, Error] {
  return Ok(null) when numerator == null or denominator == null
  let amount = decimal(numerator)?
  let count = decimal(denominator)?
  if count <= 0.0 { Ok(null) } else { Ok(amount / count) }
}

pure raw_values(disk: disk_metrics.Disk, elapsed: Int) -> Result[List[Float?], Error] {
  let duration = elapsed.float()
  let read = decimal(disk.readSectors)? * 512.0 * 1000.0 / duration
  let write = decimal(disk.writeSectors)? * 512.0 * 1000.0 / duration
  let reads = decimal(disk.reads)? * 1000.0 / duration
  let writes = decimal(disk.writes)? * 1000.0 / duration
  let busy = if disk.ioMs == null { null } else { decimal(disk.ioMs)? / duration * 100.0 }
  let read_latency = ratio(disk.readMs, disk.reads)?
  let write_latency = ratio(disk.writeMs, disk.writes)?
  let queue = if disk.weightedIoMs == null { null } else { decimal(disk.weightedIoMs)? / duration }
  Ok([read, write, reads, writes, busy, read_latency, write_latency, queue])
}

pure roll_values(item: Counters, coverage: Float) -> Result[List[Float?], Error] {
  let read = rate(item.readSectors, coverage, 512.0)?
  let write = rate(item.writeSectors, coverage, 512.0)?
  let reads = rate(item.reads, coverage, 1.0)?
  let writes = rate(item.writes, coverage, 1.0)?
  let busy = if item.ioMs == null { null } else { rate(item.ioMs, coverage, 1.0)? / 1000.0 * 100.0 }
  let read_latency = ratio(item.readMs, item.readsTimed)?
  let write_latency = ratio(item.writeMs, item.writesTimed)?
  let queue = ratio(item.weightedIoMs, item.weightedCoveredMs)?
  Ok([read, write, reads, writes, busy, read_latency, write_latency, queue])
}

pure raw_points(rows: List[history_data.Row]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for row in rows {
      let sample = json.decode(row.payload)?.require(Sample)?
      fail "invalid sample timestamp" if row.at_ms < 0 or row.at_ms > 9007199254740991 or sample.atMs != f"{row.at_ms}"
      let delta = json.decode(row.delta)?.require(Delta)?
      fail "invalid disk interval" if delta.intervalMs < 0 or delta.intervalMs > 9007199254740991
      fail "too many disk deltas" if delta.disks.keys().len() > 16
      for {key: id, value: raw} in delta.disks {
        let disk = raw.require_exact(disk_metrics.Disk)?
        let fields = raw.require(Record)?
        fail "invalid disk delta" unless disk.id == id and disk.inFlight == null and "inFlight" not in fields and disk_metrics.valid([disk], [fields])
        if delta.intervalMs > 0 {
          yield history_data.Point(id:, name: disk.name, at_ms: row.at_ms, values: raw_values(disk, delta.intervalMs)?)
        }
      }
    }
  }
  Ok(points)
}

pure rolled_points(payloads: List[Str]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for payload in payloads {
      let value = gauge_json.decode(payload)?.value.require(Rollup)?
      fail "invalid disk rollup" if value.v != 1 or value.bucketMs < 0 or value.bucketMs > 9007199254740991 or value.coverageMs < 0 or value.coverageMs > 9007199254740991
      fail "too many disk rollups" if value.disks.keys().len() > 16
      for {key: id, value: raw} in value.disks {
        fail "invalid disk id" unless disk_id(id)
        let fields = raw.require(Record)?
        let counters = raw.require_exact(Counters)?
        for key in fields.keys() {
          let element = fields.get(key)?
          fail "null disk counter" if element == null
          let _ = decimal(element.require()?)?
        }
        let coverage = if counters.coveredMs == null { value.coverageMs.float() } else { decimal(counters.coveredMs)? }
        yield history_data.Point(id:, name: null, at_ms: value.bucketMs, values: roll_values(counters, coverage)?)
      }
    }
  }
  Ok(points)
}

## Convert raw or persisted disk histories to grouped, sampled frame columns.
export pure project(source: history_data.Source, interval: Int) -> Result[history_frame.Group, Error] {
  fail "invalid history interval" when interval <= 0 or interval > 9007199254740991
  let points = match source {
    history_data.Raw(rows) => raw_points(rows)?
    history_data.Rolled(payloads) => rolled_points(payloads)?
  }
  history_series.project(points, FIELDS, interval)
}
