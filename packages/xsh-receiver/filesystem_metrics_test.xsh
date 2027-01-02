use filesystem_metrics

type Case = {input: Str, expected: Bool}
type Gauge = {id: Str, total: Str, available: Str, count: Int}
type RollupCase = {samples: List[Str?], expected: List[Gauge]}
type CanonicalCase = {values: Str, expected: Str}

test wire_validation_matches_node [fs, error] {
  let text = p"packages/xsh-receiver/fixtures/node/filesystem_metrics_test/valid.json".read_text()?
  let cases = json.decode(text)?.require(List[Case])?
  for item in cases {
    assert filesystem_metrics.decode(item.input) is Ok(_) == item.expected
  }
}

test gauges_match_node [fs, error] {
  let text = p"packages/xsh-receiver/fixtures/node/filesystem_metrics_test/rollups.json".read_text()?
  let cases = json.decode(text)?.require(List[RollupCase])?
  assert cases.len() > 10
  for item in cases {
    let samples: List[List[filesystem_metrics.Filesystem]?] = collect {
      for sample in item.samples {
        if sample == null { yield null } else { yield filesystem_metrics.decode(sample)? }
      }
    }
    let actual = filesystem_metrics.gauges(samples)?
    assert actual.len() == item.expected.len()
    for i in range(actual.len()) {
      assert actual[i].id == item.expected[i].id
      assert actual[i].total == item.expected[i].total as Float
      assert actual[i].available == item.expected[i].available as Float
      assert actual[i].count == item.expected[i].count
    }
  }
}

test canonical_sample_matches_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/filesystem_metrics_test/canonical.json".read_text()?)?.require(List[CanonicalCase])?
  assert cases.len() > 10
  for item in cases { assert filesystem_metrics.canonical(filesystem_metrics.decode(item.values)?)? == item.expected }
}

test reject_malformed_and_excess_samples [error] {
  let valid = filesystem_metrics.Filesystem(id: "/", type: .Ext4, total: "18446744073709551615", available: "0")
  assert filesystem_metrics.decode(filesystem_metrics.canonical([valid])?) is Ok(_)
  assert filesystem_metrics.gauges([null, [valid], null])?.len() == 1
  assert filesystem_metrics.gauges([[valid, valid]]) is Err(_)
  let bad = filesystem_metrics.Filesystem(id: "/", type: .Ext4, total: "18446744073709551616", available: "0")
  assert filesystem_metrics.canonical([bad]) is Err(_)
  assert filesystem_metrics.gauges([[bad]]) is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1"}]""") is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1","available":null}]""") is Err(_)
  assert filesystem_metrics.decode("""[{"id":"/","type":"ext4","total":"1","available":"0","unknown":1}]""") is Err(_)
  let many = [filesystem_metrics.Filesystem(id: f"/{i}", type: .Xfs, total: "0", available: "0") for i in range(17)]
  assert filesystem_metrics.canonical(many[..16]) is Ok(_)
  assert filesystem_metrics.canonical(many) is Err(_)
}
