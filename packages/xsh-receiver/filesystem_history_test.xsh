use delta
use filesystem_history
use history_data
use history_frame

type ExpectedColumn = {name: Str, values: List[Str]}
type ExpectedSeries = {id: Str, columns: List[ExpectedColumn]}
type Expected = {step_ms: Int, series: List[ExpectedSeries]}
type Fixture = {raw: List[history_data.Row], rolled: List[Str], raw_expected: Expected, rolled_expected: Expected}

proc node_fixture(count: Int) -> Result[Fixture, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/filesystem_history_test/count{count}.json".read_text()?)?.require(Fixture)?
}

proc generated_rows(count: Int) -> Result[List[history_data.Row], Error] {
  let samples: List[Str] = collect {
    for i in range(count) {
      let filesystems = if i % 7 == 3 {
        ""
      } else {
        let total = if i % 3 != 0 { "18446744073709551615" } else { "9007199254740993" }
        let data = f"""{{"id":"/data","type":"ext4","total":"{total}","available":"{i * 13}"}}"""
        let boot = if i % 4 == 0 { f""",{{"id":"/boot","type":"xfs","total":"1001","available":"{700 - i % 50}"}}""" } else { "" }
        f""","filesystems":[{data}{boot}]"""
      }
      yield f"""{{"seq":"{i + 1}","atMs":"{1000 + i * 15000}","monoMs":"{i * 15000}","uptimeMs":"{i * 15000}"{filesystems}}}"""
    }
  }
  Ok(collect {
    for i in range(count) {
      let at = 1000 + i * 15000
      let payload = samples[i]
      let interval = if i % 11 == 0 { 0 } else { 15000 }
      let previous = if i == 0 { "{}" } else { samples[i - 1] }
      let difference = delta.compute(previous, payload, 0, interval)?
      yield history_data.Row(at_ms: at, payload:, delta: difference)
    }
  })
}

pure matches(actual: history_frame.Group, expected: Expected) -> Bool {
  return false unless actual.step_ms == expected.step_ms and actual.series.len() == expected.series.len()
  for i in range(actual.series.len()) {
    let left = actual.series[i]
    let right = expected.series[i]
    return false unless left.id == right.id and left.name == null and left.columns.len() == right.columns.len()
    for j in range(left.columns.len()) {
      let col = left.columns[j]
      let want = right.columns[j]
      return false unless col.name == want.name and !col.is_byte and col.values.len() == want.values.len()
      for k in range(col.values.len()) {
        return false unless col.values[k] == want.values[k] as Float
      }
    }
  }
  true
}

test raw_and_rolled_match_node_with_sparse_devices_and_wide_gauges [fs, error] {
  let fixture = node_fixture(32)?
  assert matches(filesystem_history.project(.Raw(fixture.raw), 15000)?, fixture.raw_expected)
  let rolled = filesystem_history.project(.Rolled(fixture.rolled), 60000)?
  assert matches(rolled, fixture.rolled_expected)
  let zero = rolled.series[2]
  assert zero.id == "/zero" and zero.columns[1].values.len() == 1 and zero.columns[1].values[0] == 5.0
  assert zero.columns[2].values.len() == 1 and zero.columns[2].values[0] == 0.333
  assert filesystem_history.project(.Raw([]), 15000)? == history_frame.Group(15000, [])
  assert filesystem_history.project(.Rolled([]), 60000)? == history_frame.Group(60000, [])
}

test longest_filesystem_controls_sampling [fs, error] {
  let expected = json.decode(p"packages/xsh-receiver/fixtures/node/filesystem_history_test/count1060.json".read_text()?)?.require(Expected)?
  assert expected.step_ms == 30000
  assert matches(filesystem_history.project(.Raw(generated_rows(1060)?), 15000)?, expected)
}

test reject_malformed_filesystem_payloads_and_metadata {
  let row = history_data.Row(at_ms: 1, delta: "{\"intervalMs\":0}", payload: "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":null}")
  assert filesystem_history.project(.Raw([row]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, payload: "{}"}]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, delta: "{"}]), 15000) is Err(_)
  let wrong = "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"18446744073709551616\",\"available\":\"1\"}]}"
  assert filesystem_history.project(.Raw([{...row, payload: wrong}]), 15000) is Err(_)
  let valid = "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"1\",\"available\":\"0\"}]}"
  let valid_group = filesystem_history.project(.Raw([{...row, payload: valid}]), 15000)?
  assert valid_group.series.len() == 1
  assert filesystem_history.project(.Raw([{...row, at_ms: 2, payload: valid}]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, payload: valid.replace("ext4", with: "unknown")}]), 15000) is Err(_)
  let invalid_rollup = "{\"v\":1,\"bucketMs\":1,\"samples\":1,\"coverageMs\":0,\"partial\":true,\"filesystems\":{\"/\":{\"total\":{\"sum\":1,\"count\":-1},\"available\":{\"sum\":1,\"count\":1}}}}"
  assert filesystem_history.project(.Rolled([invalid_rollup]), 60000) is Err(_)
  assert filesystem_history.project(.Rolled([invalid_rollup.replace("-1", with: "null")]), 60000) is Err(_)
  assert filesystem_history.project(.Rolled(["{\"v\":1}"]), 60000) is Err(_)
  assert filesystem_history.project(.Raw([]), 0) is Err(_)
}
