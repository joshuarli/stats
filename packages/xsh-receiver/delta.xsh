##! CPU sample delta for canonical stored payloads.

type Cpu = {user: Str, system: Str, idle: Str, total: Str, iowait: Str?, steal: Str?}
type Sample = {cpu: Cpu?}

proc decimal_difference(current: Str, previous: Str) -> Result[Str?] {
  if current.byte_len() < previous.byte_len() { return null }
  if current.byte_len() == previous.byte_len() {
    for i in range(current.byte_len()) {
      let a = current[i..i + 1].parse_int()?
      let b = previous[i..i + 1].parse_int()?
      if a < b { return null }
      if a > b { break }
    }
  }
  var result = ""
  var borrow = 0
  for i in range(current.byte_len()) {
    let at = current.byte_len() - i - 1
    let digit = current[at..at + 1].parse_int()?
    var prior = 0
    if i < previous.byte_len() {
      let pos = previous.byte_len() - i - 1
      prior = previous[pos..pos + 1].parse_int()?
    }
    var value = digit - prior - borrow
    borrow = 0
    if value < 0 {
      value += 10
      borrow = 1
    }
    result = f"{value}{result}"
  }
  var first = 0
  for i in range(result.byte_len() - 1) {
    if result[i..i + 1] != "0" { break }
    first += 1
  }
  result[first..]
}

## Compute Node-compatible delta JSON for validated CPU-only payloads and monotonic milliseconds.
export proc compute(previous_json: Str, current_json: Str, previous_mono_ms: Int, current_mono_ms: Int) -> Result[Str, Error] {
  if current_mono_ms <= previous_mono_ms { return """{"intervalMs":0,"disks":{},"nets":{}}""" }
  let elapsed = current_mono_ms - previous_mono_ms
  let before = json.decode(previous_json)?.require(Sample)?
  let after = json.decode(current_json)?.require(Sample)?
  let empty = f"""{{"intervalMs":{elapsed},"disks":{{}},"nets":{{}}}}"""
  if before.cpu == null or after.cpu == null { return empty }
  let old = before.cpu
  let new = after.cpu
  let user = decimal_difference(new.user, old.user)?
  let system = decimal_difference(new.system, old.system)?
  let idle = decimal_difference(new.idle, old.idle)?
  let total = decimal_difference(new.total, old.total)?
  if user == null or system == null or idle == null or total == null { return empty }
  var optional = ""
  if old.iowait != null and new.iowait != null {
    let value = decimal_difference(new.iowait, old.iowait)?
    if value == null { return empty }
    optional += f""",\"iowait\":\"{value}\""""
  }
  if old.steal != null and new.steal != null {
    let value = decimal_difference(new.steal, old.steal)?
    if value == null { return empty }
    optional += f""",\"steal\":\"{value}\""""
  }
  f"""{{"intervalMs":{elapsed},"cpu":{{"user":"{user}","system":"{system}","idle":"{idle}","total":"{total}"{optional}}},"disks":{{}},"nets":{{}}}}"""
}
