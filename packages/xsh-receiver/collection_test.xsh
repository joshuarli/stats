use collection

type Case = {raw: Str, accepted: Bool, interval: Int?}

test collection_profiles_match_node_validation [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/collection_test/collection.json".read_text()?)?.require(List[Case])?
  for item in cases {
    let decoded = collection.interval(item.raw)
    let accepted = decoded is Ok(_)
    assert accepted == item.accepted
    if item.accepted { assert decoded? == item.interval }
  }
  assert collection.interval(null)? == null
}

test partial_threshold_matches_node_rollup [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/collection_test/partial.json".read_text()?)?.require(List[PartialCase])?
  for item in cases { assert collection.partial(item.coverage, item.span, item.interval) == item.partial }
}

type PartialCase = {interval: Int?, span: Int, coverage: Int, partial: Bool}
