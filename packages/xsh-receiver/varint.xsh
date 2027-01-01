##! STB2 unsigned integers.
## Unsigned 64-bit value in two base-2³² limbs.
export type U64 = {hi: Int, lo: Int}
## Value and the next unread byte in the frame.
export type Read = {value: U64, offset: Int}

## Read one canonical unsigned LEB128 integer starting at a byte offset.
export pure read(data: Bytes, start: Int) -> Result[Read, Error] {
  fail "invalid varint offset" if start < 0 or start >= data.len()
  var hi = 0
  var lo = 0
  for i in range(10) {
    fail "truncated" if i >= data.len() - start
    let b = bytes.unpack_le(data, 1, offset: start + i)?
    fail "varint exceeds u64" if i == 9 and b > 1
    let part = b % 128
    if i < 4 { lo += part * [1, 128, 16384, 2097152][i] }
    if i == 4 {
      lo += part % 16 * 268435456
      hi += part / 16
    }
    if i > 4 { hi += part * [8, 1024, 131072, 16777216, 2147483648][i - 5] }
    if b < 128 {
      fail "non-canonical varint" if i > 0 and b == 0
      return Ok(Read(U64(hi:, lo:), start + i + 1))
    }
  }
  fail "varint is too long"
}
