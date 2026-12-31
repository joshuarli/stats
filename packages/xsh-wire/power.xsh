##! Processor energy from powercap and battery discharge from power_supply.
use batch
use files

## Energy counter of one processor package, in microjoules.
export type Package = {name: Str, energy: Int, range: Int}
## What the power group carries from one sample to the next.
export type State = {packages: List[Package], cpu_nj: Int, batteries: List[Str], milliwatts: Int, readings: Int}
type Discharge = {batteries: List[Str], milliwatts: Int}
## The power group of one sample, null when nothing could be measured, and the state for the next.
export type Reading = {power: batch.Power?, state: State}

## The state before the first sample.
export const NONE = State(packages: [], cpu_nj: 0, batteries: [], milliwatts: 0, readings: 0)

proc packages(root: Path) [fs] -> List[Package] {
  var found: List[Package] = []
  var labels: List[Str] = []
  for zone in files.names(root) ?? [] {
    if zone.split(":").len() == 2 {
      let label = files.text(fp"{root}/{zone}/name", 64)
      return [] when label == null
      if label.starts_with("package-") {
        let energy = files.value(fp"{root}/{zone}/energy_uj")
        let range = files.value(fp"{root}/{zone}/max_energy_range_uj")
        return [] when label in labels or energy == null or range == null
        return [] when range == 0 or energy >= range
        labels += [label]
        found += [Package(name: zone, energy:, range:)]
      }
    }
  }
  found |> sort-by .name
}

proc discharge(root: Path) [fs] -> Discharge? {
  var milliwatts = 0
  var batteries: List[Str] = []
  for supply in files.names(root) ?? [] {
    let kind = files.text(fp"{root}/{supply}/type", 64)
    return null when kind == null
    if kind.trim() == "Battery" {
      let status = files.text(fp"{root}/{supply}/status", 64)
      return null when status == null
      if status.trim() == "Discharging" {
        let power = files.value(fp"{root}/{supply}/power_now")
        let current = files.value(fp"{root}/{supply}/current_now")
        let voltage = files.value(fp"{root}/{supply}/voltage_now")
        if power != null {
          milliwatts += power / 1000
        } else {
          return null when current == null or voltage == null or (fp"{root}/{supply}/power_now".exists() ?? true)
          milliwatts += current / 1000 * voltage / 1000000
        }
        batteries += [supply]
      }
    }
  }
  if batteries.is_empty() { null } else { Discharge(batteries: batteries |> sort(), milliwatts:) }
}

# Energy since the first reading. A counter that wraps or a changed set of packages starts again.
pure energy(state: State, now: List[Package]) -> Int? {
  return null when now.is_empty()
  return 0 when state.packages.is_empty()
  return null when now.len() != state.packages.len()
  var total = state.cpu_nj
  for i in range(now.len()) {
    let before = state.packages[i]
    return null when now[i].name != before.name or now[i].range != before.range or now[i].energy < before.energy
    total += (now[i].energy - before.energy) * 1000
  }
  total
}

## Reads the energy used since the first reading, and the discharge summed since the batteries last changed.
export proc measure(state: State, powercap: Path, supplies: Path) [fs] -> Reading {
  let now = packages(powercap)
  let cpu_nj = energy(state, now)
  let drawn = discharge(supplies)
  let same = drawn != null and drawn.batteries == state.batteries
  let readings = if drawn == null { 0 } else if same { state.readings + 1 } else { 1 }
  let milliwatts = (if drawn == null { 0 } else { drawn.milliwatts }) + (if same { state.milliwatts } else { 0 })
  let next = State(packages: now, cpu_nj: cpu_nj ?? 0, batteries: if drawn == null { [] } else { drawn.batteries }, milliwatts:, readings:)
  if cpu_nj == null and readings < 2 { return Reading(power: null, state: next) }
  let summed = readings > 1
  Reading(state: next, power: batch.Power(
    cpuNj: cpu_nj, batteryMwSum: if summed { milliwatts } else { null }, batteryReadings: if summed { readings } else { null },
    gpuNj: null, systemMwSum: null, systemReadings: null,
  ))
}
