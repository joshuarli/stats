##! STB2 CPU batches and STA2 acknowledgments.
type U64 = {hi: Int, lo: Int}
type Read = {value: U64, offset: Int}

pure decimal(v: U64) -> Str {
  var hi = v.hi
  var lo = v.lo
  var out = ""
  loop {
    let qhi = hi / 10
    let combined = (hi % 10) * 4294967296 + lo
    let digit = combined % 10
    out = f"{digit}" + out
    hi = qhi
    lo = combined / 10
    if hi == 0 and lo == 0 { break }
  }
  out
}

pure parse_decimal(s: Str) -> Result[U64, Error] {
  let data = bytes.from_text(s)
  fail "invalid u64" if data.len() == 0 or (data.len() > 1 and s.starts_with("0"))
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
  Ok(U64(hi:, lo:))
}

pure varint(data: Bytes, start: Int) -> Result[Read, Error] {
  var hi = 0
  var lo = 0
  for i in range(10) {
    fail "truncated" if start + i >= data.len()
    let b = bytes.unpack_le(data, 1, offset: start + i)?
    fail "varint exceeds u64" if i == 9 and b > 1
    let part = b % 128
    if i < 4 { lo += part * [1, 128, 16384, 2097152][i] }
    if i == 4 {
      lo += (part % 16) * 268435456
      hi += part / 16
    }
    if i > 4 { hi += part * [8, 1024, 131072, 16777216, 2147483648][i - 5] }
    if b < 128 {
      fail "non-canonical varint" if i > 0 and b == 0
      return Ok(Read(value: U64(hi:, lo:), offset: start + i + 1))
    }
  }
  fail "varint is too long"
}

pure encoded(v: U64) -> List[Int] {
  var hi = v.hi
  var lo = v.lo
  var out: List[Int] = []
  loop {
    let b = lo % 128
    lo = lo / 128 + (hi % 128) * 33554432
    hi = hi / 128
    if hi == 0 and lo == 0 { return out + [b] }
    out += [b + 128]
  }
}

## A validated sample with canonical stored JSON.
export type Sample = {seq: Str, at_ms: Int, mono_ms: Int, payload: Str}
## A host boot and its validated samples.
export type Batch = {host_id: Str, boot_id: Str, samples: List[Sample]}
type Cpu = {shape: Int, values: List[U64]}
type DecodedSample = {sample: Sample, cpu: Cpu, offset: Int}

pure add(a: U64, b: U64) -> Result[U64, Error] {
  let low = a.lo + b.lo
  let high = a.hi + b.hi + low / 4294967296
  fail "counter overflow" if high > 4294967295
  Ok(U64(hi: high, lo: low % 4294967296))
}

pure safe(v: U64) -> Result[Int, Error] {
  fail "integer exceeds safe range" if v.hi > 2097151
  Ok(v.hi * 4294967296 + v.lo)
}

pure hex(data: Bytes, start: Int, end: Int) -> Result[Str, Error] {
  let digits = "0123456789abcdef"
  var out = ""
  for i in range(end - start) {
    let n = bytes.unpack_le(data, 1, offset: start + i)?
    out += digits[n / 16..n / 16 + 1] + digits[n % 16..n % 16 + 1]
  }
  Ok(out)
}

pure sample(data: Bytes, start: Int, previous: Cpu?) -> Result[DecodedSample, Error] {
  let seq = varint(data, start)?
  let at = varint(data, seq.offset)?
  let mono = varint(data, at.offset)?
  let present = varint(data, mono.offset)?
  let unavailable = varint(data, present.offset)?
  fail "unsupported groups" if present.value.hi != 0 or present.value.lo != 1 or unavailable.value.hi != 0 or unavailable.value.lo != 0
  fail "truncated cpu" if unavailable.offset >= data.len()
  let head = bytes.unpack_le(data, 1, offset: unavailable.offset)?
  fail "invalid cpu flags" if head > 7
  let shape = head % 4
  let delta = head >= 4
  if delta { fail "missing cpu base" if previous == null or previous.shape != shape }
  let count = 4 + shape % 2 + shape / 2
  var offset = unavailable.offset + 1
  var values: List[U64] = []
  for i in range(count) {
    let n = varint(data, offset)?
    offset = n.offset
    let v = if delta and previous != null { add(previous.values[i], n.value)? } else { n.value }
    values += [v]
  }
  let seq_text = decimal(seq.value)
  let at_value = safe(at.value)?
  let mono_value = safe(mono.value)?
  let _ = safe(seq.value)?
  var cpu: Map[Str] = {user: decimal(values[0]), system: decimal(values[1]), idle: decimal(values[2])}
  var i = 3
  if shape % 2 == 1 { cpu["iowait"] = decimal(values[i]); i += 1 }
  if shape / 2 == 1 { cpu["steal"] = decimal(values[i]); i += 1 }
  cpu["total"] = decimal(values[i])
  let payload = json.encode({seq: seq_text, atMs: decimal(at.value), monoMs: decimal(mono.value), cpu})?
  Ok(DecodedSample(sample: Sample(seq: seq_text, at_ms: at_value, mono_ms: mono_value, payload:), cpu: Cpu(shape:, values:), offset:))
}

## Decodes CPU-only frames, rejecting unsupported groups and system records.
export pure decode(frame: Bytes) -> Result[Batch, Error] {
  fail "frame size" if frame.len() < 39 or frame.len() > 65536
  fail "magic" if frame[..4] != b"STB2"
  fail "version" if bytes.unpack_le(frame, 1, offset: 4)? != 2
  fail "unsupported system" if bytes.unpack_le(frame, 1, offset: 5)? != 0
  let count = bytes.unpack_le(frame, 1, offset: 38)?
  fail "sample count" if count < 1 or count > 16
  let host_id = "h_" + hex(frame, 6, 22)?
  let boot = hex(frame, 22, 38)?
  let boot_id = boot[..8] + "-" + boot[8..12] + "-" + boot[12..16] + "-" + boot[16..20] + "-" + boot[20..]
  var samples: List[Sample] = []
  var previous: Cpu? = null
  var offset = 39
  for _ in range(count) {
    let item = sample(frame, offset, previous)?
    samples += [item.sample]
    previous = item.cpu
    offset = item.offset
  }
  fail "trailing bytes" if offset != frame.len()
  Ok(Batch(host_id:, boot_id:, samples:))
}

## Encodes counts and conflicting sequence numbers as an STA2 acknowledgment.
export pure ack(accepted: Int, duplicates: Int, conflicts: List[Str]) -> Result[Bytes, Error] {
  fail "invalid counts" if accepted < 0 or duplicates < 0 or accepted > 16 or duplicates > 16 or conflicts.len() > 16
  fail "invalid total" if accepted + duplicates + conflicts.len() > 16 or accepted + duplicates == 0
  var out = [83, 84, 65, 50, 2] + encoded(U64(hi: 0, lo: accepted)) + encoded(U64(hi: 0, lo: duplicates)) + encoded(U64(hi: 0, lo: conflicts.len()))
  for seq in conflicts { out += encoded(parse_decimal(seq)?) + [3] }
  bytes.from_ints(out)
}
