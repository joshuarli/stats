use linux_cpu

test groups_ticks_once {
  let cpu = linux_cpu.parse("cpu  10 2 3 4 5 6 7 8 9 10")?
  assert cpu.user == "12" and cpu.system == "16" and cpu.idle == "4"
  assert cpu.iowait == "5" and cpu.steal == "8" and cpu.total == "45"
  let early = linux_cpu.parse("cpu 1 2 3 4")?
  assert early.total == "10" and early.iowait == "0" and early.steal == "0"
}

test rejects_incomplete_and_overflowing_ticks {
  for line in ["", "cpu 1 2 3", "cpu0 1 2 3 4", "cpu 1 2 -3 4", "cpu 9223372036854775807 1 0 0"] {
    assert linux_cpu.parse(line) is Err(_)
  }
}
