use block_history
use history_data
use history_frame

type Case = {rows: List[history_data.Row], payloads: List[Str], rolled: Bool, interval: Int, expected: history_frame.Group, dense: Bool}

proc dense_rows() -> Result[List[history_data.Row], Error] {
  let small_block = """{"count":"16","buckets":["1","1","1","1","1","1","1","1","1","1","1","1","1","1","1","1"],"totalUs":"32000000","minUs":"1","maxUs":"5000000"}"""
  Ok(collect {
    for index in range(1801) {
      let seq = index + 1
      let at = seq * 15000
      let payload = if index % 3 == 1 {
        f"""{{"seq":"{seq}","atMs":"{at}","monoMs":"{at}"}}"""
      } else {
        f"""{{"seq":"{seq}","atMs":"{at}","monoMs":"{at}","block":{small_block}}}"""
      }
      yield history_data.Row(at_ms: at, payload:, delta: """{"intervalMs":15000,"disks":{},"nets":{}}""")
    }
  })
}

test block_series_match_node_points_and_columns [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/block_history_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() == 5
  for scenario in cases {
    let rows = if scenario.dense { dense_rows()? } else { scenario.rows }
    let input: history_data.Source = if scenario.rolled { .Rolled(scenario.payloads) } else { .Raw(rows) }
    let actual = block_history.project(input, scenario.interval)?
    if actual != scenario.expected { test.fail(f"Node: {json.encode(scenario.expected)?}; XSH: {json.encode(actual)?}") }
  }
}

test malformed_block_inputs_fail_closed {
  let row = history_data.Row(at_ms: 1, payload: """{"atMs":"1"}""", delta: "{}")
  assert block_history.project(.Raw([row]), 0) is Err(_)
  assert block_history.project(.Raw([{...row, payload: """{"atMs":"2"}"""}]), 15000) is Err(_)
  assert block_history.project(.Raw([{...row, delta: "{"}]), 15000) is Err(_)
  for value in [
    "null",
    "{}",
    """{"buckets":[],"count":"0","totalUs":"0","minUs":"0","maxUs":"0"}""",
    """{"buckets":["0","0","0","0","0","0","0","0","0","0","0","0","0","0","0","0"],"count":"0","totalUs":"1","minUs":"0","maxUs":"0"}""",
    """{"buckets":["18446744073709551616","0","0","0","0","0","0","0","0","0","0","0","0","0","0","0"],"count":"18446744073709551616","totalUs":"1","minUs":"0","maxUs":"1"}"""
  ] {
    let payload = f"""{{"atMs":"1","block":{value}}}"""
    assert block_history.project(.Raw([{...row, payload}]), 15000) is Err(_)
  }
  for payload in ["{}", """{"v":1,"bucketMs":1,"block":null}""", """{"v":2,"bucketMs":1}""", """{"v":1,"bucketMs":-1}"""] {
    assert block_history.project(.Rolled([payload]), 15000) is Err(_)
  }
}
