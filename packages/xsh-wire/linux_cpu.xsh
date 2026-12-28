##! Linux aggregate ticks, using the same groups as the Rust agent.
use cpu_batch

## Guest time is already included in user and nice.
export pure parse(line: Str) -> Result[cpu_batch.Cpu, Error] {
  let fields = line.fields()
  guard fields.len() >= 5 and fields[0] == "cpu" else { fail "missing aggregate CPU counters" }
  var ticks: List[Int] = []
  var total = 0
  for i in range(1, 9) {
    let tick = if i < fields.len() { fields[i].parse_uint()? } else { 0 }
    guard tick <= 9223372036854775807 - total else { fail "CPU ticks exceed Int" }
    total += tick
    ticks += [tick]
  }
  let user = ticks[0] + ticks[1]
  let system = ticks[2] + ticks[5] + ticks[6]
  Ok(cpu_batch.Cpu(user: f"{user}", system: f"{system}", idle: f"{ticks[3]}",
    iowait: f"{ticks[4]}", steal: f"{ticks[7]}", total: f"{total}"))
}

## The boot clock includes suspend. Use a separate host registration from the Rust agent.
export proc sample() -> Result[cpu_batch.Sample, Error] {
  let lines = p"/proc/stat".read_lines()?
  guard !lines.is_empty() else { fail "empty /proc/stat" }
  let cpu = parse(lines[0])?
  let mono = time.boottime()? / 1000000
  Ok(cpu_batch.Sample(seq: f"{mono / 1000}", atMs: f"{time.now()}", monoMs: f"{mono}", cpu:, cpuCount: null))
}
