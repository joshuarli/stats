##! STB2 samples and STA2 acknowledgments.
use block_record
use disk_record
use energy_record
use filesystem_record
use frame_error
use group_mask
use memory_record
use net_record
use psi_record
use sample_record
use service_record
use system_record
use varint

pure parse_decimal(s: Str) -> Result[varint.U64, Error] {
  let data = bytes.from_text(s)
  fail "invalid u64" if data.is_empty() or (data.len() > 1 and s.starts_with("0"))
  var hi = 0
  var lo = 0
  for i in range(data.len()) {
    let digit = bytes.unpack_le(data, 1, offset: i)? - 48
    fail "invalid u64" if digit < 0 or digit > 9
    let n = lo * 10 + digit
    lo = n % 4294967296
    hi = hi * 10 + n / 4294967296
    fail "invalid u64" if hi > 4294967295
  }
  Ok(varint.U64(hi:, lo:))
}

pure encoded(v: varint.U64) -> List[Int] {
  var hi = v.hi
  var lo = v.lo
  var out = []
  loop {
    let b = lo % 128
    lo = lo / 128 + hi % 128 * 33554432
    hi = hi / 128
    return [@out, b] when hi == 0 and lo == 0
    out += [b + 128]
  }
}


## A validated sample with canonical stored JSON.
export type Sample = {seq: Str, at_ms: Int, mono_ms: Int, payload: Str}
## A wire sample with its validated value, absent when semantically invalid.
export type Entry = {seq: Str, sample: Sample?}
## A sample rejection and its wire protocol code.
export type Rejection = {seq: Str, code: Str}
## A host boot and its samples in wire order.
export type Batch = {host_id: Str, boot_id: Str, host_system: system_record.System?, samples: List[Entry]}
type Cpu = {shape: Int, values: List[varint.U64]}
type Previous = {cpu: Cpu?, uptime: varint.U64?, swap: memory_record.Swap?, disks: disk_record.State, nets: net_record.State, psi: psi_record.State?, filesystems: filesystem_record.State, gpu: energy_record.Gpu?, power: energy_record.Power?, services: service_record.State}
type DecodedSample = {entry: Entry, state: Previous, offset: Int}
enum RejectionCode { InvalidSample, TooOld, Conflict }

pure hex(data: Bytes, start: Int, end: Int) -> Result[Str, Error] {
  let digits = "0123456789abcdef"
  var out = ""
  for i in range(end - start) {
    let n = bytes.unpack_le(data, 1, offset: start + i)?
    out += digits[n / 16..n / 16 + 1] + digits[n % 16..n % 16 + 1]
  }
  Ok(out)
}

pure fixed_load(value: Int) -> Str {
  let fraction = value % 1000
  let padding = if fraction < 10 { "00" } else if fraction < 100 { "0" } else { "" }
  f"{value / 1000}.{padding}{fraction}"
}

