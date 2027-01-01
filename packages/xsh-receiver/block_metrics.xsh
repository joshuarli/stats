##! Canonical block latency distributions.
use counters

## One interval's latency histogram in canonical unsigned decimal form.
export type Block = {buckets: List[Str], count: Str, totalUs: Str, minUs: Str, maxUs: Str}
## Numeric history point with Node-compatible percentile bounds.
export type Point = {atMs: Int, count: Float, totalUs: Float, minUs: Float, maxUs: Float, p50Us: Float, p95Us: Float, p99Us: Float}

pure valid_histogram(value: Block, rolled: Bool) -> Result[Bool, Error] {
  return false when value.buckets.len() != 16
  for number in [value.count, value.totalUs, value.minUs, value.maxUs, @value.buckets] {
    if rolled {
      return false unless rx"\A(0|[1-9][0-9]{0,99})\z".matches(number)
    } else { return false unless counters.valid_decimal(number) }
  }
  var remaining = value.count
  for bucket in value.buckets {
    let rest = counters.decimal_difference(remaining, bucket)?
    return false when rest == null
    remaining = rest
  }
  return false when remaining != "0"
  if value.count == "0" { return value.totalUs == "0" and value.minUs == "0" and value.maxUs == "0" }
  return false when counters.decimal_difference(value.maxUs, value.minUs)? == null
  counters.decimal_difference(value.totalUs, value.maxUs)? != null
}

## Validate an individual unsigned-counter histogram.
export pure valid(value: Block) -> Result[Bool, Error] { valid_histogram(value, false) }

## Encode a validated block in canonical object-key order.
export pure encode(value: Block) -> Result[Str, Error] {
  fail "invalid block histogram" unless valid(value)
  json.encode(value)?
}

pure floor_percent(value: Str, percent: Int) -> Result[Str, Error] {
  var carry = 0
  var result = ""
  for i in range(value.byte_len()) {
    let at = value.byte_len() - i - 1
    let digit = value[at..at + 1] as Int * percent + carry
    result = f"{digit % 10}{result}"
    carry = digit / 10
  }
  if carry > 0 { result = f"{carry}{result}" }
  return "0" when result.byte_len() <= 2
  let quotient = result[..result.byte_len() - 2]
  var first = 0
  for i in range(quotient.byte_len() - 1) {
    guard quotient[i..i + 1] == "0" else { break }
    first += 1
  }
  quotient[first..]
}

pure history_point(at_ms: Int, value: Block?, rolled: Bool) -> Result[Point?, Error] {
  return null when value == null
  fail "invalid block histogram" unless valid_histogram(value, rolled)
  return null when value.count == "0"
  let limits = [floor_percent(value.count, 50)?, floor_percent(value.count, 5)?, floor_percent(value.count, 1)?]
  let bounds = [100, 250, 500, 1000, 2500, 5000, 10000, 25000, 50000, 100000, 250000, 500000, 1000000, 2500000, 5000000]
  let max = value.maxUs as Float
  var remaining = value.count
  var p50 = null
  var p95 = null
  var p99 = null
  for i in range(16) {
    let rest = counters.decimal_difference(remaining, value.buckets[i])?
    fail "invalid block histogram" when rest == null
    remaining = rest
    var upper = max
    if i < 15 and bounds[i].float() < max { upper = bounds[i].float() }
    if p50 == null and counters.decimal_difference(limits[0], remaining)? != null { p50 = upper }
    if p95 == null and counters.decimal_difference(limits[1], remaining)? != null { p95 = upper }
    if p99 == null and counters.decimal_difference(limits[2], remaining)? != null { p99 = upper }
  }
  fail "invalid block histogram" if p50 == null or p95 == null or p99 == null
  Ok(Point(atMs: at_ms, count: value.count as Float, totalUs: value.totalUs as Float, minUs: value.minUs as Float, maxUs: max, p50Us: p50, p95Us: p95, p99Us: p99))
}

## Convert an individual block to its history point.
export pure point(at_ms: Int, value: Block?) -> Result[Point?, Error] { history_point(at_ms, value, false) }

## Convert a rollup whose summed histogram counters may exceed u64.
export pure rollup_point(at_ms: Int, value: Block?) -> Result[Point?, Error] { history_point(at_ms, value, true) }
