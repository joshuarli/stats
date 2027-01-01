##! STB2 block latency histograms.
use varint

## Canonical block payload and sample validity at the first unread byte.
export type Decoded = {offset: Int, payload: Str, valid: Bool}

pure le(a: varint.U64, b: varint.U64) -> Bool {
  a.hi < b.hi or (a.hi == b.hi and a.lo <= b.lo)
}

## Decode one block group, keeping semantic rejection separate from framing errors.
export pure decode(data: Bytes, offset: Int) -> Result[Decoded, Error] {
  var cursor = offset
  var sum = varint.U64(hi: 0, lo: 0)
  var overflow = false
  let buckets: List[Str] = collect {
    for _ in range(16) {
      let item = varint.read(data, cursor)?
      cursor = item.offset
      yield f"\"{varint.decimal(item.value)}\""
      if !overflow {
        if let Ok(value) = varint.add(sum, item.value) {
          sum = value
        } else {
          overflow = true
        }
      }
    }
  }
  let count = varint.read(data, cursor)?
  let total = varint.read(data, count.offset)?
  let min = varint.read(data, total.offset)?
  let max = varint.read(data, min.offset)?
  let zero = varint.U64(hi: 0, lo: 0)
  let valid = !overflow and sum == count.value and (if count.value == zero {
    total.value == zero and min.value == zero and max.value == zero
  } else { le(min.value, max.value) and le(max.value, total.value) })
  let values = buckets.join(",")
  let count_text = varint.decimal(count.value)
  let total_text = varint.decimal(total.value)
  let min_text = varint.decimal(min.value)
  let max_text = varint.decimal(max.value)
  let payload = f"""{{"buckets":[{values}],"count":"{count_text}","maxUs":"{max_text}","minUs":"{min_text}","totalUs":"{total_text}"}}"""
  Ok(Decoded(offset: max.offset, payload:, valid:))
}
