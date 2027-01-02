use wire

type Recorded = {tail: List[Int], expected: Str}

proc node_result(tail: List[Int]) -> Result[Str, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/load_record_test/cases.json".read_text()?)?.require(List[Recorded])? {
    if item.tail == tail { return item.expected }
  }
  fail "missing recorded load case"
}

proc frame(tail: List[Int]) -> Result[Bytes, Error] {
  let original = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  Ok(bytes.concat([original[..39], bytes.from_ints(tail)?]))
}

test load_values_match_node_fixed_point [fs, error] {
  for tail in [
    [1, 2, 3, 2, 0, 0, 1, 127],
    [1, 2, 3, 2, 0, 232, 7, 233, 7, 255, 147, 235, 220, 3],
    [1, 2, 3, 27, 0, 0, 10, 20, 30, 60, 0, 1, 127, 0, 50, 4],
  ] {
    let expected = node_result(tail)?
    let entry = wire.decode(frame(tail)?)?.samples[0]
    assert entry.sample != null
    assert entry.sample.payload == expected
  }
}

test invalid_load_does_not_reject_other_samples [fs, error] {
  let first = [1, 2, 3, 2, 0, 128, 148, 235, 220, 3, 0, 0]
  let second = [2, 3, 4, 2, 0, 0, 1, 127]
  let original = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let input = bytes.concat([original[..38], bytes.from_ints([2, @first, @second])?])
  let result = wire.decode(input)?
  assert result.samples.len() == 2
  assert result.samples[0].sample == null
  let entry = result.samples[1]
  assert entry.sample != null
  assert entry.sample.payload == node_result(second)?
}

test truncated_or_overlapping_groups_fail_closed {
  assert wire.decode(frame([1, 2, 3, 6, 0, 0, 0, 0])?) is Err(_)
  assert wire.decode(frame([1, 2, 3, 2, 2, 0, 0, 0])?) is Err(_)
  let item = wire.decode(frame([1, 2, 3, 2, 1, 0, 0, 0])?)?.samples[0].sample
  assert item != null
  assert json.decode(item.payload)?.require(Record)?.get("unavailable")?.require(List[Str])? == ["cpu"]
}

test load_over_limit_is_sample_rejection [fs, error] {
  for tail in [
    [1, 2, 3, 2, 0, 128, 148, 235, 220, 3, 0, 0],
    [1, 2, 3, 2, 0, 0, 128, 148, 235, 220, 3, 0],
    [1, 2, 3, 2, 0, 0, 0, 128, 148, 235, 220, 3],
    [1, 2, 3, 2, 0, 128, 128, 128, 128, 16, 0, 0],
  ] {
    assert node_result(tail)? == "sample-error"
    assert wire.decode(frame(tail)?)?.samples[0].sample == null
  }
}

test load_with_supported_groups_matches_node [fs, error] {
  for mask in range(8) {
    let cpu = mask % 2 == 1
    let uptime = mask / 2 % 2 == 1
    let count = mask / 4 % 2 == 1
    let bits = 2 + (if cpu { 1 } else { 0 }) + (if uptime { 8 } else { 0 }) + (if count { 16 } else { 0 })
    var tail = [1, 2, 3, bits, 0]
    if cpu { tail += [0, 10, 20, 30, 60] }
    tail += [0, 1, 127]
    if uptime { tail += [0, 50] }
    if count { tail += [4] }
    let entry = wire.decode(frame(tail)?)?.samples[0]
    assert entry.sample != null
    assert entry.sample.payload == node_result(tail)?
  }
}

test load_malformed_varints_reject_frame [fs, error] {
  for tail in [
    [1, 2, 3, 2, 0, 0, 0],
    [1, 2, 3, 2, 0, 0, 0, 128, 0],
    [1, 2, 3, 2, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 2],
  ] {
    assert node_result(tail)? == "frame-error"
    assert wire.decode(frame(tail)?) is Err(_)
  }
}
