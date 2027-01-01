##! STB2 disk records and frame-local dictionary state.
use varint

## Disk group rejection classification.
export error DiskError = InvalidFrame(message: Str) | InvalidBatch(message: Str)

## A frame-local disk identity.
export type Entry = {major: Int, minor: Int, name: Str}
## One disk's previous counters, in wire order.
export type Disk = {entry: Entry, shape: Int, counters: List[varint.U64], in_flight: varint.U64?}
## Dictionary and optional previous disk group.
export type State = {entries: List[Entry], previous: List[Disk]?}
## Canonical disk JSON, state and first unread byte.
export type Decoded = {offset: Int, state: State, payload: Str}

type Small = {value: Int, offset: Int}
type Identity = {entry: Entry, offset: Int}

## Begin a frame with no disk dictionary or previous group.
export pure empty() -> State {
  State(entries: [], previous: null)
}

pure small(data: Bytes, offset: Int, max: Int) -> Result[Small, Error] {
  let n = varint.read(data, offset) ?? { |_| return Err(DiskError.InvalidFrame("invalid disk integer")) }
  if n.value.hi != 0 or n.value.lo > max { return Err(DiskError.InvalidFrame("disk integer out of range")) }
  Ok(Small(value: n.value.lo, offset: n.offset))
}

pure identity(data: Bytes, offset: Int) -> Result[Identity, Error] {
  let major = varint.read(data, offset) ?? { |_| return Err(DiskError.InvalidFrame("invalid disk major")) }
  let minor = varint.read(data, major.offset) ?? { |_| return Err(DiskError.InvalidFrame("invalid disk minor")) }
  let length = small(data, minor.offset, 32)?
  if length.value == 0 or length.value > data.len() - length.offset { return Err(DiskError.InvalidFrame("invalid disk name length")) }
  let end = length.offset + length.value
  let name = data[length.offset..end].utf8() ?? { |_| return Err(DiskError.InvalidFrame("invalid disk name UTF-8")) }
  if major.value.hi != 0 or major.value.lo > 4095 or minor.value.hi != 0 or minor.value.lo > 1048575 or !rx"^[A-Za-z0-9._-]{1,32}$".matches(name) { return Err(DiskError.InvalidBatch("invalid disk identity")) }
  Ok(Identity(Entry(major: major.value.lo, minor: minor.value.lo, name:), end))
}

## Decode a disk group; callers clear previous when the preceding sample omits it.
export pure decode(data: Bytes, offset: Int, prior: State) -> Result[Decoded, Error] {
  let total = small(data, offset, 16)?
  var cursor = total.offset
  var entries = prior.entries
  var disks: List[Disk] = []
  var rendered = []
  for _ in range(total.value) {
    let reference = small(data, cursor, entries.len())?
    cursor = reference.offset
    let entry = if reference.value == 0 {
      let found = identity(data, cursor)?
      cursor = found.offset
      for known in entries { if known == found.entry { return Err(DiskError.InvalidFrame("duplicate disk dictionary entry")) } }
      entries += [found.entry]
      found.entry
    } else {
      entries[reference.value - 1]
    }
    for disk in disks { if disk.entry.major == entry.major and disk.entry.minor == entry.minor { return Err(DiskError.InvalidFrame("duplicate disk")) } }
    return Err(DiskError.InvalidFrame("truncated disk head")) when cursor >= data.len()
    let head = bytes.unpack_le(data, 1, offset: cursor)?
    cursor += 1
    return Err(DiskError.InvalidFrame("reserved disk head")) when head > 63
    let shape = head % 2 + head / 4 % 8 * 4
    let delta = head / 2 % 2 == 1
    var predecessor: Disk? = null
    if prior.previous != null {
      for disk in prior.previous { if disk.entry.major == entry.major and disk.entry.minor == entry.minor { predecessor = disk } }
    }
    if delta and (predecessor == null or predecessor.shape != shape) { return Err(DiskError.InvalidFrame("missing disk delta predecessor")) }
    let count = 4 + shape % 2 + shape / 4 % 2 + shape / 8 % 2 + shape / 16 % 2
    if delta and predecessor != null and predecessor.counters.len() != count { return Err(DiskError.InvalidFrame("invalid disk delta predecessor")) }
    var counters: List[varint.U64] = []
    for i in range(count) {
      let found = varint.read(data, cursor) ?? { |_| return Err(DiskError.InvalidFrame("invalid disk counter")) }
      cursor = found.offset
      let value = if delta and predecessor != null { varint.add(predecessor.counters[i], found.value) ?? { |_| return Err(DiskError.InvalidFrame("disk delta overflow")) } } else { found.value }
      counters += [value]
    }
    var in_flight: varint.U64? = null
    if head / 32 == 1 {
      let found = varint.read(data, cursor) ?? { |_| return Err(DiskError.InvalidFrame("invalid disk in-flight")) }
      cursor = found.offset
      in_flight = found.value
    }
    var item: Map[Str] = {id: f"{entry.major}:{entry.minor}", name: entry.name, reads: varint.decimal(counters[0]), readSectors: varint.decimal(counters[1]), writes: varint.decimal(counters[2]), writeSectors: varint.decimal(counters[3])}
    var i = 4
    if shape % 2 == 1 { item["ioMs"] = varint.decimal(counters[i]); i += 1 }
    if shape / 4 % 2 == 1 { item["readMs"] = varint.decimal(counters[i]); i += 1 }
    if shape / 8 % 2 == 1 { item["writeMs"] = varint.decimal(counters[i]); i += 1 }
    if shape / 16 % 2 == 1 { item["weightedIoMs"] = varint.decimal(counters[i]) }
    if in_flight != null { item["inFlight"] = varint.decimal(in_flight) }
    disks += [Disk(entry:, shape:, counters:, in_flight:)]
    let fields = [json.encode(key)? + ":" + json.encode(item[key])? for key in ["id", "inFlight", "ioMs", "name", "readMs", "reads", "readSectors", "weightedIoMs", "writeMs", "writes", "writeSectors"] if key in item]
    rendered += ["{" + fields.join(",") + "}"]
  }
  Ok(Decoded(cursor, State(entries:, previous: disks), "[" + rendered.join(",") + "]"))
}
