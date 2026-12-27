##! STA2 acknowledgment codec. Sequence numbers are canonical decimal u64 strings.

## Protocol rejection reasons.
export enum RejectionCode { InvalidSample, TooOld, Conflict }
## A rejected sample and its protocol code.
export type Rejection = {seq: Str, code: RejectionCode}
## The counts and rejected samples in an acknowledgment.
export type Ack = {accepted: Int, duplicates: Int, rejected: List[Rejection]}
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

## Encodes a canonical decimal u64.
export pure encode_unsigned(value: Str) -> Result[List[Int], Error] {
  Ok(encoded(parse_decimal(value)?))
}

## Encodes a nonnegative counter difference, or returns null after a reset.
export pure encode_difference(value: Str, base: Str) -> Result[List[Int]?, Error] {
  let n = parse_decimal(value)?
  let previous = parse_decimal(base)?
  return Ok(null) if n.hi < previous.hi or (n.hi == previous.hi and n.lo < previous.lo)
  let borrow = if n.lo < previous.lo { 1 } else { 0 }
  let diff = U64(hi: n.hi - previous.hi - borrow, lo: n.lo - previous.lo + borrow * 4294967296)
  Ok(encoded(diff))
}

## Encodes a valid acknowledgment as STA2 bytes.
export pure encode(ack: Ack) -> Result[Bytes, Error] {
  fail "invalid counts" if ack.accepted < 0 or ack.duplicates < 0 or ack.rejected.len() > 16
  var out = [83, 84, 65, 50, 2]
  for n in [ack.accepted, ack.duplicates, ack.rejected.len()] {
    out += encoded(U64(hi: n / 4294967296, lo: n % 4294967296))
  }
  for r in ack.rejected {
    out += encoded(parse_decimal(r.seq)?)
    let code = match r.code { InvalidSample => 1, TooOld => 2, Conflict => 3 }
    out += [code]
  }
  bytes.from_ints(out)
}

## Decodes and validates an entire acknowledgment against the sent sequence multiset.
export pure decode(data: Bytes, sent: List[Str]) -> Result[Ack, Error] {
  fail "body exceeds its bound" if data.len() > 512
  fail "magic" if data.len() < 5 or data[..4] != b"STA2"
  fail "version" if bytes.unpack_le(data, 1, offset: 4)? != 2
  let a = varint(data, 5)?
  let d = varint(data, a.offset)?
  let c = varint(data, d.offset)?
  fail "too many rejections" if c.value.hi != 0 or c.value.lo > 16
  let low = a.value.lo + d.value.lo + c.value.lo
  let high = a.value.hi + d.value.hi + low / 4294967296
  fail "counts overflow" if high > 4294967295
  fail "counts do not cover the batch" if high != 0 or low != sent.len()
  fail "a success acknowledgment delivered nothing" if a.value.lo == 0 and d.value.lo == 0
  var remaining: Map[Int] = {}
  for seq in sent {
    let key = decimal(parse_decimal(seq)?)
    remaining[key] = (remaining.get(key) ?? 0) + 1
  }
  var offset = c.offset
  var rejected: List[Rejection] = []
  for _ in range(c.value.lo) {
    let value = varint(data, offset)?
    offset = value.offset
    fail "truncated" if offset >= data.len()
    let code = bytes.unpack_le(data, 1, offset: offset)?
    offset += 1
    fail "unknown rejection code" if code < 1 or code > 3
    let name: RejectionCode = if code == 1 { .InvalidSample } else if code == 2 { .TooOld } else { .Conflict }
    let seq = decimal(value.value)
    let count = remaining.get(seq) ?? 0
    fail "rejection names a sample the batch did not carry" if count == 0
    remaining[seq] = count - 1
    rejected += [Rejection(seq:, code: name)]
  }
  fail "trailing bytes" if offset != data.len()
  Ok(Ack(accepted: a.value.lo, duplicates: d.value.lo, rejected:))
}
