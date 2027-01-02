use gauge_json
use hour
use rolled_summary

type Scenario = {rows: List[Str], expected: Str, point: Str}

test fast_path_preserves_exact_json_and_types {
  let input = r"""{"v":9223372036854775807,"negative":-9223372036854775808,"decimal":2.0,"quoted":"18446744073709551615","gauges":{"uptimeMs":{"sum":9223372036854775807,"count":1}}}"""
  let decoded = gauge_json.decode(input)?
  assert decoded.text == input
  let fields = decoded.value.require(Record)?
  assert fields.get("v")?.require(Int)? == 9223372036854775807
  assert fields.get("negative")?.require(Int)? == -9223372036854775807 - 1
  assert fields.get("decimal")?.require(Float)? == 2.0
  assert fields.get("quoted")?.require(Str)? == "18446744073709551615"
}

test recovery_changes_only_wide_gauge_sums {
  let input = r"""{"ordinary":9223372036854775807,"negative":-9223372036854775808,"label":"\"sum\":18446744073709551615","cpu":{"total":"18446744073709551615"},"gauges":{"a":{"sum":18446744073709552000,"count":1},"b":{"sum":9223372036854775807,"count":1},"c":{"sum":-9223372036854775809,"count":1}},"psi":{"cpu":{"some10":{"\u0073um":18446744073709552000,"count":1}}}}"""
  let decoded = gauge_json.decode(input)?
  let fields = decoded.value.require(Record)?
  assert fields.get("ordinary")?.require(Int)? == 9223372036854775807
  assert fields.get("negative")?.require(Int)? == -9223372036854775807 - 1
  assert fields.get("label")?.require(Str)? == "\"sum\":18446744073709551615"
  assert fields.get("cpu")?.require(Record)?.get("total")?.require(Str)? == "18446744073709551615"
  let gauges = fields.get("gauges")?.require(Record)?
  assert gauges.get("a")?.require(Record)?.get("sum")?.require(Float)? == 18446744073709552000.0
  assert gauges.get("b")?.require(Record)?.get("sum")?.require(Int)? == 9223372036854775807
  assert gauges.get("c")?.require(Record)?.get("sum")?.require(Float)? == -9223372036854775808.0
  let psi = fields.get("psi")?.require(Record)?.get("cpu")?.require(Record)?.get("some10")?.require(Record)?
  assert psi.get("sum")?.require(Float)? == 18446744073709552000.0
}

test rejects_non_gauges_and_malformed_json {
  for input in [
    r"""{"ordinary":9223372036854775808,"gauges":{"a":{"sum":18446744073709552000,"count":1}}}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":9223372036854775808}}}""",
    r"""{"other":{"sum":18446744073709552000}}""",
    r"""{"gauges":{"a":{"sum":018446744073709552000,"count":1}}}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":1}},"bad":"\q"}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":1}},"bad":"unterminated}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":1}},"bad":1e9999}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":1}},"bad":}""",
    r"""{"gauges":{"a":{"sum":18446744073709552000,"count":1}},"x":1,"x":2}"""
  ] { assert gauge_json.decode(input) is Err(_) }
}

test minute_hour_and_summary_match_node [fs, error] {
  let scenario = json.decode(p"packages/xsh-receiver/fixtures/node/gauge_json_test/scenario.json".read_text()?)?.require(Scenario)?
  let result = hour.combine(scenario.rows, 0, null)?
  assert result != null
  if result.payload != scenario.expected { test.fail(f"Node: {scenario.expected}; XSH: {result.payload}") }
  let point = rolled_summary.point(result.payload)?
  assert point.uptimeMs == scenario.point as Float
}
