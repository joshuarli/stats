##! STB2 network counter group decoding.
use varint

## Network group rejection classification.
export error NetworkRecordError = InvalidFrame(message: Str) | InvalidBatch(message: Str)

## One interface and its ordered unsigned counters.
export type Net = {name: Str, counters: List[varint.U64]}
## Frame dictionary and the immediately preceding sample's networks, if present.
export type State = {dictionary: List[Str], previous: List[Net]?}
## Decoded network JSON, state, and first unread byte.
export type Decoded = {offset: Int, state: State, payload: Str}

## Initial frame state.
export pure empty() -> State {
  State(dictionary: [], previous: null)
}

## Decode one network group and preserve frame-local dictionary state.
export pure decode(data: Bytes, offset: Int, prior: State) -> Result[Decoded, Error] {
  let count = varint.read(data, offset) ?? { |_| return Err(NetworkRecordError.InvalidFrame("invalid network count")) }
  if count.value.hi != 0 or count.value.lo > 16 { return Err(NetworkRecordError.InvalidFrame("network count exceeds limit")) }
  var cursor = count.offset
  var dictionary = prior.dictionary
  var nets: List[Net] = []
  var rows = []
  for _ in range(count.value.lo) {
    let reference = varint.read(data, cursor) ?? { |_| return Err(NetworkRecordError.InvalidFrame("invalid interface reference")) }
    cursor = reference.offset
    if reference.value.hi != 0 or reference.value.lo > dictionary.len() { return Err(NetworkRecordError.InvalidFrame("invalid interface reference")) }
    var name = ""
    if reference.value.lo == 0 {
      let length = varint.read(data, cursor) ?? { |_| return Err(NetworkRecordError.InvalidFrame("invalid interface name length")) }
      if length.value.hi != 0 or length.value.lo == 0 or length.value.lo > 15 { return Err(NetworkRecordError.InvalidFrame("invalid interface name length")) }
      let end = length.offset + length.value.lo
      if end > data.len() { return Err(NetworkRecordError.InvalidFrame("truncated interface name")) }
      name = data[length.offset..end].utf8() ?? { |_| return Err(NetworkRecordError.InvalidFrame("invalid interface UTF-8")) }
      if !rx"^[A-Za-z0-9_.:@-]{1,15}$".matches(name) { return Err(NetworkRecordError.InvalidBatch("interface name outside bounds")) }
      if name in dictionary { return Err(NetworkRecordError.InvalidFrame("duplicate interface definition")) }
      dictionary += [name]
      cursor = end
    } else {
      name = dictionary[reference.value.lo - 1]
    }
    for net in nets {
      if net.name == name { return Err(NetworkRecordError.InvalidFrame("duplicate interface in sample")) }
    }
    if cursor >= data.len() { return Err(NetworkRecordError.InvalidFrame("truncated interface head")) }
    let head = bytes.unpack_le(data, 1, offset: cursor)?
    cursor += 1
    return Err(NetworkRecordError.InvalidFrame("reserved interface head")) when head > 3
    let fields = 7 + head % 2
    var base: List[varint.U64]? = null
    if prior.previous != null {
      for net in prior.previous {
        if net.name == name and net.counters.len() == fields { base = net.counters }
      }
    }
    if head / 2 == 1 and base == null { return Err(NetworkRecordError.InvalidFrame("interface delta lacks predecessor")) }
    let counters: List[varint.U64] = collect {
      for i in range(fields) {
        let value = varint.read(data, cursor) ?? { |_| return Err(NetworkRecordError.InvalidFrame("invalid interface counter")) }
        cursor = value.offset
        var current = value.value
        if head / 2 == 1 and base != null {
          current = varint.add(base[i], current) ?? { |_| return Err(NetworkRecordError.InvalidFrame("interface delta overflow")) }
        }
        yield current
      }
    }
    nets += [Net(name:, counters:)]
    var row: Map[Str] = {
      id: name, rxBytes: varint.decimal(counters[0]), rxPackets: varint.decimal(counters[1]),
      rxDrops: varint.decimal(counters[2]), rxErrors: varint.decimal(counters[3]),
      txBytes: varint.decimal(counters[4]), txPackets: varint.decimal(counters[5]),
      txErrors: varint.decimal(counters[6]),
    }
    if fields == 8 { row["txDrops"] = varint.decimal(counters[7]) }
    rows += [row]
  }
  Ok(Decoded(cursor, State(dictionary:, previous: nets), json.encode(rows)?))
}
