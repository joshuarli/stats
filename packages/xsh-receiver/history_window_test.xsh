use history_window

type Case = {range: Str?, from: Str?, to: Str?, now: Int, expected: history_window.Window?}

test selection_matches_node_history_query_and_shape [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/history_window_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 600
  for item in cases {
    let actual = history_window.select(item.range, item.from, item.to, item.now)
    if actual != item.expected { test.fail(f"range={item.range ?? "null"} from={item.from ?? "null"} to={item.to ?? "null"} now={item.now}: got {json.encode(actual)?}, Node {json.encode(item.expected)?}") }
  }
}

test unsafe_clock_is_rejected {
  assert history_window.select(null, null, null, 9007199254740991 + 1) == null
  assert history_window.select("1h", null, null, -9007199254740991 - 1) == null
}
