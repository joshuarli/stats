##! Accumulate GPU and energy intervals in one minute bucket.
use counters
use energy_metrics
use linux_rollup
use sample_record

type Power = {cpu: Str?, cpu_covered: Int, battery_sum: Str?, battery_count: Str?, gpu: Str?, gpu_covered: Int, system_sum: Str?, system_count: Str?}
## GPU and power totals accumulated in a minute.
export type State = {gpu: energy_metrics.Gpu?, power: Power?}

## Start an empty energy accumulator.
export pure empty() -> State { State(gpu: null, power: null) }

pure sum(prior: Str?, value: Str?) -> Result[Str?, Error] {
  return prior when value == null
  counters.add(prior ?? "0", value)?
}

## Validate and accumulate the sample and its interval counters.
export pure advance(state: State, sample: sample_record.Sample, raw: Record, gpu_delta: energy_metrics.Gpu?, power_delta: energy_metrics.Power?, delta_fields: Record, interval: Int) -> Result[State, Error] {
  fail "invalid GPU sample" if "gpu" in raw and sample.gpu == null
  if sample.gpu != null { fail "invalid GPU sample" unless energy_metrics.valid_gpu(sample.gpu, raw.get("gpu")?.require(Record)?) }
  fail "invalid power sample" if "power" in raw and sample.power == null
  if sample.power != null { fail "invalid power sample" unless energy_metrics.valid_power(sample.power, raw.get("power")?.require(Record)?) }
  fail "invalid GPU delta" if "gpu" in delta_fields and gpu_delta == null
  fail "invalid power delta" if "power" in delta_fields and power_delta == null
  var gpu = state.gpu
  if gpu_delta != null {
    fail "invalid GPU delta" unless energy_metrics.valid_gpu(gpu_delta, delta_fields.get("gpu")?.require(Record)?)
    if gpu == null { gpu = gpu_delta } else { gpu = energy_metrics.Gpu(active: counters.add(gpu.active, gpu_delta.active)?, total: counters.add(gpu.total, gpu_delta.total)?) }
  }
  var power = state.power
  if power_delta != null {
    fail "invalid power delta" unless energy_metrics.valid_power(power_delta, delta_fields.get("power")?.require(Record)?)
    let old = power ?? Power(cpu: null, cpu_covered: 0, battery_sum: null, battery_count: null, gpu: null, gpu_covered: 0, system_sum: null, system_count: null)
    let cpu_covered = linux_rollup.js_add(old.cpu_covered, if power_delta.cpuNj == null { 0 } else { interval })
    let gpu_covered = linux_rollup.js_add(old.gpu_covered, if power_delta.gpuNj == null { 0 } else { interval })
    power = Power(cpu: sum(old.cpu, power_delta.cpuNj)?, cpu_covered:, battery_sum: sum(old.battery_sum, power_delta.batteryMwSum)?, battery_count: sum(old.battery_count, power_delta.batteryReadings)?, gpu: sum(old.gpu, power_delta.gpuNj)?, gpu_covered:, system_sum: sum(old.system_sum, power_delta.systemMwSum)?, system_count: sum(old.system_count, power_delta.systemReadings)?)
  }
  Ok(State(gpu:, power:))
}

## Render GPU and power totals in Node's rollup field order.
export pure render(state: State) -> Str {
  var result = ""
  if state.gpu != null { result += f""",\"gpu\":{{\"active\":\"{state.gpu.active}\",\"total\":\"{state.gpu.total}\"}}""" }
  if state.power != null {
    let power = state.power
    var fields = []
    if power.cpu != null { fields += [f"""\"cpuNj\":\"{power.cpu}\",\"cpuCoveredMs\":{linux_rollup.js_int(power.cpu_covered)}"""] }
    if power.battery_sum != null and power.battery_count != null { fields += [f"""\"batteryMwSum\":\"{power.battery_sum}\",\"batteryReadings\":\"{power.battery_count}\""""] }
    if power.gpu != null { fields += [f"""\"gpuNj\":\"{power.gpu}\",\"gpuCoveredMs\":{linux_rollup.js_int(power.gpu_covered)}"""] }
    if power.system_sum != null and power.system_count != null { fields += [f"""\"systemMwSum\":\"{power.system_sum}\",\"systemReadings\":\"{power.system_count}\""""] }
    result += ",\"power\":{" + fields.join(",") + "}"
  }
  result
}
