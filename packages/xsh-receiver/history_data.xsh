##! Inputs for host history projections from one SQLite window.

## A stored sample and the corresponding decoded counter changes.
export type Row = {at_ms: Int, delta: Str, payload: Str}

## The stored rows at the resolution selected by the request.
export enum Source { Raw(List[Row]), Rolled(List[Str]) }

## A device observation in schema order, with the timestamp stored separately.
export type Point = {id: Str, name: Str?, at_ms: Int, values: List[Float?]}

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
