use disk_history
use history_data
use history_frame

type Case = {rows: List[history_data.Row], payloads: List[Str], rolled: Bool, interval: Int, expected: history_frame.Group, dense: Bool}

proc dense_rows() -> Result[List[history_data.Row], Error] {
  Ok(collect {
    for index in range(902) {
      let seq = index + 1
      let at = seq * 10000
      let name = if index == 901 { "final" } else { "sda" }
      let disk = f"""{{"id":"8:0","name":"{name}","reads":"{index}","readSectors":"2","writes":"3","writeSectors":"4"}}"""
      let payload = f"""{{"seq":"{seq}","atMs":"{at}","monoMs":"{at}","disks":[{disk}]}}"""
      let delta = f"""{{"intervalMs":1000,"disks":{{"8:0":{disk}}},"nets":{{}}}}"""
      yield history_data.Row(at_ms: at, payload:, delta:)
    }
  })
}

test disk_series_match_node_points_and_columns [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/disk_history_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() == 5
  for scenario in cases {
    let rows = if scenario.dense { dense_rows()? } else { scenario.rows }
    let input: history_data.Source = if scenario.rolled { .Rolled(scenario.payloads) } else { .Raw(rows) }
    let actual = disk_history.project(input, scenario.interval)?
    if actual != scenario.expected { test.fail(f"Node: {json.encode(scenario.expected)?}; XSH: {json.encode(actual)?}") }
  }
}

test malformed_disk_inputs_fail_closed {
  let valid = history_data.Row(at_ms: 1, payload: """{"atMs":"1"}""", delta: """{"intervalMs":1,"disks":{}}""")
  assert disk_history.project(.Raw([valid]), 0) is Err(_)
  for delta in [
    """{"intervalMs":-1,"disks":{}}""",
    """{"intervalMs":1,"disks":{"8:0":null}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:1","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"01","readSectors":"1","writes":"1","writeSectors":"1"}}}""",
    """{"intervalMs":1,"disks":{"8:0":{"id":"8:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1","ioMs":null}}}"""
  ] { assert disk_history.project(.Raw([{...valid, delta}]), 15000) is Err(_) }
  let base = """{"v":1,"bucketMs":0,"coverageMs":1000,"disks":{"8:0":{"reads":"bad"}}}"""
  assert disk_history.project(.Rolled([base]), 15000) is Err(_)
  assert disk_history.project(.Raw([{...valid, payload: """{"atMs":"2"}"""}]), 15000) is Err(_)
}
