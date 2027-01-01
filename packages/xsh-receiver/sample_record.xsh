##! Canonical metric fields shared by SQLite writers and readers.
use block_metrics
use counters
use disk_metrics
use energy_metrics
use filesystem_metrics
use group_mask
use net_metrics
use psi_metrics
use service_metrics

## Unsigned cumulative CPU times as decimal strings.
export type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
## Linux load averages in fixed thousandths.
export type Load = {one: Str, five: Str, fifteen: Str}
## Memory counters and optional swap activity for one sample.
export type Memory = {total: Str, available: Str, swapTotal: Str, swapFree: Str, swapIn: Str?, swapOut: Str?, pressure: Str?}
## Swap activity since the previous sample within this boot.
export type Swap = {swapIn: Str, swapOut: Str}

## Accept both unsigned counters together.
export pure valid_swap(value: Swap) -> Bool {
  counters.valid_decimal(value.swapIn) and counters.valid_decimal(value.swapOut)
}

## Sample data as stored by the receiver.
export type Sample = {
  seq: Str, atMs: Str, monoMs: Str, cpu: Cpu?, cpuCount: Int?, uptimeMs: Str?, load: Load?, mem: Memory?,
  disks: List[disk_metrics.Disk]?, nets: List[net_metrics.Net]?, psi: psi_metrics.Psi?,
  filesystems: List[filesystem_metrics.Filesystem]?, block: block_metrics.Block?,
  gpu: energy_metrics.Gpu?, power: energy_metrics.Power?, services: List[service_metrics.Service]?,
  unavailable: List[group_mask.Group]?,
}

## Require at least one observed group and disallow overlap with unavailable groups.
export pure valid_groups(value: Sample, fields: Record) -> Bool {
  if value.cpu == null and value.uptimeMs == null and value.load == null and value.mem == null and value.disks == null
    and value.nets == null and value.psi == null and value.filesystems == null and value.block == null
    and value.gpu == null and value.power == null and value.services == null { return false }
  if value.unavailable != null {
    return false unless group_mask.valid(value.unavailable)
    for group in value.unavailable {
      let key = if group == .Uptime { "uptimeMs" } else { f"{group}" }
      return false when key in fields
    }
  } else if "unavailable" in fields {
    return false
  }
  true
}

## Validate raw optional keys alongside the decoded memory record.
export pure valid_memory(value: Memory, fields: Record) -> Bool {
  for counter in [value.total, value.available, value.swapTotal, value.swapFree] {
    return false when !counters.valid_decimal(counter)
  }
  let has_swap = "swapIn" in fields
  return false when has_swap != "swapOut" in fields
  if has_swap {
    return false when value.swapIn == null or value.swapOut == null
    return false when !counters.valid_decimal(value.swapIn) or !counters.valid_decimal(value.swapOut)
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
