##! STB2 service records and frame-local dictionary state.
use frame_error
use varint

## One service's counters, or no readings when unavailable.
export type Service = {name: Str, counters: List[varint.U64]?}
## Dictionary and optional preceding service group.
export type State = {entries: List[Str], previous: List[Service]?}
## Canonical service JSON, updated state and first unread byte.
export type Decoded = {offset: Int, state: State, payload: Str}
type Small = {value: Int, offset: Int}

## Begin a frame without service dictionary entries or a predecessor.
export pure empty() -> State {
  State(entries: [], previous: null)
}

pure small(data: Bytes, offset: Int, max: Int) -> Result[Small, Error] {
  let n = varint.read(data, offset) ?? { |_| return Err(frame_error.FrameError.InvalidFrame("invalid service integer")) }
  if n.value.hi != 0 or n.value.lo > max { return Err(frame_error.FrameError.InvalidFrame("service integer out of range")) }
  Ok(Small(value: n.value.lo, offset: n.offset))
}

pure counter(data: Bytes, offset: Int) -> Result[varint.Read, Error] {
  varint.read(data, offset) ?? { |_| return Err(frame_error.FrameError.InvalidFrame("invalid service counter")) }
}

## Decode one group; callers clear previous when the preceding sample omits services.
export pure decode(data: Bytes, offset: Int, prior: State) -> Result[Decoded, Error] {
  let total = small(data, offset, 16)?
  var cursor = total.offset
  var entries = prior.entries
  var services: List[Service] = []
  var rendered = []
  for _ in range(total.value) {
    let reference = small(data, cursor, entries.len())?
    cursor = reference.offset
    let name = if reference.value == 0 {
      let length = small(data, cursor, 32)?
      if length.value == 0 or length.value > data.len() - length.offset { return Err(frame_error.FrameError.InvalidFrame("invalid service name length")) }
      let end = length.offset + length.value
      let value = data[length.offset..end].utf8() ?? { |_| return Err(frame_error.FrameError.InvalidFrame("invalid service name UTF-8")) }
      if !rx"\A[a-z][a-z0-9-]{0,31}\z".matches(value) { return Err(frame_error.FrameError.InvalidBatch("invalid service name")) }
      if value in entries { return Err(frame_error.FrameError.InvalidFrame("duplicate service dictionary entry")) }
      cursor = end
      entries += [value]
      value
    } else {
      entries[reference.value - 1]
    }
    for service in services { if service.name == name { return Err(frame_error.FrameError.InvalidFrame("duplicate service")) } }
    return Err(frame_error.FrameError.InvalidFrame("truncated service head")) when cursor >= data.len()
    let head = bytes.unpack_le(data, 1, offset: cursor)?
    cursor += 1
    return Err(frame_error.FrameError.InvalidFrame("reserved service head")) when head > 31
    let encoded_name = json.encode(name)?
    if head / 16 == 1 {
      return Err(frame_error.FrameError.InvalidFrame("unavailable service carries readings")) when head != 16
      services += [Service(name:, counters: null)]
      rendered += [f"""{{"name":{encoded_name},"unavailable":true}}"""]
      continue
    }
    let memory = head % 2 == 1
    let peak = head / 2 % 2 == 1
    let io = head / 4 % 2 == 1
    let delta = head / 8 % 2 == 1
    return Err(frame_error.FrameError.InvalidFrame("service peak without memory")) when peak and !memory
    let count = if io { 5 } else { 1 }
    var before: List[varint.U64]? = null
    if prior.previous != null {
      for service in prior.previous {
        if service.name == name and service.counters != null and service.counters.len() == count { before = service.counters }
      }
    }
    return Err(frame_error.FrameError.InvalidFrame("missing service delta predecessor")) when delta and before == null
    let cpu = counter(data, cursor)?
    cursor = cpu.offset
    let cpu_value = if delta and before != null { varint.add(before[0], cpu.value) ?? { |_| return Err(frame_error.FrameError.InvalidFrame("service delta overflow")) } } else { cpu.value }
    var values = [cpu_value]
    var current = null
    var high = null
    if memory {
      let found = counter(data, cursor)?
      cursor = found.offset
      current = varint.decimal(found.value)
      if peak {
        let found_peak = counter(data, cursor)?
        cursor = found_peak.offset
        high = varint.decimal(found_peak.value)
      }
    }
    if io {
      for i in range(4) {
        let found = counter(data, cursor)?
        cursor = found.offset
        let value = if delta and before != null { varint.add(before[i + 1], found.value) ?? { |_| return Err(frame_error.FrameError.InvalidFrame("service delta overflow")) } } else { found.value }
        values += [value]
      }
    }
    let cpu_text = varint.decimal(cpu_value)
    var row = f"""{{\"cpuUsec\":\"{cpu_text}\""""
    if io {
      let read_bytes = varint.decimal(values[1])
      let write_bytes = varint.decimal(values[2])
      let reads = varint.decimal(values[3])
      let writes = varint.decimal(values[4])
      row += f""",\"ioReadBytes\":\"{read_bytes}\",\"ioReads\":\"{reads}\",\"ioWriteBytes\":\"{write_bytes}\",\"ioWrites\":\"{writes}\""""
    }
    if current != null { row += f""",\"memoryCurrent\":\"{current}\"""" }
    if high != null { row += f""",\"memoryPeak\":\"{high}\"""" }
    row += f""",\"name\":{encoded_name}}}"""
    rendered += [row]
    services += [Service(name:, counters: values)]
  }
  Ok(Decoded(cursor, State(entries:, previous: services), "[" + rendered.join(",") + "]"))
}
