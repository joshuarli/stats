##! CPU, swap and device deltas for canonical stored payloads.
use counters
use disk_metrics
use net_metrics
use sample_record

type Memory = {swapIn: Str?, swapOut: Str?}
type Sample = {cpu: sample_record.Cpu?, mem: Memory?, disks: List[disk_metrics.Disk]?, nets: List[net_metrics.Net]?}

proc cpu_delta(old: sample_record.Cpu?, new: sample_record.Cpu?) -> Result[Str?] {
  return null when old == null or new == null
  let user = counters.decimal_difference(new.user, old.user)?
  let system = counters.decimal_difference(new.system, old.system)?
  let idle = counters.decimal_difference(new.idle, old.idle)?
  let total = counters.decimal_difference(new.total, old.total)?
  return null when user == null or system == null or idle == null or total == null
  var optional = ""
  if old.iowait != null and new.iowait != null {
    let value = counters.decimal_difference(new.iowait, old.iowait)?
    return null when value == null
    optional += f""",\"iowait\":\"{value}\""""
  }
  if old.steal != null and new.steal != null {
    let value = counters.decimal_difference(new.steal, old.steal)?
    return null when value == null
    optional += f""",\"steal\":\"{value}\""""
  }
  f"""{{"user":"{user}","system":"{system}","idle":"{idle}","total":"{total}"{optional}}}"""
}

proc swap_delta(old: Memory?, new: Memory?) -> Result[Str?] {
  return null when old == null or new == null
  return null when old.swapIn == null or old.swapOut == null or new.swapIn == null or new.swapOut == null
  let swap_in = counters.decimal_difference(new.swapIn, old.swapIn)?
  let swap_out = counters.decimal_difference(new.swapOut, old.swapOut)?
  return null when swap_in == null or swap_out == null
  f"""{{"swapIn":"{swap_in}","swapOut":"{swap_out}"}}"""
}

## Compute Node-compatible delta JSON for validated samples and monotonic milliseconds.
export proc compute(previous_json: Str, current_json: Str, previous_mono_ms: Int, current_mono_ms: Int) -> Result[Str, Error] {
  guard current_mono_ms > previous_mono_ms else { return """{"intervalMs":0,"disks":{},"nets":{}}""" }
  let elapsed = current_mono_ms - previous_mono_ms
  let before = json.decode(previous_json)?.require(Sample)?
  let after = json.decode(current_json)?.require(Sample)?
  let cpu = cpu_delta(before.cpu, after.cpu)?
  let swap = swap_delta(before.mem, after.mem)?
  let disks = disk_metrics.delta(before.disks, after.disks)?
  let nets = net_metrics.compute(before.nets, after.nets)?
  let cpu_text = if cpu == null { "" } else { f""",\"cpu\":{cpu}""" }
  let swap_text = if swap == null { "" } else { f""",\"swap\":{swap}""" }
  f"""{{"intervalMs":{elapsed}{cpu_text}{swap_text},"disks":{disks},"nets":{nets}}}"""
}
