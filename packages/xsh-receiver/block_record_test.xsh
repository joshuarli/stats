use block_record

type FrameCase = {name: Str, payload: Str}
type ControlCase = {values: List[Int], expected: Str}
type Controls = {semantic: List[ControlCase], structural: List[ControlCase]}

test fixture_matches_node [fs, error] {
  let expected = json.decode(p"packages/xsh-receiver/fixtures/node/block_record_test/frames.json".read_text()?)?.require(List[FrameCase])?
  let cases = [{name: "block-histogram", start: 51, end: 78}, {name: "linux-normal", start: 296, end: 321}, {name: "linux-normal-system", start: 397, end: 422}]
  for i in range(cases.len()) {
    let fixture = cases[i]
    let file = fp"fixtures/v2/frames/{fixture.name}.stb2"
    let frame = file.read_bytes()?
    let got = block_record.decode(frame, fixture.start)?
    assert got.valid
    assert got.payload == expected[i].payload
    assert got.offset == fixture.end
    for end in range(fixture.end) {
      if end >= fixture.start { assert block_record.decode(frame[..end], fixture.start) is Err(_) }
    }
  }
}

test semantic_and_structural_controls_match_node [fs, error] {
  let controls = json.decode(p"packages/xsh-receiver/fixtures/node/block_record_test/controls.json".read_text()?)?.require(Controls)?
  for item in controls.semantic {
    let got = block_record.decode(bytes.from_ints(item.values)?, 0)?
    assert (if got.valid { got.payload } else { "sample" }) == item.expected
  }
  for item in controls.structural {
    assert item.expected == "frame"
    assert block_record.decode(bytes.from_ints(item.values)?, 0) is Err(_)
  }
}
