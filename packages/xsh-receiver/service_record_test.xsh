use frame_error
use service_record

type RecordedGroup = {groups: List[List[Int]], expected: Str}
type Absent = {absolute: Str, delta: Str}
type Trace = {start: Int, end: Int, present: Bool, payload: Str}
type RecordedTrace = {name: Str, traces: List[Trace]}

proc node(groups: List[List[Int]]) -> Result[Str, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/service_record_test/groups.json".read_text()?)?.require(List[RecordedGroup])? {
    if item.groups == groups { return item.expected }
  }
  fail "missing recorded service group"
}

proc native(groups: List[List[Int]]) -> Result[Str, Error] {
  var state = service_record.empty()
  var result = ""
  for group in groups {
    match service_record.decode(bytes.from_ints([@group, 42])?, 0, state) {
      Ok(found) => {
        assert found.offset == group.len()
        state = found.state
        result = found.payload
      }
      Err(error) => {
        match error {
          frame_error.FrameError.InvalidFrame {..} => return "invalid_frame"
          frame_error.FrameError.InvalidBatch {..} => return "invalid_batch"
          else => fail "unexpected error"
        }
      }
    }
  }
  Ok(result)
}

test absolute_and_delta_shapes_match_node [fs, error] {
  for shape in [0, 1, 3, 4, 5, 7] {
    let count = 1 + shape % 2 + shape / 2 % 2 + 4 * (shape / 4 % 2)
    var first = [1, 0, 3, 97, 112, 112, shape]
    var second = [1, 1, shape + 8]
    for i in range(count) { first += [i + 1]; second += [1] }
    assert native([first])? == node([first])?
    assert native([first, second])? == node([first, second])?
  }
  for record in [[0], [1, 0, 3, 97, 112, 112, 16], [2, 0, 1, 97, 0, 1, 0, 1, 98, 16]] {
    assert native([record])? == node([record])?
  }
}

test missing_predecessors_and_rejections_match_node [fs, error] {
  let first = [1, 0, 1, 97, 0, 1]
  let maximum = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let big = [1, 0, 1, 97, 0, @maximum]
  for groups in [
    [[17]], [[1, 1]], [[1, 0, 0]], [[1, 0, 1, 47]], [[1, 0, 1, 255]],
    [[1, 0, 1, 97, 32]], [[1, 0, 1, 97, 17]], [[1, 0, 1, 97, 2]],
    [[1, 0, 1, 97, 8]], [[1, 0, 1, 97, 0, 128, 0]],
    [[2, 0, 1, 97, 16, 1]], [first, [1, 0, 1, 97]],
    [first, [1, 1, 12]], [big, [1, 1, 8, 1]],
    [[1, 0, 1, 97, 16], [1, 1, 8, 1]],
    [first, [0], [1, 1, 8, 1]],
  ] {
    assert native(groups)? == node(groups)?
  }
  let first_result = service_record.decode(bytes.from_ints(first)?, 0, service_record.empty())?
  let gap = service_record.State(entries: first_result.state.entries, previous: null)
  assert service_record.decode(bytes.from_ints([1, 1, 8, 1])?, 0, gap) is Err(frame_error.FrameError.InvalidFrame {..})
  let next = service_record.decode(bytes.from_ints([1, 1, 0, 2])?, 0, gap)?
  assert next.payload == """[{"cpuUsec":"2","name":"a"}]"""
}

test memory_shape_changes_do_not_break_cpu_delta [fs, error] {
  let first = [1, 0, 1, 97, 1, 5, 10]
  for second in [[1, 1, 8, 2], [1, 1, 11, 2, 20, 30], [1, 1, 9, 2, 30]] {
    assert native([first, second])? == node([first, second])?
  }
}

test absent_group_preserves_dictionary_only [fs, error] {
  let absent = json.decode(p"packages/xsh-receiver/fixtures/node/service_record_test/absent.json".read_text()?)?.require(Absent)?
  let first = service_record.decode(bytes.from_ints([1, 0, 1, 97, 0, 1])?, 0, service_record.empty())?
  let state = service_record.State(entries: first.state.entries, previous: null)
  let absolute = [1, 1, 0, 2]
  assert service_record.decode(bytes.from_ints(absolute)?, 0, state)?.payload == absent.absolute
  let delta = [1, 1, 8, 2]
  assert absent.delta == "invalid_frame"
  assert service_record.decode(bytes.from_ints(delta)?, 0, state) is Err(frame_error.FrameError.InvalidFrame {..})
}

test every_service_delta_counter_checks_overflow [fs, error] {
  let maximum = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  for target in range(5) {
    var first = [1, 0, 1, 97, 4]
    var next = [1, 1, 12]
    for i in range(5) {
      if i == target { first += maximum; next += [1] } else { first += [0]; next += [0] }
    }
    assert native([first])? == node([first])?
    assert native([first, next])? == "invalid_frame"
    assert native([first, next])? == node([first, next])?
  }
  for record in [[1, 0, 1, 97], [1, 0, 1, 97, 0], [1, 0, 1, 97, 1, 1], [1, 0, 1, 97, 4, 1, 2, 3, 4]] {
    assert node([record])? == "invalid_frame"
    assert service_record.decode(bytes.from_ints(record)?, 0, service_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
  }
}

proc traces(name: Str) -> Result[List[Trace], Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/service_record_test/traces.json".read_text()?)?.require(List[RecordedTrace])? {
    if item.name == name { return item.traces }
  }
  fail "missing recorded service trace"
}

test real_service_frames_match_node [fs, error] {
  for name in ["services", "services-boundaries"] {
    let data = fp"fixtures/v2/frames/{name}.stb2".read_bytes()?
    var state = service_record.empty()
    var seen = 0
    for trace in traces(name)? {
      if trace.present {
        let found = service_record.decode(data, trace.start, state)?
        assert found.offset == trace.end
        assert found.payload == trace.payload
        state = found.state
        seen += 1
      } else {
        state = service_record.State(entries: state.entries, previous: null)
      }
    }
    assert seen > 0
  }
}
