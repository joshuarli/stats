##! Canonical service samples and per-service interval deltas.
use counters

## One measured or unavailable service in a stored sample.
export type Service = {
  name: Str, unavailable: Bool?, cpuUsec: Str?, memoryCurrent: Str?, memoryPeak: Str?,
  ioReadBytes: Str?, ioWriteBytes: Str?, ioReads: Str?, ioWrites: Str?,
}

pure valid_list(values: List[Service]) -> Bool {
  return false when values.len() > 16
  var seen = []
  for item in values {
    return false unless rx"\A[a-z][a-z0-9-]{0,31}\z".matches(item.name)
    return false when item.name in seen
    seen += [item.name]
    if item.unavailable != null {
      return false unless item.unavailable
      return false when item.cpuUsec != null or item.memoryCurrent != null or item.memoryPeak != null or item.ioReadBytes != null or item.ioWriteBytes != null or item.ioReads != null or item.ioWrites != null
    } else {
      return false when item.cpuUsec == null
      return false when item.memoryPeak != null and item.memoryCurrent == null
      let io = [item.ioReadBytes, item.ioWriteBytes, item.ioReads, item.ioWrites]
      let present = [number for number in io if number != null]
      return false when !present.is_empty() and present.len() != 4
      for number in [item.cpuUsec, item.memoryCurrent, item.memoryPeak, @io] {
        if number != null { return false unless counters.valid_decimal(number) }
      }
    }
  }
  true
}

## Validate identities, counter shapes and explicit null fields from the stored record.
export pure valid(values: List[Service], fields: List[Record]) -> Bool {
  return false when values.len() != fields.len() or !valid_list(values)
  for i in range(values.len()) {
    let item = values[i]
    let raw = fields[i]
    return false when "unavailable" in raw != (item.unavailable != null)
    return false when "cpuUsec" in raw != (item.cpuUsec != null)
    return false when "memoryCurrent" in raw != (item.memoryCurrent != null)
    return false when "memoryPeak" in raw != (item.memoryPeak != null)
    return false when "ioReadBytes" in raw != (item.ioReadBytes != null)
    return false when "ioWriteBytes" in raw != (item.ioWriteBytes != null)
    return false when "ioReads" in raw != (item.ioReads != null)
    return false when "ioWrites" in raw != (item.ioWrites != null)
  }
  true
}

pure delta(before: Service, after: Service) -> Result[Str?, Error] {
  return null when before.unavailable != null or after.unavailable != null
  fail "invalid service CPU counter" when before.cpuUsec == null or after.cpuUsec == null
  let cpu = counters.decimal_difference(after.cpuUsec, before.cpuUsec)?
  return null when cpu == null
  var fields = f"{{\"cpuUsec\":\"{cpu}\""
  if before.ioReadBytes != null and after.ioReadBytes != null {
    let read = counters.decimal_difference(after.ioReadBytes, before.ioReadBytes)?
    return null when read == null
    fields += f""",\"ioReadBytes\":\"{read}\""""
  }
  if before.ioWriteBytes != null and after.ioWriteBytes != null {
    let written = counters.decimal_difference(after.ioWriteBytes, before.ioWriteBytes)?
    return null when written == null
    fields += f""",\"ioWriteBytes\":\"{written}\""""
  }
  fields + "}"
}

## Compute Node-compatible service delta JSON in current-sample order.
export pure compute(previous: List[Service]?, current: List[Service]?) -> Result[Str?, Error] {
  if previous != null { fail "invalid previous services" unless valid_list(previous) }
  if current != null { fail "invalid current services" unless valid_list(current) }
  return null when previous == null or current == null
  let entries: List[Str] = collect {
    for item in current {
      for old in previous {
        if old.name == item.name {
          let value = delta(old, item)?
          yield json.encode(item.name)? + ":" + value when value != null
          break
        }
      }
    }
  }
  return null when entries.is_empty()
  Ok("{" + entries.join(",") + "}")
}
