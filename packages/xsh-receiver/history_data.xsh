##! Inputs for host history projections from one SQLite window.

## A stored sample and the corresponding decoded counter changes.
export type Row = {at_ms: Int, delta: Str, payload: Str}

## The stored rows at the resolution selected by the request.
export enum Source { Raw(List[Row]), Rolled(List[Str]) }

## A device observation in schema order, with the timestamp stored separately.
export type Point = {id: Str, name: Str?, at_ms: Int, values: List[Float?]}

## Rollups sum unsigned counters and can exceed 64 bits before conversion to a rate.
export pure counter(value: Str) -> Result[Float, Error] {
  fail "invalid rollup counter" unless rx"\A(0|[1-9][0-9]*)\z".matches(value)
  let number = value as Float
  fail "rollup counter out of range" if number > 1e100
  Ok(number)
}

## Scale a raw or rolled device counter by its coverage in milliseconds.
export pure rate(value: Str?, coverage: Float, multiplier = 1.0) -> Result[Float, Error] {
  return Ok(0.0) when value == null
  let number = counter(value)?
  if coverage <= 0.0 { Ok(0.0) } else { Ok(number * multiplier * 1000.0 / coverage) }
}

## Match the 900 point limit per history series.
export pure stride(count: Int) -> Int {
  if count <= 900 { 1 } else { (count + 899) / 900 }
}

## Apply the Stats frame's three-decimal rounding to nonintegral values.
export pure round_value(value: Float) -> Float {
  return value when value >= 4503599627370496.0 or value <= -4503599627370496.0
  return value when value == value.floor().float()
  (value * 1000.0 + 0.5).floor().float() / 1000.0
}

## Preserve missing device and summary values in the validity mask.
export pure rounded(value: Float?) -> Float? {
  if value == null { null } else { round_value(value) }
}
