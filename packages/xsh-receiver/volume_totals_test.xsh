use volume_totals

type Step = {disk: Bool, first: Str?, second: Str?}
type Case = {steps: List[Step], expected: Str}

test volume_totals_match_node_bigint_and_omissions [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/volume_totals_test/cases.json".read_text()?)?.require(List[Case])?
  for item in cases {
    var sum = volume_totals.empty()
    for step in item.steps {
      sum = if step.disk { volume_totals.disk(sum, step.first, step.second)? } else { volume_totals.network(sum, step.first, step.second)? }
    }
    assert volume_totals.serialize(volume_totals.finish(sum)?)? == item.expected
  }
  assert volume_totals.disk(volume_totals.empty(), "-1", null) is Err(_)
  assert volume_totals.network(volume_totals.empty(), "01", null) is Err(_)
}
