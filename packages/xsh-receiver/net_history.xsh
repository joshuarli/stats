##! Network history projection for raw samples and persisted rollups.
use counters
use gauge_json
use history_data
use history_frame
use history_series
use net_metrics

type RawDelta = {intervalMs: Int?, nets: Map[Any]?}
type Rollup = {bucketMs: Int, coverageMs: Int, nets: Map[Any]}
type RolledNet = {rxBytes: Str?, txBytes: Str?, rxPackets: Str?, txPackets: Str?, rxDrops: Str?, txDrops: Str?, rxErrors: Str?, txErrors: Str?, coveredMs: Str?}

pure raw_time(payload: Str) -> Result[Int, Error] {
  let sample = json.decode(payload)?.require(Record)?
  let text = sample.get("atMs")?.require(Str)?
  fail "invalid network timestamp" unless counters.valid_decimal(text) and (text.byte_len() < 16 or (text.byte_len() == 16 and text <= "9007199254740991"))
  Ok(text as Int)
}

pure raw_points(rows: List[history_data.Row]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for row in rows {
      let raw = json.decode(row.delta)?
      let fields = raw.require(Record)?
      let delta = raw.require(RawDelta)?
      fail "invalid network interval" if "intervalMs" in fields and delta.intervalMs == null
      fail "invalid network delta" if "nets" in fields and delta.nets == null
      let duration = delta.intervalMs ?? 0
      let nets = delta.nets ?? {}
      let at = raw_time(row.payload)?
      for {key, value} in nets {
        let net = value.require_exact(net_metrics.Net)?
        let net_fields = value.require(Record)?
        fail "invalid network delta" unless key == net.id and net_metrics.valid([net], [net_fields])
        continue when duration <= 0
        let covered = duration.float()
        let tx_drops = if net.txDrops == null { null } else { history_data.rate(net.txDrops, covered)? }
        yield history_data.Point(id: net.id, name: null, at_ms: at, values: [history_data.rate(net.rxBytes, covered)?, history_data.rate(net.txBytes, covered)?, history_data.rate(net.rxPackets, covered)?, history_data.rate(net.txPackets, covered)?, history_data.rate(net.rxDrops, covered)?, tx_drops, history_data.rate(net.rxErrors, covered)?, history_data.rate(net.txErrors, covered)?])
      }
    }
  }
  Ok(points)
}

pure rolled_points(rows: List[Str]) -> Result[List[history_data.Point], Error] {
  let points: List[history_data.Point] = collect {
    for row in rows {
      let payload = gauge_json.decode(row)?.value.require(Rollup)?
      fail "invalid network rollup" if payload.bucketMs < 0 or payload.bucketMs > 9007199254740991 or payload.coverageMs < 0 or payload.coverageMs > 9007199254740991
      for {key: id, value} in payload.nets {
        fail "invalid network id" unless net_metrics.valid_id(id)
        let fields = value.require(Record)?
        let net = value.require_exact(RolledNet)?
        for field in fields.keys() { fail "invalid network rollup counter" if fields.get(field)? == null }
        let coverage = if net.coveredMs == null { payload.coverageMs.float() } else { history_data.counter(net.coveredMs)? }
        let tx_drops = if net.txDrops == null { null } else { history_data.rate(net.txDrops, coverage)? }
        yield history_data.Point(id:, name: null, at_ms: payload.bucketMs, values: [history_data.rate(net.rxBytes, coverage)?, history_data.rate(net.txBytes, coverage)?, history_data.rate(net.rxPackets, coverage)?, history_data.rate(net.txPackets, coverage)?, history_data.rate(net.rxDrops, coverage)?, tx_drops, history_data.rate(net.rxErrors, coverage)?, history_data.rate(net.txErrors, coverage)?])
      }
    }
  }
  Ok(points)
}

## Project network counters into the ordered history frame columns.
export pure project(source: history_data.Source, interval: Int) -> Result[history_frame.Group, Error] {
  let points = match source {
    history_data.Raw(rows) => raw_points(rows)?
    history_data.Rolled(rows) => rolled_points(rows)?
  }
  let fields = ["rxBytesPerSec", "txBytesPerSec", "rxPacketsPerSec", "txPacketsPerSec", "rxDropsPerSec", "txDropsPerSec", "rxErrorsPerSec", "txErrorsPerSec"]
  history_series.project(points, fields, interval)
}
