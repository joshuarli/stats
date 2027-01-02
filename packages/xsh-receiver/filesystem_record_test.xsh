use filesystem_record
use frame_error

type Recorded = {record: List[Int], expected: Str}
type Cases = {dictionary: Str, linux_normal: Str, synthetic: List[Recorded]}

proc cases() -> Result[Cases, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/filesystem_record_test/cases.json".read_text()?)?.require(Cases)?
}

test definitions_references_and_bounds [error] {
  let input = bytes.from_ints([1, 0, 1, 47, 2, 150, 1, 25, 99])?
  let first = filesystem_record.decode(input, 0, filesystem_record.empty())?
  assert first.offset == 8
  assert first.payload == "[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"150\",\"available\":\"25\"}]"
  let second = filesystem_record.decode(bytes.from_ints([1, 1, 1, 2])?, 0, first.state)?
  assert second.offset == 4
  assert second.payload == "[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"1\",\"available\":\"2\"}]"
  assert filesystem_record.decode(bytes.from_ints([1, 2])?, 0, first.state) is Err(frame_error.FrameError.InvalidFrame {..})
  assert filesystem_record.decode(bytes.from_ints([1, 0, 1, 97, 2, 0, 0])?, 0, first.state) is Err(frame_error.FrameError.InvalidBatch {..})
  assert filesystem_record.decode(bytes.from_ints([1, 0, 1, 47, 13, 0, 0])?, 0, filesystem_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
}

test dictionary_across_samples_matches_node [fs, error] {
  let first = bytes.from_ints([1, 0, 1, 47, 2, 4, 3])?
  let second = bytes.from_ints([1, 1, 7, 5])?
  let state = filesystem_record.decode(first, 0, filesystem_record.empty())?.state
  let decoded = filesystem_record.decode(second, 0, state)?
  let expected = cases()?.dictionary
  assert decoded.payload == expected
}

test real_fixture_matches_node [fs, error] {
  let file = p"fixtures/v2/frames/linux-normal.stb2"
  let data = file.read_bytes()?
  let actual = filesystem_record.decode(data, 261, filesystem_record.empty())?
  let expected = cases()?.linux_normal
  assert actual.payload == expected
}

test synthetic_node_differential [fs, error] {
  for item in cases()?.synthetic {
    let record = bytes.from_ints(item.record)?
    let expected = item.expected
    match filesystem_record.decode(record, 0, filesystem_record.empty()) {
      Ok(decoded) => assert decoded.payload == expected
      Err(frame_error.FrameError.InvalidFrame {message, ..}) => assert expected == "invalid_frame\n" + message
      Err(frame_error.FrameError.InvalidBatch {message, ..}) => assert expected == "invalid_batch\n" + message
      Err(_) => fail "unexpected decoder error"
    }
  }
}