pure sample(data: Bytes, start: Int, base: Previous) -> Result[DecodedSample, Error] {
  let seq = varint.read(data, start, "seq")?
  let at = varint.read(data, seq.offset, "atMs")?
  let mono = varint.read(data, at.offset, "monoMs")?
  let present = varint.read(data, mono.offset, "present mask")?
  let unavailable = varint.read(data, present.offset, "unavailable mask")?
  let missing = group_mask.decode(present.value, unavailable.value)?
  let has_cpu = present.value.lo % 2 == 1
  let has_load = present.value.lo % 4 >= 2
  let has_memory = present.value.lo % 8 >= 4
  let has_uptime = present.value.lo % 16 >= 8
  let has_count = present.value.lo % 32 >= 16
  let has_disks = present.value.lo % 64 >= 32
  let has_nets = present.value.lo % 128 >= 64
  let has_psi = present.value.lo % 256 >= 128
  let has_filesystems = present.value.lo % 512 >= 256
  let has_block = present.value.lo % 1024 >= 512
  let has_gpu = present.value.lo % 2048 >= 1024
  let has_power = present.value.lo % 4096 >= 2048
  let has_services = present.value.lo >= 4096
  var offset = unavailable.offset
  var decoded_cpu: Cpu? = null
  var cpu: Map[Str] = {}
  if has_cpu {
    let previous = base.cpu
    fail "truncated cpu" if offset >= data.len()
    let head = bytes.unpack_le(data, 1, offset:)?
    offset += 1
    fail "invalid cpu flags" if head > 7
    let shape = head % 4
    let delta = head >= 4
    if delta { fail "missing cpu base" if previous == null or previous.shape != shape }
    let count = 4 + shape % 2 + shape / 2
    var values: List[varint.U64] = []
    for i in range(count) {
      let n = varint.read(data, offset, "cpu")?
      offset = n.offset
      let v = if delta and previous != null { varint.add(previous.values[i], n.value, "cpu")? } else { n.value }
      values += [v]
    }
    decoded_cpu = Cpu(shape:, values:)
    cpu = {user: varint.decimal(values[0]), system: varint.decimal(values[1]), idle: varint.decimal(values[2])}
    var i = 3
    if shape % 2 == 1 { cpu["iowait"] = varint.decimal(values[i]); i += 1 }
    if shape / 2 == 1 { cpu["steal"] = varint.decimal(values[i]); i += 1 }
    cpu["total"] = varint.decimal(values[i])
  }
  let load_values: List[varint.U64] = collect {
    if has_load {
      for field in ["load one", "load five", "load fifteen"] {
        let value = varint.read(data, offset, field)?
        offset = value.offset
        yield value.value
      }
    }
  }
  var swap: memory_record.Swap? = null
  var memory_text = ""
  if has_memory {
    let record = memory_record.decode(data, offset, base.swap)?
    swap = record.swap
    offset = record.offset
    memory_text = f",\"mem\":{record.payload}"
  }
  var uptime: varint.U64? = null
  if has_uptime {
    fail "truncated uptime" if offset >= data.len()
    let head = bytes.unpack_le(data, 1, offset:)?
    offset += 1
    fail "invalid uptime flags" if head > 1
    let value = varint.read(data, offset, "uptimeMs")?
    offset = value.offset
    if head == 1 {
      let previous_uptime = base.uptime
      fail "missing uptime base" if previous_uptime == null
      uptime = varint.add(previous_uptime, value.value, "uptimeMs")?
    } else { uptime = value.value }
  }
  var count_value: varint.U64? = null
  if has_count {
    let count = varint.read(data, offset, "cpuCount")?
    offset = count.offset
    count_value = count.value
  }
  var disks = disk_record.State(entries: base.disks.entries, previous: null)
  var disk_text = ""
  if has_disks {
    let group = disk_record.decode(data, offset, base.disks)?
    disks = group.state
    offset = group.offset
    disk_text = f",\"disks\":{group.payload}"
  }
  var nets = net_record.State(dictionary: base.nets.dictionary, previous: null)
  var net_text = ""
  if has_nets {
    let group = net_record.decode(data, offset, base.nets)?
    nets = group.state
    offset = group.offset
    net_text = f",\"nets\":{group.payload}"
  }
  var psi: psi_record.State? = null
  var psi_text = ""
  var valid_groups = true
  if has_psi {
    let group = psi_record.decode(data, offset, base.psi)?
    psi = group.state
    valid_groups = group.valid
    offset = group.offset
    psi_text = f",\"psi\":{group.payload}"
  }
  var filesystems = base.filesystems
  var filesystem_text = ""
  if has_filesystems {
    let group = filesystem_record.decode(data, offset, filesystems)?
    filesystems = group.state
    offset = group.offset
    let ordered = json.encode(json.decode(group.payload)?)?
    filesystem_text = f",\"filesystems\":{ordered}"
  }
  var block_text = ""
  if has_block {
    let group = block_record.decode(data, offset)?
    offset = group.offset
    valid_groups = valid_groups and group.valid
    block_text = f",\"block\":{group.payload}"
  }
  var gpu: energy_record.Gpu? = null
  var gpu_text = ""
  if has_gpu {
    let group = energy_record.decode_gpu(data, offset, base.gpu)?
    offset = group.offset
    gpu = group.state
    gpu_text = f",\"gpu\":{group.payload}"
  }
  var power: energy_record.Power? = null
  var power_text = ""
  if has_power {
    let group = energy_record.decode_power(data, offset, base.power)?
    offset = group.offset
    power = group.state
    power_text = f",\"power\":{group.payload}"
  }
  var services = service_record.State(entries: base.services.entries, previous: null)
  var services_text = ""
  if has_services {
    let group = service_record.decode(data, offset, base.services)?
    offset = group.offset
    services = group.state
    services_text = f",\"services\":{group.payload}"
  }
  let seq_text = varint.decimal(seq.value)
  let metric = present.value.lo != 0 and present.value.lo != 16
  var valid = metric and valid_groups and seq.value.hi <= 2097151 and at.value.hi <= 2097151 and mono.value.hi <= 2097151
  for value in load_values { if value.hi != 0 or value.lo > 999999999 { valid = false } }
  if count_value != null and (count_value.hi != 0 or count_value.lo < 1 or count_value.lo > 4096) { valid = false }
  var item: Sample? = null
  if valid {
    let at_text = varint.decimal(at.value)
    let mono_text = varint.decimal(mono.value)
    let cpu_text = if has_cpu { f",\"cpu\":{json.encode(cpu)?}" } else { "" }
    let count_text = if count_value == null { "" } else { f",\"cpuCount\":{count_value.lo}" }
    var load_text = ""
    if has_load {
      let load = sample_record.Load(one: fixed_load(load_values[0].lo), five: fixed_load(load_values[1].lo), fifteen: fixed_load(load_values[2].lo))
      load_text = f",\"load\":{json.encode(load)?}"
    }
    let missing_text = if missing.is_empty() { "" } else { f",\"unavailable\":{json.encode(missing)?}" }
    let uptime_text = if uptime == null { "" } else { f",\"uptimeMs\":\"{varint.decimal(uptime)}\"" }
    let payload = f"{{\"atMs\":\"{at_text}\"{block_text}{cpu_text}{count_text}{disk_text}{filesystem_text}{gpu_text}{load_text}{memory_text},\"monoMs\":\"{mono_text}\"{net_text}{power_text}{psi_text},\"seq\":\"{seq_text}\"{services_text}{missing_text}{uptime_text}}}"
    item = Sample(seq: seq_text, at_ms: at.value.hi * 4294967296 + at.value.lo, mono_ms: mono.value.hi * 4294967296 + mono.value.lo, payload:)
  }
  Ok(DecodedSample(entry: Entry(seq_text, item), state: Previous(cpu: decoded_cpu, uptime:, swap:, disks:, nets:, psi:, filesystems:, gpu:, power:, services:), offset:))
}

