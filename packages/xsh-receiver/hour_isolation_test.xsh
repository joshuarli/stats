use hour
use jobs
use schema

const NOW = 1793510460000
const HOST_A = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const HOST_B = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const HOUR = 1793509200000

const MINUTE_A = r"""{"v":1,"bucketMs":0,"samples":9007199254740991,"coverageMs":9007199254740991,"partial":true,"swap":{"swapIn":"1","swapOut":"2","coveredMs":9007199254740991},"power":{"cpuNj":"3","cpuCoveredMs":9007199254740991,"gpuNj":"4","gpuCoveredMs":9007199254740991,"batteryMwSum":"5","batteryReadings":"1","systemMwSum":"6","systemReadings":"1"},"gauges":{"load.one":{"sum":1.5,"count":9007199254740991}},"psi":{},"disks":{},"nets":{},"filesystems":{},"services":{"web":{"cpu":{"usec":"7","coveredMs":9007199254740991},"io":{"readBytes":"8","writeBytes":"9","coveredMs":9007199254740991},"memoryCurrent":{"sum":10,"count":9007199254740991}}}}"""
const MINUTE_B = r"""{"v":1,"bucketMs":60000,"samples":19000,"coverageMs":19000,"partial":true,"swap":{"swapIn":"1","swapOut":"2","coveredMs":19000},"power":{"cpuNj":"3","cpuCoveredMs":19000,"gpuNj":"4","gpuCoveredMs":19000,"batteryMwSum":"5","batteryReadings":"1","systemMwSum":"6","systemReadings":"1"},"gauges":{"load.one":{"sum":1.5,"count":19000}},"psi":{},"disks":{},"nets":{},"filesystems":{},"services":{"web":{"cpu":{"usec":"7","coveredMs":19000},"io":{"readBytes":"8","writeBytes":"9","coveredMs":19000},"memoryCurrent":{"sum":10,"count":19000}}}}"""
const COMBINED = r"""{"v":1,"bucketMs":3600000,"samples":9007199254759992,"coverageMs":9007199254759992,"partial":false,"swap":{"swapIn":"2","swapOut":"4","coveredMs":9007199254759992},"power":{"cpuNj":"6","cpuCoveredMs":9007199254759992,"batteryMwSum":"10","batteryReadings":"2","gpuNj":"8","gpuCoveredMs":9007199254759992,"systemMwSum":"12","systemReadings":"2"},"gauges":{"load.one":{"sum":3,"count":9007199254759992}},"psi":{},"disks":{},"nets":{},"filesystems":{},"services":{"web":{"cpu":{"usec":"14","coveredMs":9007199254759992},"io":{"readBytes":"16","writeBytes":"18","coveredMs":9007199254759992},"memoryCurrent":{"sum":20,"count":9007199254759992}}}}"""

test huge_rollup_counts_match_node_rounding {
  let combined = hour.combine([MINUTE_A, MINUTE_B], 3600000, null)
  match combined {
    Ok(value) => {
      if let present = value {
        if present.payload != COMBINED { test.fail(f"Node: {COMBINED}; XSH: {present.payload}") }
      } else { test.fail("expected combined rollup") }
    }
    Err(problem) => { test.fail("combine rejected Node-accepted counts: " + problem.message) }
  }
}

test one_failed_host_hour_does_not_undo_retention_or_other_hosts {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let _ = db.execute("INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, 'a', 'hash', 1), (?, 'b', 'hash', 1)", [HOST_A, HOST_B])?
    let minute_payload = f"""{{"v":1,"bucketMs":{HOUR},"samples":1,"coverageMs":60000,"partial":true,"gauges":{{}},"psi":{{}},"disks":{{}},"nets":{{}},"filesystems":{{}}}}"""
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 60000, 1, ?)", [HOST_A, HOUR, minute_payload])?
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, ?), (?, ?)", [HOST_A, HOUR, HOST_B, HOUR + 1])?
    let old = NOW - 172800001
    let _ = db.execute("INSERT INTO samples (host_id, boot_id, seq, at_ms, received_at_ms, mono_ms, elapsed_ms, delta, payload) VALUES (?, 'b', 'old', ?, ?, 0, 0, '{}', '{}')", [HOST_A, old, old])?
    let result = jobs.alarm(db, NOW)
    assert result is Err(_)
    let hourly = sqlite.rows(db, "SELECT host_id, coverage_ms FROM rollups WHERE resolution = '1h'")?.require(List[Map[Any]])?
    assert hourly.len() == 1 and hourly[0].get("host_id")?.require(Str)? == HOST_A and hourly[0].get("coverage_ms")?.require(Int)? == 60000
    let pending = sqlite.rows(db, "SELECT host_id FROM rollup_pending_hours")?.require(List[Map[Any]])?
    assert pending.len() == 1 and pending[0].get("host_id")?.require(Str)? == HOST_B
    let samples = sqlite.rows(db, "SELECT count(*) AS n FROM samples")?.require(List[Map[Any]])?
    assert samples[0].get("n")?.require(Int)? == 0
  }
}
