use delta
use psi_metrics

type Case = {input: Str, expected: Str}

test canonical_psi_matches_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/psi_metrics_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 4
  for item in cases {
    let raw = json.decode(item.input)?
    let value = raw.require_exact(psi_metrics.Psi)?
    let fields = raw.require(Record)?
    let valid = psi_metrics.valid(value, fields)?
    assert (if valid { psi_metrics.encode(value)? } else { "invalid" }) == item.expected
  }
}

test malformed_groups_fail_closed [error] {
  let cases = ["{}", "{\"cpu\":null}", "{\"cpu\":{\"some10\":\"0.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"0\",\"full10\":\"1.00\"}}", "{\"cpu\":{\"some10\":\"1000000.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"0\"}}", "{\"cpu\":{\"some10\":\"0.00\",\"some60\":\"0.00\",\"some300\":\"0.00\",\"total\":\"18446744073709551616\"}}"]
  for text in cases {
    let raw = json.decode(text)?
    let value = raw.require_exact(psi_metrics.Psi)?
    let fields = raw.require(Record)?
    assert !psi_metrics.valid(value, fields)?
  }
}

test node_delta_omits_psi_even_for_changed_totals {
  for pair in [["1", "2"], ["2", "1"], ["18446744073709551614", "18446744073709551615"]] {
    let before = f"""{{"psi":{{"cpu":{{"some10":"0.00","some60":"0.00","some300":"0.00","total":"{pair[0]}"}}}}}}"""
    let after = f"""{{"psi":{{"cpu":{{"some10":"0.00","some60":"0.00","some300":"0.00","total":"{pair[1]}"}}}}}}"""
    assert !("\"psi\"" in delta.compute(before, after, 0, 1)?)
  }
}