## Decode a batch with optional system information and Linux telemetry.
export pure decode(frame: Bytes) -> Result[Batch, Error] {
  fail "frame size" if frame.len() > 65536
  return Err(frame_error.FrameError.InvalidFrame("magic is not STB2")) if frame.len() < 5 or frame[..4] != b"STB2"
  return Err(frame_error.FrameError.UnknownVersion("unsupported ingest frame version")) if bytes.unpack_le(frame, 1, offset: 4)? != 2
  return Err(frame_error.FrameError.InvalidFrame("header is truncated")) if frame.len() < 39
  let flags = bytes.unpack_le(frame, 1, offset: 5)?
  return Err(frame_error.FrameError.InvalidFrame("flags set a reserved bit")) if flags > 1
  let count = bytes.unpack_le(frame, 1, offset: 38)?
  return Err(frame_error.FrameError.InvalidBatch("sample count is outside 1-16")) if count < 1 or count > 16
  let host_id = "h_" + hex(frame, 6, 22)?
  let boot = hex(frame, 22, 38)?
  let boot_id = boot[..8] + "-" + boot[8..12] + "-" + boot[12..16] + "-" + boot[16..20] + "-" + boot[20..]
  var previous = Previous(cpu: null, uptime: null, swap: null, disks: disk_record.empty(), nets: net_record.empty(), psi: null, filesystems: filesystem_record.empty(), gpu: null, power: null, services: service_record.empty())
  var offset = 39
  var host_system: system_record.System? = null
  if flags == 1 {
    let record = system_record.decode(frame, offset)?
    host_system = record.system
    offset = record.offset
  }
  let samples: List[Entry] = collect {
    for _ in range(count) {
      let item = sample(frame, offset, previous)?
      yield item.entry
      previous = item.state
      offset = item.offset
    }
  }
  return Err(frame_error.FrameError.InvalidFrame("bytes follow the last sample")) if offset != frame.len()
  Ok(Batch(host_id:, boot_id:, host_system:, samples:))
}

## Encodes counts and rejected sequences as an STA2 acknowledgment.
export pure ack(accepted: Int, duplicates: Int, rejected: List[Rejection]) -> Result[Bytes, Error] {
  fail "invalid counts" if accepted < 0 or duplicates < 0 or accepted > 16 or duplicates > 16 or rejected.len() > 16
  fail "invalid total" if accepted + duplicates + rejected.len() > 16 or accepted + duplicates == 0
  var out = [83, 84, 65, 50, 2, @encoded(varint.U64(hi: 0, lo: accepted)), @encoded(varint.U64(hi: 0, lo: duplicates)), @encoded(varint.U64(hi: 0, lo: rejected.len()))]
  for rejection in rejected {
    let code: RejectionCode = match rejection.code {
      "invalid_sample" => .InvalidSample
      "too_old" => .TooOld
      "conflict" => .Conflict
      else => { fail "invalid rejection code" }
    }
    let value = match code { InvalidSample => 1, TooOld => 2, Conflict => 3 }
    out += [@encoded(parse_decimal(rejection.seq)?), value]
  }
  bytes.from_ints(out)
}
