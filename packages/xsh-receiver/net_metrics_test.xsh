use net_metrics

type Case = {previous: Str, current: Str, expected: Str}
type ValidationCase = {input: Str, expected: Bool}

test validation_matches_node_frame [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/net_metrics_test/validation.json".read_text()?)?.require(List[ValidationCase])?
  for item in cases {
    let raw = json.decode(item.input)?
    let values = raw.require_exact(List[net_metrics.Net])?
    let fields = raw.require(List[Record])?
    assert net_metrics.valid(values, fields) == item.expected
  }
}

test node_deltas_match_for_fixtures_and_edge_cases [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/net_metrics_test/deltas.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 6
  for item in cases {
    let before = json.decode(item.previous)?.require_exact(List[net_metrics.Net])?
    let after = json.decode(item.current)?.require_exact(List[net_metrics.Net])?
    assert net_metrics.compute(before, after)? == item.expected
  }
}

test network_values_validate_and_reject_malformed [error] {
  let value = net_metrics.Net(id: "eth0", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert net_metrics.valid([value], [{}])
  assert !net_metrics.valid([value, value], [{}, {}])
  assert !net_metrics.valid([value], [{txDrops: null}])
  assert !net_metrics.valid([value], [])
  let optional = net_metrics.Net(id: "eth0", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: "7")
  assert net_metrics.valid([optional], [{txDrops: "7"}])
  assert !net_metrics.valid([optional], [{}])
  assert net_metrics.compute(null, [value])? == "{}"
  assert net_metrics.compute([value], null)? == "{}"
  assert net_metrics.compute([], [value])? == "{}"
  let bad_counter = net_metrics.Net(id: "eth0", rxBytes: "18446744073709551616", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert !net_metrics.valid([bad_counter], [{}])
  assert net_metrics.compute([value], [bad_counter]) is Err(_)
  let bad = net_metrics.Net(id: "bad/name", rxBytes: "0", rxPackets: "1", rxDrops: "2", rxErrors: "3", txBytes: "4", txPackets: "5", txErrors: "6", txDrops: null)
  assert !net_metrics.valid([bad], [{}])
}
