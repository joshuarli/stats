##! STB2 CPU-only batch encoder. Unsupported groups cannot be represented by these types.
use ack

const HOST = rx"^h_[0-9a-f]{32}$"
const BOOT = rx"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"

## CPU counters are canonical decimal u64 strings.
export type Cpu = {user: Str, system: Str, idle: Str, iowait: Str?, steal: Str?, total: Str}
## One sample with its CPU counters.
export type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Cpu, cpuCount: Int?}
## A batch without a system record or other metric groups.
export type Batch = {hostId: Str, bootId: Str, samples: List[Sample]}

pure digit(n: Int) -> Int { if n <= 57 { n - 48 } else { n - 87 } }

pure identifier(s: Str) -> Result[List[Int], Error] {
  let input = bytes.from_text(s)
  var out: List[Int] = []
  for i in range(16) {
    let a = bytes.unpack_le(input, 1, offset: i * 2)?
    let b = bytes.unpack_le(input, 1, offset: i * 2 + 1)?
    out += [digit(a) * 16 + digit(b)]
  }
  Ok(out)
}

pure counters(cpu: Cpu) -> List[Str] {
  var values = [cpu.user, cpu.system, cpu.idle]
  if cpu.iowait != null { values += [cpu.iowait] }
  if cpu.steal != null { values += [cpu.steal] }
  values + [cpu.total]
}

## Encodes all supplied CPU-only samples, rejecting an invalid batch whole.
export pure encode(batch: Batch, delta: Bool = true) -> Result[Bytes, Error] {
  fail "host id" unless HOST.matches(batch.hostId)
  fail "boot id" unless BOOT.matches(batch.bootId)
  fail "sample count" if batch.samples.len() < 1 or batch.samples.len() > 16
  var out = [83, 84, 66, 50, 2, 0]
  out += identifier(batch.hostId[2..])?
  out += identifier(batch.bootId.replace("-", with: ""))?
  out += [batch.samples.len()]
  var previous: Cpu? = null
  for sample in batch.samples {
    out += ack.encode_unsigned(sample.seq)?
    out += ack.encode_unsigned(sample.atMs)?
    out += ack.encode_unsigned(sample.monoMs)?
    let count = sample.cpuCount
    if count != null { fail "cpu count" if count < 0 or count > 4294967295 }
    out += [if count == null { 1 } else { 17 }, 0]
    let cpu = sample.cpu
    let values = counters(cpu)
    var absolute: List[Int] = []
    for value in values { absolute += ack.encode_unsigned(value)? }
    var shape = 0
    if cpu.iowait != null { shape += 1 }
    if cpu.steal != null { shape += 2 }
    var differences: List[Int] = []
    var use_delta = delta and previous != null
    if previous != null {
      if (cpu.iowait == null) != (previous.iowait == null) or (cpu.steal == null) != (previous.steal == null) { use_delta = false }
      if use_delta {
        let bases = counters(previous)
        for i in range(values.len()) {
          let difference = ack.encode_difference(values[i], bases[i])?
          if difference == null { use_delta = false } else { differences += difference }
        }
      }
    }
    if use_delta { out += [shape + 4] + differences } else { out += [shape] + absolute }
    if count != null { out += ack.encode_unsigned(f"{count}")? }
    previous = cpu
  }
  bytes.from_ints(out)
}
