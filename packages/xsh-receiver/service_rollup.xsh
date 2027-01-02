##! Accumulate per-service CPU, I/O and memory for a minute.
use counters
use linux_rollup
use service_metrics

type Delta = {cpuUsec: Str, ioReadBytes: Str?, ioWriteBytes: Str?}
type Service = {name: Str, cpu: Str?, cpu_covered: Int, read: Str?, written: Str?, io_covered: Int, memory: Float, memory_count: Int}
## Services in first-observed order.
export type State = {services: List[Service]}

## Start an empty service accumulator.
export pure empty() -> State { State([]) }

pure index(values: List[Service], name: Str) -> Int {
  for i in range(values.len()) { return i when values[i].name == name }
  -1
}

pure new_service(name: Str) -> Service {
  Service(name:, cpu: null, cpu_covered: 0, read: null, written: null, io_covered: 0, memory: 0.0, memory_count: 0)
}

## Validate service samples and add memory and interval measurements in stored order.
export pure advance(state: State, samples: List[service_metrics.Service]?, raw: Record, delta_text: Str, delta_fields: Record, interval: Int) -> Result[State, Error] {
  fail "invalid services" if "services" in raw and samples == null
  var values = state.services
  if samples != null {
    let fields = raw.get("services")?.require(List[Record])?
    fail "invalid services" unless service_metrics.valid(samples, fields)
    for sample in samples {
      continue when sample.unavailable != null or sample.memoryCurrent == null
      var at = index(values, sample.name)
      if at < 0 { values += [new_service(sample.name)]; at = values.len() - 1 }
      let old = values[at]
      values[at] = {...old, memory: old.memory + sample.memoryCurrent as Float, memory_count: old.memory_count + 1}
    }
  }
  if "services" in delta_fields {
    let deltas = delta_fields.get("services")?.require(Map[Any])?
    let names = json.declared_keys(delta_text, path: ["services"])?
    fail "too many service deltas" when names.len() > 16
    for name in names {
      fail "invalid service identity" unless rx"\A[a-z][a-z0-9-]{0,31}\z".matches(name)
      let raw_delta = deltas.get(name)?
      let fields = raw_delta.require(Record)?
      let change = raw_delta.require_exact(Delta)?
      fail "invalid service delta" unless counters.valid_decimal(change.cpuUsec)
      fail "invalid service I/O delta" when "ioReadBytes" in fields != (change.ioReadBytes != null) or "ioWriteBytes" in fields != (change.ioWriteBytes != null)
      fail "invalid service I/O delta" when change.ioReadBytes == null != (change.ioWriteBytes == null)
      if change.ioReadBytes != null and change.ioWriteBytes != null {
        fail "invalid service I/O delta" unless counters.valid_decimal(change.ioReadBytes) and counters.valid_decimal(change.ioWriteBytes)
      }
      var at = index(values, name)
      if at < 0 { values += [new_service(name)]; at = values.len() - 1 }
      let old = values[at]
      var read = old.read
      var written = old.written
      var io_covered = old.io_covered
      if change.ioReadBytes != null and change.ioWriteBytes != null {
        read = counters.add(read ?? "0", change.ioReadBytes)?
        written = counters.add(written ?? "0", change.ioWriteBytes)?
        io_covered = linux_rollup.js_add(io_covered, interval)
      }
      values[at] = {...old, cpu: counters.add(old.cpu ?? "0", change.cpuUsec)?, cpu_covered: linux_rollup.js_add(old.cpu_covered, interval), read: read, written: written, io_covered: io_covered}
    }
  }
  Ok(State(values))
}

## Render the optional service totals in stored insertion and field order.
export pure render(state: State) -> Result[Str, Error] {
  return "" when state.services.is_empty()
  let entries: List[Str] = collect {
    for item in state.services {
      var fields = []
      if item.cpu != null { fields += [f"""\"cpu\":{{\"usec\":\"{item.cpu}\",\"coveredMs\":{linux_rollup.js_int(item.cpu_covered)}}}"""] }
      if item.read != null and item.written != null { fields += [f"""\"io\":{{\"readBytes\":\"{item.read}\",\"writeBytes\":\"{item.written}\",\"coveredMs\":{linux_rollup.js_int(item.io_covered)}}}"""] }
      if item.memory_count > 0 {
        let total = linux_rollup.number_json(item.memory)
        fields += [f"""\"memoryCurrent\":{{\"sum\":{total},\"count\":{linux_rollup.js_int(item.memory_count)}}}"""]
      }
      yield json.encode(item.name)? + ":{" + fields.join(",") + "}"
    }
  }
  Ok(",\"services\":{" + entries.join(",") + "}")
}
