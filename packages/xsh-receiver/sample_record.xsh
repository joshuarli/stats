##! Canonical metric fields shared by SQLite writers and readers.

## Unsigned cumulative CPU times as decimal strings.
export type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
## Linux load averages in fixed thousandths.
export type Load = {one: Str, five: Str, fifteen: Str}
## Sample data as stored by the receiver.
export type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Cpu?, cpuCount: Int?, uptimeMs: Str?, load: Load?}

## Validate canonical load strings before computing gauges.
export pure valid_load(value: Str) -> Bool {
  rx"^(0|[1-9][0-9]{0,5})\.[0-9]{3}$".matches(value)
}

## Decode a single canonical gauge as a JavaScript-compatible number.
export pure load_number(value: Str) -> Result[Float, Error] {
  fail "invalid load" unless valid_load(value)
  Ok(value as Float)
}
