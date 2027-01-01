##! Canonical metric fields shared by SQLite writers and readers.

## Unsigned cumulative CPU times as decimal strings.
export type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
## Linux load averages in fixed thousandths.
export type Load = {one: Str, five: Str, fifteen: Str}
## Memory counters and optional swap activity for one sample.
export type Memory = {total: Str, available: Str, swapTotal: Str, swapFree: Str, swapIn: Str?, swapOut: Str?, pressure: Str?}
## Sample data as stored by the receiver.
export type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Cpu?, cpuCount: Int?, uptimeMs: Str?, load: Load?, mem: Memory?}

## Check the canonical unsigned decimal counters used by the Node receiver.
export pure valid_decimal(value: Str) -> Bool {
  rx"\A(0|[1-9][0-9]{0,19})\z".matches(value) and (value.byte_len() < 20 or value <= "18446744073709551615")
}

## Validate raw optional keys alongside the decoded memory record.
export pure valid_memory(value: Memory, fields: Record) -> Bool {
  for counter in [value.total, value.available, value.swapTotal, value.swapFree] {
    return false when !valid_decimal(counter)
  }
  let has_swap = "swapIn" in fields
  return false when has_swap != "swapOut" in fields
  if has_swap {
    return false when value.swapIn == null or value.swapOut == null
    return false when !valid_decimal(value.swapIn) or !valid_decimal(value.swapOut)
  }
  return false when "pressure" in fields and value.pressure == null
  value.pressure == null or value.pressure in ["normal", "warn", "critical"]
}

## Validate canonical load strings before computing gauges.
export pure valid_load(value: Str) -> Bool {
  rx"^(0|[1-9][0-9]{0,5})\.[0-9]{3}$".matches(value)
}

## Decode a single canonical gauge as a JavaScript-compatible number.
export pure load_number(value: Str) -> Result[Float, Error] {
  fail "invalid load" unless valid_load(value)
  Ok(value as Float)
}
