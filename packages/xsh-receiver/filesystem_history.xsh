##! Project stored filesystem gauges into device history columns.
use counters
use filesystem_metrics
use gauge_json
use history_data
use history_frame
use history_series
use sample_record

type Delta = {intervalMs: Int}
type Rollup = {v: Int, bucketMs: Int, samples: Int, coverageMs: Int, partial: Bool, filesystems: Map[Any]}
type FileGauges = {total: Any, available: Any}
type Gauge = {sum: Any, count: Int}

pure average(value: Any) -> Result[Float, Error] {
  let gauge = value.require_exact(Gauge)?
  let amount = if let Ok(integer) = gauge.sum.require(Int) { integer.float() } else { gauge.sum.require(Float)? }
  fail "invalid filesystem gauge" if amount < 0.0 or amount > 1e100 or gauge.count < 0 or gauge.count > 9007199254740991
  Ok(amount / (if gauge.count < 1 { 1.0 } else { gauge.count.float() }))
}

pure raw_points(rows: List[history_data.Row]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for row in rows {
      fail "invalid sample timestamp" if row.at_ms < 0 or row.at_ms > 9007199254740991
      let delta = json.decode(row.delta)?.require(Delta)?
      fail "invalid delta interval" if delta.intervalMs < 0 or delta.intervalMs > 9007199254740991
      let raw = json.decode(row.payload)?
      let sample = raw.require_exact(sample_record.Sample)?
      let fields = raw.require(Record)?
      fail "invalid sample timestamp" unless counters.valid_decimal(sample.atMs) and sample.atMs == f"{row.at_ms}"
      fail "null filesystem sample" if "filesystems" in fields and sample.filesystems == null
      if let filesystems = sample.filesystems {
        fail "invalid filesystem sample" unless filesystem_metrics.valid(filesystems)
        for value in filesystems {
          yield history_data.Point(id: value.id, name: null, at_ms: row.at_ms, values: [value.total as Float, value.available as Float])
        }
      }
    }
  }
  Ok(points)
}

pure rolled_points(payloads: List[Str]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for payload in payloads {
      let raw = gauge_json.decode(payload)?.value
      let rollup = raw.require(Rollup)?
      fail "invalid rollup metadata" if rollup.v != 1 or rollup.bucketMs < 0 or rollup.bucketMs > 9007199254740991 or rollup.samples < 0 or rollup.coverageMs < 0
      for {key: id, value} in rollup.filesystems {
        fail "invalid filesystem id" if id.is_empty() or id.byte_len() > 255 or !id.starts_with("/") or "\0" in id
        let gauges = value.require_exact(FileGauges)?
        let total = average(gauges.total)?
        let available = average(gauges.available)?
        yield history_data.Point(id:, name: null, at_ms: rollup.bucketMs, values: [total, available])
      }
    }
  }
  Ok(points)
}

## Project raw or rolled SQLite payloads; absent devices remain gaps.
export pure project(source: history_data.Source, interval: Int) -> Result[history_frame.Group, Error] {
  fail "invalid history interval" if interval <= 0 or interval > 3600000
  let points = match source {
    history_data.Raw(rows) => raw_points(rows)?
    history_data.Rolled(payloads) => rolled_points(payloads)?
  }
  history_series.project(points, ["total", "available"], interval)
}
