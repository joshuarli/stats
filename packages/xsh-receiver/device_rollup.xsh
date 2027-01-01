##! Accumulate exact device deltas in Node's property order.
use disk_metrics
use net_metrics

## A supported accumulated counter.
export enum FieldName { Reads, ReadSectors, Writes, WriteSectors, IoMs, ReadMs, WriteMs, WeightedIoMs, ReadsTimed, WritesTimed, WeightedCoveredMs, CoveredMs, RxBytes, RxPackets, RxDrops, RxErrors, TxBytes, TxPackets, TxDrops, TxErrors }
## A single accumulated counter.
export type Field = {name: FieldName, value: Str}
## A device and its counters in insertion order.
export type Device = {id: Str, fields: List[Field]}
## The two device groups in a minute bucket.
export type Devices = {disks: List[Device], nets: List[Device]}
type Index = {number: Int, device: Device}

pure add(a: Str, b: Str) -> Result[Str, Error] {
  var result = ""
  var carry = 0
  let size = if a.byte_len() > b.byte_len() { a.byte_len() } else { b.byte_len() }
  for i in range(size) {
    var value = carry
    if i < a.byte_len() { value += a[a.byte_len() - i - 1..a.byte_len() - i] as Int }
    if i < b.byte_len() { value += b[b.byte_len() - i - 1..b.byte_len() - i] as Int }
    result = f"{value % 10}{result}"
    carry = value / 10
  }
  if carry > 0 { result = f"{carry}{result}" }
  Ok(result)
}

pure accumulate(fields: List[Field], name: FieldName, value: Str) -> Result[List[Field], Error] {
  var found = false
  let next: List[Field] = collect {
    for field in fields {
      if field.name == name { yield Field(name:, value: add(field.value, value)?); found = true } else { yield field }
    }
  }
  if found { Ok(next) } else { Ok([@next, Field(name:, value:)]) }
}

pure optional(fields: List[Field], name: FieldName, value: Str?) -> Result[List[Field], Error] {
  if value == null { Ok(fields) } else { accumulate(fields, name, value) }
}

pure current(devices: List[Device], id: Str) -> List[Field] {
  for device in devices { return device.fields when device.id == id }
  []
}

pure set_device(devices: List[Device], id: Str, fields: List[Field]) -> List[Device] {
  var found = false
  let next: List[Device] = collect {
    for device in devices {
      if device.id == id { yield Device(id:, fields:); found = true } else { yield device }
    }
  }
  if found { next } else { [@next, Device(id:, fields:)] }
}

pure disk_fields(fields: List[Field], disk: disk_metrics.Disk, interval: Int) -> Result[List[Field], Error] {
  var output = fields
  output = accumulate(output, .Reads, disk.reads)?
  output = accumulate(output, .ReadSectors, disk.readSectors)?
  output = accumulate(output, .Writes, disk.writes)?
  output = accumulate(output, .WriteSectors, disk.writeSectors)?
  output = optional(output, .IoMs, disk.ioMs)?
  output = optional(output, .ReadMs, disk.readMs)?
  output = optional(output, .WriteMs, disk.writeMs)?
  output = optional(output, .WeightedIoMs, disk.weightedIoMs)?
  if disk.readMs != null { output = accumulate(output, .ReadsTimed, disk.reads)? }
  if disk.writeMs != null { output = accumulate(output, .WritesTimed, disk.writes)? }
  if disk.weightedIoMs != null { output = accumulate(output, .WeightedCoveredMs, f"{interval}")? }
  accumulate(output, .CoveredMs, f"{interval}")
}

pure net_fields(fields: List[Field], net: net_metrics.Net, interval: Int) -> Result[List[Field], Error] {
  var output = fields
  output = accumulate(output, .RxBytes, net.rxBytes)?
  output = accumulate(output, .RxPackets, net.rxPackets)?
  output = accumulate(output, .RxDrops, net.rxDrops)?
  output = accumulate(output, .RxErrors, net.rxErrors)?
  output = accumulate(output, .TxBytes, net.txBytes)?
  output = accumulate(output, .TxPackets, net.txPackets)?
  output = optional(output, .TxDrops, net.txDrops)?
  output = accumulate(output, .TxErrors, net.txErrors)?
  accumulate(output, .CoveredMs, f"{interval}")
}

pure field_name(value: FieldName) -> Str {
  match value {
    Reads => "reads", ReadSectors => "readSectors", Writes => "writes", WriteSectors => "writeSectors",
    IoMs => "ioMs", ReadMs => "readMs", WriteMs => "writeMs", WeightedIoMs => "weightedIoMs",
    ReadsTimed => "readsTimed", WritesTimed => "writesTimed", WeightedCoveredMs => "weightedCoveredMs", CoveredMs => "coveredMs",
    RxBytes => "rxBytes", RxPackets => "rxPackets", RxDrops => "rxDrops", RxErrors => "rxErrors",
    TxBytes => "txBytes", TxPackets => "txPackets", TxDrops => "txDrops", TxErrors => "txErrors",
  }
}

## Add one validated delta, preserving object and first-seen field order.
export pure advance(prior: Devices, text: Str, interval: Int) -> Result[Devices, Error] {
  fail "negative device interval" when interval < 0
  let decoded = json.decode(text)?.require(Record)?
  let disk_values = decoded.get("disks")?.require(Map[Any])?
  let net_values = decoded.get("nets")?.require(Map[Any])?
  let disk_ids = json.declared_keys(text, path: ["disks"])?
  let net_ids = json.declared_keys(text, path: ["nets"])?
  fail "too many device deltas" if disk_ids.len() > 16 or net_ids.len() > 16
  var disks = prior.disks
  for id in disk_ids {
    let raw = disk_values.get(id)?
    let disk = raw.require_exact(disk_metrics.Disk)?
    let fields = raw.require(Record)?
    fail "invalid disk delta" unless disk.id == id and disk.inFlight == null and !("inFlight" in fields) and disk_metrics.valid([disk], [fields])
    disks = set_device(disks, id, disk_fields(current(disks, id), disk, interval)?)
  }
  var nets = prior.nets
  for id in net_ids {
    let raw = net_values.get(id)?
    let net = raw.require_exact(net_metrics.Net)?
    let fields = raw.require(Record)?
    fail "invalid network delta" unless net.id == id and net_metrics.valid([net], [fields])
    continue when id in ["__proto__", "constructor", "toString", "valueOf", "hasOwnProperty", "isPrototypeOf", "propertyIsEnumerable", "toLocaleString", "__defineGetter__", "__defineSetter__", "__lookupGetter__", "__lookupSetter__"]
    nets = set_device(nets, id, net_fields(current(nets, id), net, interval)?)
  }
  Ok(Devices(disks:, nets:))
}

## Render JavaScript object index keys first, then other keys in insertion order.
export pure render(devices: List[Device]) -> Result[Str, Error] {
  var indexed: List[Index] = []
  var named: List[Device] = []
  for device in devices {
    let id = device.id
    if rx"\A(0|[1-9][0-9]{0,9})\z".matches(id) and (id.byte_len() < 10 or id <= "4294967294") {
      indexed += [Index(number: id as Int, device:)]
    } else { named += [device] }
  }
  let ordered = [entry.device for entry in indexed |> sort-by .number] + named
  let entries: List[Str] = collect {
    for device in ordered {
      let fields: List[Str] = collect {
        for field in device.fields { yield json.encode(field_name(field.name))? + ":" + json.encode(field.value)? }
      }
      yield json.encode(device.id)? + ":{" + fields.join(",") + "}"
    }
  }
  Ok("{" + entries.join(",") + "}")
}
