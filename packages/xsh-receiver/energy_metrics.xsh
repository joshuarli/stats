##! Canonical GPU and power counters and their interval deltas.
use counters

## A sampled GPU's cumulative activity and total time.
export type Gpu = {active: Str, total: Str}

## Cumulative energy counters and paired power readings in a sample.
export type Power = {cpuNj: Str?, batteryMwSum: Str?, batteryReadings: Str?, gpuNj: Str?, systemMwSum: Str?, systemReadings: Str?}

pure gpu_values_valid(value: Gpu) -> Bool {
  counters.valid_decimal(value.active) and counters.valid_decimal(value.total)
}

pure power_values_valid(value: Power) -> Bool {
  return false when (value.batteryMwSum == null) != (value.batteryReadings == null)
  return false when (value.systemMwSum == null) != (value.systemReadings == null)
  let values = [value.cpuNj, value.batteryMwSum, value.batteryReadings, value.gpuNj, value.systemMwSum, value.systemReadings]
  var present = false
  for item in values {
    if item != null {
      return false unless counters.valid_decimal(item)
      present = true
    }
  }
  present
}

## Validate a decoded GPU and its original fields.
export pure valid_gpu(value: Gpu, fields: Record) -> Bool {
  gpu_values_valid(value) and "active" in fields and "total" in fields and fields.keys().len() == 2
}

## Validate a decoded power sample, including omissions and explicit nulls.
export pure valid_power(value: Power, fields: Record) -> Bool {
  return false unless power_values_valid(value)
  let names = ["cpuNj", "batteryMwSum", "batteryReadings", "gpuNj", "systemMwSum", "systemReadings"]
  let values = [value.cpuNj, value.batteryMwSum, value.batteryReadings, value.gpuNj, value.systemMwSum, value.systemReadings]
  for key in fields.keys() { return false when key not in names }
  for index in range(names.len()) {
    return false when (names[index] in fields) != (values[index] != null)
  }
  true
}

## Render GPU counters in Node's stored and delta JSON order.
export pure gpu_json(value: Gpu) -> Result[Str, Error] {
  fail "invalid GPU counters" unless gpu_values_valid(value)
  json.encode(value)
}

pure power_fields(value: Power) -> Map[Str] {
  var fields: Map[Str] = {}
  if value.cpuNj != null { fields["cpuNj"] = value.cpuNj }
  if value.batteryMwSum != null { fields["batteryMwSum"] = value.batteryMwSum }
  if value.batteryReadings != null { fields["batteryReadings"] = value.batteryReadings }
  if value.gpuNj != null { fields["gpuNj"] = value.gpuNj }
  if value.systemMwSum != null { fields["systemMwSum"] = value.systemMwSum }
  if value.systemReadings != null { fields["systemReadings"] = value.systemReadings }
  fields
}

## Render power counters in Node's canonical stored JSON order.
export pure power_json(value: Power) -> Result[Str, Error] {
  fail "invalid power counters" unless power_values_valid(value)
  json.encode(power_fields(value))
}

## Render an interval's power counters in Node's delta JSON order.
export pure power_delta_json(value: Power) -> Result[Str, Error] {
  fail "invalid power counters" unless power_values_valid(value)
  let fields = power_fields(value)
  let order = ["cpuNj", "batteryMwSum", "batteryReadings", "gpuNj", "systemMwSum", "systemReadings"]
  let entries = [f"\"{key}\":\"{fields.get(key)?}\"" for key in order if key in fields]
  "{" + entries.join(",") + "}"
}

pure difference(previous: Str?, current: Str?) -> Result[Str?, Error] {
  if previous == null or current == null { null } else { counters.decimal_difference(current, previous)? }
}

## Compute a GPU interval, or null when a group is absent or resets.
export pure gpu_delta(previous: Gpu?, current: Gpu?) -> Result[Gpu?, Error] {
  if previous != null { fail "invalid previous GPU counters" unless gpu_values_valid(previous) }
  if current != null { fail "invalid current GPU counters" unless gpu_values_valid(current) }
  return null when previous == null or current == null
  let active = counters.decimal_difference(current.active, previous.active)?
  let total = counters.decimal_difference(current.total, previous.total)?
  return null when active == null or total == null
  Gpu(active:, total:)
}

## Compute independent power intervals, omitting reset or missing groups.
export pure power_delta(previous: Power?, current: Power?) -> Result[Power?, Error] {
  if previous != null { fail "invalid previous power counters" unless power_values_valid(previous) }
  if current != null { fail "invalid current power counters" unless power_values_valid(current) }
  return null when previous == null or current == null
  let cpu = difference(previous.cpuNj, current.cpuNj)?
  let gpu = difference(previous.gpuNj, current.gpuNj)?
  let battery_sum = difference(previous.batteryMwSum, current.batteryMwSum)?
  let battery_count = difference(previous.batteryReadings, current.batteryReadings)?
  let system_sum = difference(previous.systemMwSum, current.systemMwSum)?
  let system_count = difference(previous.systemReadings, current.systemReadings)?
  let battery = battery_sum != null and battery_count != null
  let system = system_sum != null and system_count != null
  return null when cpu == null and gpu == null and !battery and !system
  Power(cpuNj: cpu, batteryMwSum: if battery { battery_sum } else { null }, batteryReadings: if battery { battery_count } else { null },
    gpuNj: gpu, systemMwSum: if system { system_sum } else { null }, systemReadings: if system { system_count } else { null })
}
