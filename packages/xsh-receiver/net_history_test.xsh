use history_data
use history_frame
use net_history

type Column = {name: Str, values: List[Str?]}
type Series = {id: Str, name: Str?, columns: List[Column]}
type Group = {step_ms: Int, series: List[Series]}
type Case = {raw: List[history_data.Row]?, rolled: List[Str]?, interval: Int, expected: Group, dense: Bool}
type PayloadRow = {payload: Str}
type Persisted = {raw_expected: Group, rolled_expected: Group}

pure signature(group: history_frame.Group) -> Result[Group, Error] {
  let series: List[Series] = collect {
    for item in group.series {
      let columns: List[Column] = collect {
        for col in item.columns {
          let values: List[Str?] = collect {
            for value in col.values { yield if value == null { null } else { bytes.pack_float(value, "binary64", "little")?.hex() } }
          }
          yield Column(name: col.name, values:)
        }
      }
      yield Series(id: item.id, name: item.name, columns:)
    }
  }
  Ok(Group(step_ms: group.step_ms, series:))
}

pure net_text(id: Str, value: Int, tx: Bool) -> Str {
  let text = f"{value}"
  if tx {
    f"""{{"id":"{id}","rxBytes":"{text}","txBytes":"{text}","rxPackets":"{text}","txPackets":"{text}","rxDrops":"{text}","txDrops":"{text}","rxErrors":"{text}","txErrors":"{text}"}}"""
  } else {
    f"""{{"id":"{id}","rxBytes":"{text}","rxPackets":"{text}","rxDrops":"{text}","rxErrors":"{text}","txBytes":"{text}","txPackets":"{text}","txErrors":"{text}"}}"""
  }
}

proc dense_rows() -> Result[List[history_data.Row], Error] {
  Ok(collect {
    for index in range(902) {
      let at = 15000 + index * 15000
      let payload = f"""{{"seq":"{index}","atMs":"{at}","monoMs":"{index * 15000}"}}"""
      let eth0 = net_text("eth0", index, index % 2 == 0)
      let nets = if index % 3 == 0 { f"""{{"eth0":{eth0},"eth1":{net_text("eth1", index, true)}}}""" } else { f"""{{"eth0":{eth0}}}""" }
      let delta = f"""{{"intervalMs":15000,"disks":{{}},"nets":{nets}}}"""
      yield history_data.Row(at_ms: at, payload:, delta:)
    }
  })
}

test raw_and_rolled_network_columns_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/net_history_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() == 7
  for item in cases {
    let source: history_data.Source = if item.dense {
      .Raw(dense_rows()?)
    } else if let raw = item.raw {
      .Raw(raw)
    } else {
      .Rolled(item.rolled ?? [])
    }
    let result = net_history.project(source, item.interval)?
    let actual = signature(result)?
    if actual != item.expected { test.fail(f"actual {json.encode(actual)?}; expected {json.encode(item.expected)?}") }
  }
}

test persisted_node_rows_match_the_network_projection [fs, error] {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "stats.sqlite"
    p"packages/xsh-receiver/fixtures/node/linux-ingested.sqlite".copy(to: database)?
    let expected = json.decode(p"packages/xsh-receiver/fixtures/node/net_history_test/persisted.json".read_text()?)?.require(Persisted)?
    with db = sqlite.open(database, mode: .ReadOnly)? {
      let host = "h_0123456789abcdef0123456789abcdef"
      let rows = sqlite.rows(db, "SELECT at_ms, delta, payload FROM samples WHERE host_id = ? ORDER BY at_ms, mono_ms", [host])?.require(List[history_data.Row])?
      let payload_rows = sqlite.rows(db, "SELECT payload FROM rollups WHERE host_id = ? AND resolution = '1m' ORDER BY bucket_ms", [host])?.require(List[PayloadRow])?
      let payloads = [item.payload for item in payload_rows]
      assert signature(net_history.project(.Raw(rows), 15000)?)? == expected.raw_expected
      assert signature(net_history.project(.Rolled(payloads), 60000)?)? == expected.rolled_expected
    }
  }
}

test malformed_network_values_fail_closed {
  let payload = r"""{"atMs":"15000"}"""
  for delta in [
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"eth0","rxBytes":"-1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0"}}}""",
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"wrong","rxBytes":"1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0"}}}""",
    r"""{"intervalMs":1,"nets":{"eth0":{"id":"eth0","rxBytes":"1","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"0","txPackets":"0","txErrors":"0","txDrops":null}}}""",
    r"""{"intervalMs":1,"nets":null}""",
    "not json"
  ] {
    let row = history_data.Row(at_ms: 15000, delta:, payload:)
    assert net_history.project(.Raw([row]), 15000) is Err(_)
  }
  for row in [
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"rxBytes":"01"}}}""",
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"txDrops":null}}}""",
    r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"future":"1"}}}""",
    r"""{"bucketMs":60000,"coverageMs":-1,"nets":{}}"""
  ] { assert net_history.project(.Rolled([row]), 60000) is Err(_) }
  assert net_history.project(.Raw([]), 0) is Err(_)
  let row = r"""{"bucketMs":60000,"coverageMs":1,"nets":{"eth0":{"rxBytes":"1"}}}"""
  assert net_history.project(.Rolled([row for _ in range(901)]), 9007199254740991) is Err(_)
}
