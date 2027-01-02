use delta
use fixture
use storage
use wire

type ReferenceCase = {previous: Str, current: Str, previous_mono_ms: Int, current_mono_ms: Int, expected: Str}
type RecordedCase = {p: Int, c: Int, pm: Int, cm: Int, expected: Str}
type Recorded = {inputs: List[Str], cases: List[RecordedCase]}

test all_interval_groups_match_node_for_golden_sources_and_shapes [fs, error] {
  let recorded = json.decode(p"packages/xsh-receiver/fixtures/node/delta_test/all_interval_groups.json".read_text()?)?.require(Recorded)?
  let inputs = recorded.inputs
  assert recorded.cases.len() > 225
  for item in recorded.cases {
    assert delta.compute(inputs[item.p], inputs[item.c], item.pm, item.cm)? == item.expected
  }
}

test invalid_interval_groups_fail_closed {
  assert delta.compute("""{"gpu":{"active":"01","total":"1"}}""", "{}", 1, 2) is Err(_)
  assert delta.compute("{}", """{"power":{"cpuNj":"18446744073709551616"}}""", 1, 2) is Err(_)
  assert delta.compute("""{"services":[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]}""", "{}", 1, 2) is Err(_)
}

pure memory_sample(seq: Int, mono: Int, swap_in: Int, swap_out: Int) -> wire.Sample {
  let at = fixture.NOW - 1000 + mono
  let payload = f"""{{"atMs":"{at}","mem":{{"available":"10","swapFree":"4","swapIn":"{swap_in}","swapOut":"{swap_out}","swapTotal":"8","total":"20"}},"monoMs":"{mono}","seq":"{seq}"}}"""
  wire.Sample(seq: f"{seq}", at_ms: at, mono_ms: mono, payload:)
}

test memory_deltas_do_not_cross_boots {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let first = memory_sample(1, 10, 9, 19)
    let next = memory_sample(2, 20, 11, 22)
    let rebooted = memory_sample(1, 5, 50, 60)
    let prior_boot = wire.Batch(host_id: fixture.HOST, boot_id: "old", host_system: null, samples: [wire.Entry(first.seq, first), wire.Entry(next.seq, next)])
    let new_boot = wire.Batch(host_id: fixture.HOST, boot_id: "new", host_system: null, samples: [wire.Entry(rebooted.seq, rebooted)])
    assert storage.ingest(database, fixture.TOKEN, prior_boot, fixture.NOW)?.accepted == 2
    assert storage.ingest(database, fixture.TOKEN, new_boot, fixture.NOW)?.accepted == 1
    let rows = storage.history(database, fixture.HOST)?
    let old_rows = [row for row in rows if row.boot_id == "old" and row.seq == "2"]
    let new_rows = [row for row in rows if row.boot_id == "new"]
    assert old_rows.len() == 1 and new_rows.len() == 1
    assert old_rows[0].delta == """{"intervalMs":10,"swap":{"swapIn":"2","swapOut":"3"},"disks":{},"nets":{}}"""
    assert new_rows[0].delta == """{"intervalMs":0,"disks":{},"nets":{}}"""
  }
}

test swap_and_cpu_deltas_match_node_independently [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/delta_test/group_2.json".read_text()?)?.require(List[ReferenceCase])?
  assert cases.len() > 20
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test corpus_matches_node_compute_delta [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/delta_test/group_3.json".read_text()?)?.require(List[ReferenceCase])?
  assert ! cases.is_empty()
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test synthetic_boundaries_match_node_compute_delta [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/delta_test/group_4.json".read_text()?)?.require(List[ReferenceCase])?
  assert cases.len() == 31
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}

test cpu_delta_preserves_u64_and_optional_fields {
  let before = """{"cpu":{"user":"9223372036854775808","system":"10","idle":"99","total":"18446744073709551600","iowait":"2"}}"""
  let after = """{"cpu":{"user":"18446744073709551615","system":"11","idle":"100","total":"18446744073709551615","iowait":"7","steal":"8"}}"""
  assert delta.compute(before, after, 100, 250)? == """{"intervalMs":150,"cpu":{"user":"9223372036854775807","system":"1","idle":"1","total":"15","iowait":"5"},"disks":{},"nets":{}}"""
}

test clock_and_counter_regressions_are_gaps {
  let before = """{"cpu":{"user":"10","system":"20","idle":"30","total":"60","steal":"7"}}"""
  let after = """{"cpu":{"user":"11","system":"21","idle":"31","total":"63","steal":"6"}}"""
  assert delta.compute(before, after, 100, 100)? == """{"intervalMs":0,"disks":{},"nets":{}}"""
  assert delta.compute(before, after, 100, 99)? == """{"intervalMs":0,"disks":{},"nets":{}}"""
  assert delta.compute(before, after, 100, 101)? == """{"intervalMs":1,"disks":{},"nets":{}}"""
}

test missing_cpu_is_a_gap {
  let cpu = """{"cpu":{"user":"1","system":"2","idle":"3","total":"6"}}"""
  assert delta.compute("{}", cpu, 1, 2)? == """{"intervalMs":1,"disks":{},"nets":{}}"""
}

test uptime_samples_match_node_delta_and_keep_cpu_gaps [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/delta_test/group_5.json".read_text()?)?.require(List[ReferenceCase])?
  assert cases.len() == 3
  for item in cases {
    assert delta.compute(item.previous, item.current, item.previous_mono_ms, item.current_mono_ms)? == item.expected
  }
}
