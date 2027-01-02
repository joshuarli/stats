use memory_record

type Oracle = {ok: Bool, payloads: List[Str?]}
type FixtureRecord = {record: List[Int], payload: Str}
type Recorded = {records: List[List[Int]], expected: Oracle}

proc recorded(records: List[List[Int]], name: Str) -> Result[Oracle, Error] {
  for item in json.decode(fp"packages/xsh-receiver/fixtures/node/memory_record_test/{name}".read_text()?)?.require(List[Recorded])? {
    if item.records == records { return item.expected }
  }
  fail "missing recorded memory records"
}

test fixture_memory_values_match_node [fs, error] {
  let records = json.decode(p"packages/xsh-receiver/fixtures/node/memory_record_test/fixture_records.json".read_text()?)?.require(List[FixtureRecord])?
  assert records.len() > 16
  for record in records {
    let data = bytes.from_ints(record.record)?
    let decoded = memory_record.decode(data, 0, null)?
    assert decoded.offset == data.len()
    assert decoded.payload == record.payload
  }
}

test node_memory_records_match [fs, error] {
  let max = [255,255,255,255,255,255,255,255,255,1]
  let vectors = [
    [[0,1,2,3,4]],
    [[1,1,2,3,4,5,6]],
    [[2,1,2,3,4,0]],
    [[2,1,2,3,4,1]],
    [[3,1,2,3,4,5,6,2]],
    [[3,@max,@max,@max,@max,0,0,2]],
    [[1,1,2,3,4,5,6],[5,9,8,7,6,1,2]],
    [[1,1,2,3,4,0,0],[5,1,1,1,1,@max,@max]],
  ]
  for records in vectors {
    let expected = recorded(records, "node_records.json")?
    assert expected.ok
    var previous: memory_record.Swap? = null
    for i in range(records.len()) {
      let record = records[i]
      let raw = bytes.from_ints([77,@record,88])?
      let result = memory_record.decode(raw, 1, previous)?
      assert result.offset == raw.len() - 1
      assert result.payload == expected.payloads[i]
      previous = result.swap
    }
  }
}

test malformed_records_match_node [fs, error] {
  let max = [255,255,255,255,255,255,255,255,255,1]
  let cases = [
    [[8]], [[4,1,2,3,4]], [[6,1,2,3,4]], [[1,1,2,3,4,5]],
    [[2,1,2,3,4]], [[2,1,2,3,4,3]], [[0,128,0,2,3,4]],
    [[0,255,255,255,255,255,255,255,255,255,2,2,3,4]], [[0,@max,2,3]],
    [[5,1,2,3,4,1,1]],
    [[1,1,2,3,4,5,6],[0,1,2,3,4],[5,1,2,3,4,1,1]],
    [[1,1,2,3,4,@max,0],[5,1,2,3,4,1,0]],
  ]
  for records in cases {
    let expected = recorded(records, "malformed_records.json")?
    assert !expected.ok
    var previous: memory_record.Swap? = null
    var failed = false
    for record in records {
      let decoded = memory_record.decode(bytes.from_ints(record)?, 0, previous)
      if let Ok(value) = decoded { previous = value.swap } else { failed = true; break }
    }
    assert failed
  }
  assert memory_record.decode(b"", 0, null) is Err(_)
  assert memory_record.decode(b"x", -1, null) is Err(_)
}
