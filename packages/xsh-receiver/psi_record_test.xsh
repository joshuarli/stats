use psi_record

type Oracle = {groups: List[List[Int]], expected: List[Str?]}

proc reference(groups: List[List[Int]]) -> Result[Oracle, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/psi_record_test/reference.json".read_text()?)?.require(List[Oracle])? {
    if item.groups == groups { return item }
  }
  fail "missing recorded psi reference"
}

test psi_shapes_and_deltas_match_node [fs, error] {
  for groups in [
    [[1, 0, 0, 1, 127, 0]],
    [[7, 0, 0, 1, 2, 3, 1, 4, 5, 6, 7, 8, 9, 10, 11, 0, 12, 13, 14, 15]],
    [[1, 1, 0, 1, 2, 127, 3, 4, 5, 10], [1, 3, 5, 6, 7, 1, 8, 9, 10, 2]],
    [[2, 0, 1, 2, 3, 4], [2, 2, 4, 5, 6, 7]],
  ] {
    let expected = reference(groups)?
    assert expected.expected.len() == groups.len()
    var previous: psi_record.State? = null
    for i in range(groups.len()) {
      let input = bytes.from_ints([77, @groups[i], 88])?
      let decoded = psi_record.decode(input, 1, previous)?
      assert decoded.offset == input.len() - 1
      assert decoded.valid
      assert decoded.payload == expected.expected[i]
      previous = decoded.state
    }
  }
}

test psi_semantic_error_retains_delta_state [fs, error] {
  let groups = [[1, 0, 128, 194, 215, 47, 0, 0, 5], [1, 2, 0, 0, 0, 1]]
  let expected = reference(groups)?
  assert expected.expected[0] == null
  let first = psi_record.decode(bytes.from_ints(groups[0])?, 0, null)?
  assert !first.valid
  let second = psi_record.decode(bytes.from_ints(groups[1])?, 0, first.state)?
  assert second.valid
  assert second.payload == expected.expected[1]
}

test psi_structural_errors_reject [fs, error] {
  let max = [255,255,255,255,255,255,255,255,255,1]
  for group in [[], [0], [8], [1], [1, 4], [1, 2, 0, 0, 0, 1], [1, 0, 128, 0, 0, 0, 0], [1, 0, 0, 0, 0]] {
    assert psi_record.decode(bytes.from_ints(group)?, 0, null) is Err(_)
    assert (reference([group])?).expected.is_empty()
  }
  let previous = psi_record.decode(bytes.from_ints([1, 0, 0, 0, 0, @max])?, 0, null)?
  let delta = [1, 2, 0, 0, 0, 1]
  assert psi_record.decode(bytes.from_ints(delta)?, 0, previous.state) is Err(_)
  assert (reference([[1, 0, 0, 0, 0, @max], delta])?).expected.is_empty()
  assert psi_record.decode(bytes.from_ints([1, 3, 0, 0, 0, 0, 0, 0, 0, 0])?, 0, previous.state) is Err(_)
}

test psi_fixture_values_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/psi_record_test/fixture_cases.json".read_text()?)?.require(List[Oracle])?
  assert cases.len() > 10
  for item in cases {
    let decoded = psi_record.decode(bytes.from_ints(item.groups[0])?, 0, null)?
    assert decoded.offset == item.groups[0].len()
    if item.expected[0] == null { assert !decoded.valid } else {
      assert decoded.valid
      assert decoded.payload == item.expected[0]
    }
  }
}

test psi_average_boundaries_match_node [fs, error] {
  let limit = [255, 193, 215, 47]
  let over = [128, 194, 215, 47]
  for index in range(6) {
    for value in [limit, over] {
      var body = [1, 1]
      for field in range(8) {
        if field == index + (if index > 2 { 1 } else { 0 }) { body += value } else { body += [0] }
      }
      let expected = reference([body])?
      let decoded = psi_record.decode(bytes.from_ints(body)?, 0, null)?
      assert decoded.valid == (value == limit)
      if decoded.valid { assert decoded.payload == expected.expected[0] } else { assert expected.expected[0] == null }
    }
  }
}
