use frame_error
use net_record

type RecordedGroup = {groups: List[List[Int]], expected: Str}
type Trace = {start: Int, end: Int, present: Bool, payload: Str}
type RecordedTrace = {name: Str, traces: List[Trace]}

proc node_result(groups: List[List[Int]]) -> Result[Str, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/net_record_test/groups.json".read_text()?)?.require(List[RecordedGroup])? {
    if item.groups == groups { return item.expected }
  }
  fail "missing recorded net result"
}

proc native_result(groups: List[List[Int]]) -> Result[Str, Error] {
  var state = net_record.empty()
  let output: List[Str] = collect {
    for group in groups {
      match net_record.decode(bytes.from_ints(group)?, 0, state) {
        Ok(found) => {
          assert found.offset == group.len()
          state = found.state
          yield found.payload
        }
        Err(error) => {
          match error {
            frame_error.FrameError.InvalidFrame {..} => return Ok("invalid_frame")
            frame_error.FrameError.InvalidBatch {..} => return Ok("invalid_batch")
            else => fail "unexpected error"
          }
        }
      }
    }
  }
  Ok("[" + output.join(",") + "]")
}

test networks_match_node [fs, error] {
  let a = [1, 0, 4, 101, 116, 104, 48, 0, 1, 2, 3, 4, 5, 6, 7]
  let b = [1, 1, 2, 1, 1, 1, 1, 1, 1, 1]
  let optional = [1, 1, 1, 1, 2, 3, 4, 5, 6, 7, 8]
  let optional_delta = [1, 1, 3, 1, 1, 1, 1, 1, 1, 1, 1]
  let max = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let huge = [1, 0, 1, 120, 0, @max, 0, 0, 0, 0, 0, 0]
  for groups in [[a], [a, b], [a, optional, optional_delta], [huge], [[0]], [a, [0], [1, 1, 0, 7, 6, 5, 4, 3, 2, 1]]] {
    assert native_result(groups)? == node_result(groups)?
  }
}

test invalid_networks_match_node_classification [fs, error] {
  let a = [1, 0, 4, 101, 116, 104, 48, 0, 1, 2, 3, 4, 5, 6, 7]
  let max = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let huge = [1, 0, 1, 120, 0, @max, 0, 0, 0, 0, 0, 0]
  for groups in [
    [[17]], [[1, 1]], [[1, 0, 0]], [[1, 0, 1, 32]], [[1, 0, 1, 255]],
    [[1, 0, 1, 120, 4]], [[1, 0, 1, 120, 2]],
    [[2, 0, 1, 120, 0, 0, 0, 0, 0, 0, 0, 0, 1]],
    [a, [1, 0, 4, 101, 116, 104, 48]], [a, [1, 1, 3]],
    [huge, [1, 1, 2, 1, 0, 0, 0, 0, 0, 0]],
    [[1, 0, 1, 120, 0, 128, 0]],
  ] {
    assert native_result(groups)? == node_result(groups)?
  }
}

test dictionary_survives_missing_predecessor {
  let first = net_record.decode(bytes.from_ints([1, 0, 1, 120, 0, 1, 2, 3, 4, 5, 6, 7])?, 0, net_record.empty())?
  let gap = net_record.State(dictionary: first.state.dictionary, previous: null)
  assert net_record.decode(bytes.from_ints([1, 1, 2, 1, 1, 1, 1, 1, 1, 1])?, 0, gap) is Err(_)
  let next = net_record.decode(bytes.from_ints([1, 1, 0, 7, 6, 5, 4, 3, 2, 1])?, 0, gap)?
  assert next.state.dictionary == ["x"]
}

proc fixture_trace(name: Str) -> Result[List[Trace], Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/net_record_test/traces.json".read_text()?)?.require(List[RecordedTrace])? {
    if item.name == name { return item.traces }
  }
  fail "missing recorded net trace"
}

test real_frame_network_groups_match_node [fs, error] {
  for name in ["linux-normal", "device-churn", "high-cardinality-16", "swap-and-optional-counters", "u64-boundaries"] {
    let file = fp"fixtures/v2/frames/{name}.stb2"
    let data = file.read_bytes()?
    var state = net_record.empty()
    var seen = 0
    for trace in fixture_trace(name)? {
      if trace.present {
        seen += 1
        let found = net_record.decode(data, trace.start, state)?
        assert found.offset == trace.end
        assert found.payload == trace.payload
        state = found.state
      } else {
        state = net_record.State(dictionary: state.dictionary, previous: null)
      }
    }
    if name == "linux-normal" or name == "device-churn" or name == "high-cardinality-16" { assert seen > 0 }
  }
}
