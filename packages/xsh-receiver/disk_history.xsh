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

pure ratio(numerator: Str?, denominator: Str?) -> Result[Float?, Error] {
  return Ok(null) when numerator == null or denominator == null
  let amount = history_data.counter(numerator)?
  let count = history_data.counter(denominator)?
  if count <= 0.0 { Ok(null) } else { Ok(amount / count) }
}

pure raw_values(disk: disk_metrics.Disk, elapsed: Int) -> Result[List[Float?], Error] {
  let duration = elapsed.float()
  let read = history_data.counter(disk.readSectors)? * 512.0 * 1000.0 / duration
  let write = history_data.counter(disk.writeSectors)? * 512.0 * 1000.0 / duration
  let reads = history_data.counter(disk.reads)? * 1000.0 / duration
  let writes = history_data.counter(disk.writes)? * 1000.0 / duration
  let busy = if disk.ioMs == null { null } else { history_data.counter(disk.ioMs)? / duration * 100.0 }
  let read_latency = ratio(disk.readMs, disk.reads)?
  let write_latency = ratio(disk.writeMs, disk.writes)?
  let queue = if disk.weightedIoMs == null { null } else { history_data.counter(disk.weightedIoMs)? / duration }
  Ok([read, write, reads, writes, busy, read_latency, write_latency, queue])
}

pure roll_values(item: Counters, coverage: Float) -> Result[List[Float?], Error] {
  let read = history_data.rate(item.readSectors, coverage, 512.0)?
  let write = history_data.rate(item.writeSectors, coverage, 512.0)?
  let reads = history_data.rate(item.reads, coverage, 1.0)?
  let writes = history_data.rate(item.writes, coverage, 1.0)?
  let busy = if item.ioMs == null { null } else { history_data.rate(item.ioMs, coverage, 1.0)? / 1000.0 * 100.0 }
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
        fail "invalid disk id" unless disk_metrics.valid_id(id)
        let fields = raw.require(Record)?
        let counters = raw.require_exact(Counters)?
        for key in fields.keys() {
          let element = fields.get(key)?
          fail "null disk counter" if element == null
          let _ = history_data.counter(element.require()?)?
        }
        let coverage = if counters.coveredMs == null { value.coverageMs.float() } else { history_data.counter(counters.coveredMs)? }
        yield history_data.Point(id:, name: null, at_ms: value.bucketMs, values: roll_values(counters, coverage)?)
      }
    }
  }
  Ok(points)
}

## Convert raw or persisted disk histories to grouped, sampled frame columns.
export pure project(source: history_data.Source, interval: Int) -> Result[history_frame.Group, Error] {
  let points = match source {
    history_data.Raw(rows) => raw_points(rows)?
    history_data.Rolled(payloads) => rolled_points(payloads)?
  }
  history_series.project(points, FIELDS, interval)
}
