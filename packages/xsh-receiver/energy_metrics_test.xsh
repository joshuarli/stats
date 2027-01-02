use energy_metrics

type DeltaCase = {previous: Str, current: Str, expected: Str}
type ValidationCase = {kind: Str, input: Str, expected: Str}

test gpu_and_power_validation_matches_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/energy_metrics_test/validation.json".read_text()?)?.require(List[ValidationCase])?
  for item in cases {
    let raw = json.decode(item.input)?
    let fields = raw.require(Record)?
    let actual = if item.kind == "gpu" {
      if let Ok(value) = raw.require_exact(energy_metrics.Gpu) {
        if energy_metrics.valid_gpu(value, fields) { energy_metrics.gpu_json(value)? } else { "invalid" }
      } else { "invalid" }
    } else {
      if let Ok(value) = raw.require_exact(energy_metrics.Power) {
        if energy_metrics.valid_power(value, fields) { energy_metrics.power_json(value)? } else { "invalid" }
      } else { "invalid" }
    }
    assert actual == item.expected
  }
}

test gpu_and_power_deltas_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/energy_metrics_test/deltas.json".read_text()?)?.require(List[DeltaCase])?
  assert cases.len() > 15
  for item in cases {
    let old = json.decode(item.previous)?.require(Sample)?
    let new = json.decode(item.current)?.require(Sample)?
    let gpu = energy_metrics.gpu_delta(old.gpu, new.gpu)?
    let power = energy_metrics.power_delta(old.power, new.power)?
    let gpu_text = if gpu == null { "" } else { f"\"gpu\":{energy_metrics.gpu_json(gpu)?}" }
    let power_text = if power == null { "" } else { f"\"power\":{energy_metrics.power_delta_json(power)?}" }
    let comma = if gpu != null and power != null { "," } else { "" }
    assert f"{{{gpu_text}{comma}{power_text}}}" == item.expected
  }
}

type Sample = {gpu: energy_metrics.Gpu?, power: energy_metrics.Power?}

test malformed_energy_fails_closed [error] {
  let gpu = energy_metrics.Gpu(active: "1", total: "2")
  assert energy_metrics.valid_gpu(gpu, {active: "1", total: "2"})
  assert !energy_metrics.valid_gpu(gpu, {active: "1", total: "2", extra: true})
  assert energy_metrics.gpu_delta(null, gpu)? == null
  assert energy_metrics.gpu_delta(gpu, null)? == null
  let bad_gpu = energy_metrics.Gpu(active: "18446744073709551616", total: "1")
  assert !energy_metrics.valid_gpu(bad_gpu, {active: bad_gpu.active, total: "1"})
  assert energy_metrics.gpu_delta(null, bad_gpu) is Err(_)

  let power = energy_metrics.Power(cpuNj: "0", batteryMwSum: null, batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert energy_metrics.valid_power(power, {cpuNj: "0"})
  assert !energy_metrics.valid_power(power, {cpuNj: "0", gpuNj: null})
  assert !energy_metrics.valid_power(power, {cpuNj: "0", extra: "0"})
  assert energy_metrics.power_delta(null, power)? == null
  assert energy_metrics.power_delta(power, null)? == null
  let broken = energy_metrics.Power(cpuNj: null, batteryMwSum: "1", batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert !energy_metrics.valid_power(broken, {batteryMwSum: "1"})
  assert energy_metrics.power_delta(null, broken) is Err(_)
  assert energy_metrics.power_json(broken) is Err(_)
  let empty = energy_metrics.Power(cpuNj: null, batteryMwSum: null, batteryReadings: null, gpuNj: null, systemMwSum: null, systemReadings: null)
  assert !energy_metrics.valid_power(empty, {})
}
