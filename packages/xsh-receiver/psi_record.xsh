##! Bounded STB2 pressure metrics decoding.
use varint

## Cumulative totals for one pressure resource.
export type Group = {total: varint.U64, full_total: varint.U64?}
## Previous pressure resources for frame-local deltas.
export type State = {cpu: Group?, memory: Group?, io: Group?}
## Decoded canonical pressure JSON and its semantic validity.
export type Decoded = {offset: Int, state: State, payload: Str, valid: Bool}
type GroupRead = {offset: Int, state: Group, payload: Str, valid: Bool}

pure fixed(value: varint.U64) -> Str {
  var digits = varint.decimal(value)
  if digits.byte_len() < 3 { digits = "000" + digits }
  let split = digits.byte_len() - 2
  var whole = digits[..split]
  while whole.byte_len() > 1 and whole.starts_with("0") { whole = whole[1..] }
  f"{whole}.{digits[split..]}"
}

pure average_valid(value: varint.U64) -> Bool {
  value.hi == 0 and value.lo <= 99999999
}

pure read_group(data: Bytes, offset: Int, previous: Group?) -> Result[GroupRead, Error] {
  fail "truncated psi head" if offset < 0 or offset >= data.len()
  let head = bytes.unpack_le(data, 1, offset:)?
  fail "reserved psi head" if head > 3
  let full = head % 2 == 1
  let delta = head / 2 == 1
  if delta {
    fail "psi delta without predecessor" if previous == null
    fail "psi delta shape mismatch" if previous.full_total != null != full
  }
  let some10 = varint.read(data, offset + 1)?
  let some60 = varint.read(data, some10.offset)?
  let some300 = varint.read(data, some60.offset)?
  let some_total = varint.read(data, some300.offset)?
  var total = some_total.value
  if delta and previous != null { total = varint.add(previous.total, total)? }
  var fields: Map[Str] = {some10: fixed(some10.value), some60: fixed(some60.value), some300: fixed(some300.value), total: varint.decimal(total)}
  var valid = average_valid(some10.value) and average_valid(some60.value) and average_valid(some300.value)
  var cursor = some_total.offset
  var full_total: varint.U64? = null
  if full {
    let full10 = varint.read(data, cursor)?
    let full60 = varint.read(data, full10.offset)?
    let full300 = varint.read(data, full60.offset)?
    let full_count = varint.read(data, full300.offset)?
    var total_full = full_count.value
    if delta and previous != null {
      let before = previous.full_total
      fail "psi delta shape mismatch" if before == null
      total_full = varint.add(before, total_full)?
    }
    full_total = total_full
    fields["full10"] = fixed(full10.value)
    fields["full60"] = fixed(full60.value)
    fields["full300"] = fixed(full300.value)
    fields["fullTotal"] = varint.decimal(total_full)
    valid = valid and average_valid(full10.value) and average_valid(full60.value) and average_valid(full300.value)
    cursor = full_count.offset
  }
  Ok(GroupRead(offset: cursor, state: Group(total:, full_total:), payload: json.encode(fields)?, valid:))
}

## Decode one PSI group; valid is false for a semantic sample rejection.
export pure decode(data: Bytes, offset: Int, previous: State?) -> Result[Decoded, Error] {
  fail "truncated psi mask" if offset < 0 or offset >= data.len()
  let mask = bytes.unpack_le(data, 1, offset:)?
  fail "invalid psi mask" if mask == 0 or mask > 7
  var cursor = offset + 1
  var cpu: Group? = null
  var memory: Group? = null
  var io: Group? = null
  var cpu_payload = null
  var memory_payload = null
  var io_payload = null
  var valid = true
  for index in range(3) {
    if mask / [1, 2, 4][index] % 2 == 1 {
      var before: Group? = null
      if previous != null {
        if index == 0 { before = previous.cpu }
        if index == 1 { before = previous.memory }
        if index == 2 { before = previous.io }
      }
      let found = read_group(data, cursor, before)?
      cursor = found.offset
      valid = valid and found.valid
      if index == 0 { cpu = found.state; cpu_payload = found.payload }
      if index == 1 { memory = found.state; memory_payload = found.payload }
      if index == 2 { io = found.state; io_payload = found.payload }
    }
  }
  let parts = collect {
    yield f"\"cpu\":{cpu_payload}" when cpu_payload != null
    yield f"\"io\":{io_payload}" when io_payload != null
    yield f"\"memory\":{memory_payload}" when memory_payload != null
  }
  Ok(Decoded(offset: cursor, state: State(cpu:, memory:, io:), payload: "{" + parts.join(",") + "}", valid:))
}
