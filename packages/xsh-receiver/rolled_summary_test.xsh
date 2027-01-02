use rolled_summary

type Case = {payload: Str, expected: rolled_summary.Point}

test minute_and_hour_points_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/rolled_summary_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() >= 10
  for scenario in cases {
    let result = rolled_summary.point(scenario.payload)
    if result is Err(_) { test.fail(f"payload: {scenario.payload}") }
    let actual = result?
    if actual != scenario.expected { test.fail(f"payload: {scenario.payload}; actual: {json.encode(actual)?}; expected: {json.encode(scenario.expected)?}") }
  }
}

test malformed_summary_fields_fail_closed {
  let prefix = """{"v":1,"bucketMs":60000,"samples":1,"coverageMs":1000,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}"""
  for field in [""","cpu":null""", ""","cpu":{"user":"bad","system":"0","idle":"0","total":"1"}""", ""","swap":{"swapIn":"1","swapOut":"2","coveredMs":-1}""", ""","gpu":{"active":"01","total":"1"}""", ""","power":{"cpuNj":"1","cpuCoveredMs":-1}"""] {
    assert rolled_summary.point(prefix + field + "}") is Err(_)
  }
  assert rolled_summary.point("not json") is Err(_)
  let base = rolled_summary.point(prefix + "}")?
  let with_string = rolled_summary.point(prefix + r""", "ignored": "escaped \" 18446744073709551615"}""")?
  assert base == with_string
}
