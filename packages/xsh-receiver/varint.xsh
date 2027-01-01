##! STB2 unsigned integers.
use frame_error

## Unsigned 64-bit value in two base-2³² limbs.
export type U64 = {hi: Int, lo: Int}
## Value and the next unread byte in the frame.
export type Read = {value: U64, offset: Int}

## Render a counter without converting through a signed integer.
export pure decimal(v: U64) -> Str {
  var hi = v.hi
  var lo = v.lo
  var out = ""
  loop {
    let qhi = hi / 10
    let combined = hi % 10 * 4294967296 + lo
    let digit = combined % 10
    out = f"{digit}" + out
    hi = qhi
    lo = combined / 10
    break when hi == 0 and lo == 0
  }
  out
}

## Add a delta to a counter, rejecting overflow beyond the wire range.
export pure add(a: U64, b: U64, field = "counter") -> Result[U64, Error] {
  let low = a.lo + b.lo
  let high = a.hi + b.hi + low / 4294967296
  return Err(frame_error.FrameError.InvalidFrame(f"{field} delta overflows u64")) if high > 4294967295
  Ok(U64(hi: high, lo: low % 4294967296))
}

## Read one canonical unsigned LEB128 integer starting at a byte offset.
export pure read(data: Bytes, start: Int, field = "varint") -> Result[Read, Error] {
  fail "invalid varint offset" if start < 0
  var hi = 0
  var lo = 0
  for i in range(10) {
    return Err(frame_error.FrameError.InvalidFrame(f"{field} is truncated")) if i >= data.len() - start
    let b = bytes.unpack_le(data, 1, offset: start + i)?
    return Err(frame_error.FrameError.InvalidFrame(f"{field} exceeds u64")) if i == 9 and b > 1
    let part = b % 128
    if i < 4 { lo += part * [1, 128, 16384, 2097152][i] }
    if i == 4 {
      lo += part % 16 * 268435456
      hi += part / 16
    }
    if i > 4 { hi += part * [8, 1024, 131072, 16777216, 2147483648][i - 5] }
    if b < 128 {
      return Err(frame_error.FrameError.InvalidFrame(f"{field} is not a canonical varint")) if i > 0 and b == 0
      return Ok(Read(U64(hi:, lo:), start + i + 1))
    }
  }
  Err(frame_error.FrameError.InvalidFrame(f"{field} is an overlong varint"))
}
