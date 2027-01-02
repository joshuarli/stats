##! Project stored block histograms into a single host history series.
use block_metrics
use gauge_json
use history_data
use history_frame
use history_series

type Sample = {atMs: Str, block: block_metrics.Block?}
type Rollup = {v: Int, bucketMs: Int, block: block_metrics.Block?}
const FIELDS = ["count", "totalUs", "minUs", "maxUs", "p50Us", "p95Us", "p99Us"]

pure convert(point: block_metrics.Point) -> history_data.Point {
  history_data.Point(id: "block", name: null, at_ms: point.atMs, values: [point.count, point.totalUs, point.minUs, point.maxUs, point.p50Us, point.p95Us, point.p99Us])
}

pure raw_points(rows: List[history_data.Row]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for row in rows {
      let raw = json.decode(row.payload)?
      let fields = raw.require(Record)?
      let sample = raw.require(Sample)?
      fail "invalid sample timestamp" if row.at_ms < 0 or row.at_ms > 9007199254740991 or sample.atMs != f"{row.at_ms}"
      fail "null block histogram" if "block" in fields and fields.get("block")? == null
      if sample.block != null { let _ = fields.get("block")?.require_exact(block_metrics.Block)? }
      let _ = json.decode(row.delta)?.require(Record)?
      if let point = block_metrics.point(row.at_ms, sample.block)? { yield convert(point) }
    }
  }
  Ok(points)
}

pure rolled_points(payloads: List[Str]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for payload in payloads {
      let raw = gauge_json.decode(payload)?.value
      let fields = raw.require(Record)?
      let rollup = raw.require(Rollup)?
      fail "invalid block rollup" if rollup.v != 1 or rollup.bucketMs < 0 or rollup.bucketMs > 9007199254740991
      fail "null block histogram" if "block" in fields and fields.get("block")? == null
      if rollup.block != null { let _ = fields.get("block")?.require_exact(block_metrics.Block)? }
      if let point = block_metrics.rollup_point(rollup.bucketMs, rollup.block)? { yield convert(point) }
    }
  }
  Ok(points)
}

## Convert raw or persisted block histories to the single sampled block series.
export pure project(source: history_data.Source, interval: Int) -> Result[history_frame.Group, Error] {
  let points = match source {
    history_data.Raw(rows) => raw_points(rows)?
    history_data.Rolled(payloads) => rolled_points(payloads)?
  }
  let result = history_series.project(points, FIELDS, interval)?
  if points.is_empty() {
    Ok(history_frame.Group(result.step_ms, [history_frame.Series(id: "block", name: null, columns: [])]))
  } else { Ok(result) }
}
