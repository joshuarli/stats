##! GPU and power fields in summary history.
use energy_metrics

## Columns in the binary history schema order.
export pure names() -> List[Str] {
  ["gpu", "gpu.busyPct", "power", "power.gpuWatts", "power.systemWatts", "power.cpuWatts", "power.batteryWatts"]
}

pure watts(value: Str?, denominator: Float, divisor: Float) -> Float? {
  return null when value == null or denominator <= 0.0
  value as Float / denominator / divisor
}

## Project interval deltas into optional Node summary values.
export pure point(gpu: energy_metrics.Gpu?, power: energy_metrics.Power?, interval: Int) -> List[Float?] {
  var busy = null
  if gpu != null and gpu.total as Float > 0.0 { busy = gpu.active as Float / gpu.total as Float * 100.0 }
  var gpu_watts = null
  var system_watts = null
  var cpu_watts = null
  var battery_watts = null
  if power != null {
    gpu_watts = watts(power.gpuNj, interval.float(), 1000000.0)
    cpu_watts = watts(power.cpuNj, interval.float(), 1000000.0)
    if power.systemReadings != null { system_watts = watts(power.systemMwSum, power.systemReadings as Float, 1000.0) }
    if power.batteryReadings != null { battery_watts = watts(power.batteryMwSum, power.batteryReadings as Float, 1000.0) }
  }
  let present = gpu_watts != null or system_watts != null or cpu_watts != null or battery_watts != null
  [if busy == null { null } else { 1.0 }, busy, if present { 1.0 } else { null }, gpu_watts, system_watts, cpu_watts, battery_watts]
}
