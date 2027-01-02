use hour

type Case = {rows: List[Str], bucket: Int, interval: Int?, expected: Str?}

test hourly_rollups_match_node_for_supported_minutes [fs, error] {
  let scenarios = json.decode(p"packages/xsh-receiver/fixtures/node/hour_test/cases.json".read_text()?)?.require(List[Case])?
  for scenario in scenarios {
    let combined = hour.combine(scenario.rows, scenario.bucket, scenario.interval)?
    let actual = if let value = combined { value.payload } else { null }
    if actual != scenario.expected { test.fail(f"Node: {scenario.expected ?? "null"}; XSH: {actual ?? "null"}") }
  }
}

test malformed_minutes_fail_closed {
  let good = r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}"""
  let invalid = [
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"future":1}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{"future":{"sum":1,"count":1}},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":null,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":{"user":"1","system":"1","idle":"1","total":"1","iowait":null},"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"cpu":{"user":"1","system":"1","idle":"1","total":"1","future":"1"},"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":-1,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{"8:0":{"reads":"-1"}},"nets":{},"filesystems":{}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"services":{"x":{"future":1}}}""",
    r"""{"v":1,"bucketMs":0,"samples":1,"coverageMs":0,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{},"block":{"buckets":["1"],"count":"1","totalUs":"1","minUs":"1","maxUs":"1"}}"""
  ]
  for row in invalid {
    if let Ok(_) = hour.combine([good, row], 0, null) { test.fail("accepted malformed minute: " + row) }
  }
  if let Ok(_) = hour.combine([good], 0, 0) { test.fail("accepted zero cadence") }
}
