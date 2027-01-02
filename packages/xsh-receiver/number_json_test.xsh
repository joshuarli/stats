use linux_rollup

type Case = {value: Str, expected: Str}

test number_json_matches_node_corpus {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/number-json-values.json".read_text()?)?.require(List[Case])?
  assert cases.len() >= 2000
  let required = ["0", "-0", "0.000001", "9.99e-7", "1e+21", "123456789012345680000", "5e-324", "1.7976931348623157e+308"]
  for value in required {
    assert cases |> any { .value == value }
  }
  for item in cases {
    let value = item.value.parse_float()?
    let actual = linux_rollup.number_json(value)
    if actual != item.expected { test.fail(f"{item.value} formatted as {actual}, expected {item.expected}") }
  }
}
