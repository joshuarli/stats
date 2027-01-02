##! Canonical disk validation and stored-sample deltas.
use counters

## One canonical disk sample.
export type Disk = {id: Str, name: Str, reads: Str, readSectors: Str, writes: Str, writeSectors: Str, ioMs: Str?, readMs: Str?, writeMs: Str?, weightedIoMs: Str?, inFlight: Str?}

## Linux major and minor numbers in the Stats wire format.
export pure valid_id(id: Str) -> Bool {
  guard rx"\A(0|[1-9][0-9]{0,3}):(0|[1-9][0-9]{0,6})\z".matches(id) else { return false }
  let parts = id.split(":")
  parts[0] as Int <= 4095 and parts[1] as Int <= 1048575
}

pure values_valid(disk: Disk) -> Bool {
  return false unless valid_id(disk.id)
  return false unless rx"\A[A-Za-z0-9._-]{1,32}\z".matches(disk.name)
  for value in [disk.reads, disk.readSectors, disk.writes, disk.writeSectors] {
    return false when !counters.valid_decimal(value)
  }
  for value in [disk.ioMs, disk.readMs, disk.writeMs, disk.weightedIoMs, disk.inFlight] {
    if value != null { return false when !counters.valid_decimal(value) }
  }
  true
}

pure list_valid(disks: List[Disk]) -> Bool {
  return false when disks.len() > 16
  var ids = []
  for disk in disks {
    return false when !values_valid(disk) or disk.id in ids
    ids += [disk.id]
  }
  true
}

## Render validated disks in Node canonical JSON field order.
export pure canonical(values: List[Disk]) -> Result[Str, Error] {
  fail "invalid disks" unless list_valid(values)
  let disks: List[Str] = collect {
    for disk in values {
      let id = json.encode(disk.id)?
      let name = json.encode(disk.name)?
      var fields = f"""{{"id":{id}"""
      if disk.inFlight != null { fields += f""",\"inFlight\":\"{disk.inFlight}\"""" }
      if disk.ioMs != null { fields += f""",\"ioMs\":\"{disk.ioMs}\"""" }
      fields += f""",\"name\":{name}"""
      if disk.readMs != null { fields += f""",\"readMs\":\"{disk.readMs}\"""" }
      fields += f""",\"reads\":\"{disk.reads}\",\"readSectors\":\"{disk.readSectors}\""""
      if disk.weightedIoMs != null { fields += f""",\"weightedIoMs\":\"{disk.weightedIoMs}\"""" }
      if disk.writeMs != null { fields += f""",\"writeMs\":\"{disk.writeMs}\"""" }
      fields += f""",\"writes\":\"{disk.writes}\",\"writeSectors\":\"{disk.writeSectors}\"}}"""
      yield fields
    }
  }
  Ok("[" + disks.join(",") + "]")
}

## Check values, unique identities, and explicit nulls in the same parsed disk list.
export pure valid(disks: List[Disk], fields: List[Record]) -> Bool {
  return false when disks.len() != fields.len() or !list_valid(disks)
  for i in range(disks.len()) {
    let disk = disks[i]
    let raw = fields[i]
    if ("ioMs" in raw and disk.ioMs == null) or ("readMs" in raw and disk.readMs == null) or ("writeMs" in raw and disk.writeMs == null) or ("weightedIoMs" in raw and disk.weightedIoMs == null) or ("inFlight" in raw and disk.inFlight == null) { return false }
  }
  true
}

pure disk_delta(before: Disk, after: Disk) -> Result[Str?, Error] {
  let reads = counters.decimal_difference(after.reads, before.reads)?
  let read_sectors = counters.decimal_difference(after.readSectors, before.readSectors)?
  let writes = counters.decimal_difference(after.writes, before.writes)?
  let write_sectors = counters.decimal_difference(after.writeSectors, before.writeSectors)?
  return null when reads == null or read_sectors == null or writes == null or write_sectors == null
  var optional = ""
  if before.ioMs != null and after.ioMs != null {
    let value = counters.decimal_difference(after.ioMs, before.ioMs)?
    return null when value == null
    optional += f""",\"ioMs\":\"{value}\""""
  }
  if before.readMs != null and after.readMs != null {
    let value = counters.decimal_difference(after.readMs, before.readMs)?
    return null when value == null
    optional += f""",\"readMs\":\"{value}\""""
  }
  if before.writeMs != null and after.writeMs != null {
    let value = counters.decimal_difference(after.writeMs, before.writeMs)?
    return null when value == null
    optional += f""",\"writeMs\":\"{value}\""""
  }
  if before.weightedIoMs != null and after.weightedIoMs != null {
    let value = counters.decimal_difference(after.weightedIoMs, before.weightedIoMs)?
    return null when value == null
    optional += f""",\"weightedIoMs\":\"{value}\""""
  }
  let id = json.encode(after.id)?
  let name = json.encode(after.name)?
  f"""{{"id":{id},"name":{name},"reads":"{reads}","readSectors":"{read_sectors}","writes":"{writes}","writeSectors":"{write_sectors}"{optional}}}"""
}

## Compute Node-compatible disk deltas from validated samples in current order.
export pure delta(before: List[Disk]?, after: List[Disk]?) -> Result[Str, Error] {
  if before != null { fail "invalid previous disks" unless list_valid(before) }
  if after != null { fail "invalid current disks" unless list_valid(after) }
  return "{}" when before == null or after == null
  let fields: List[Str] = collect {
    for disk in after {
      for previous in before {
        if previous.id == disk.id {
          let value = disk_delta(previous, disk)?
          yield json.encode(disk.id)? + ":" + value when value != null
          break
        }
      }
    }
  }
  Ok("{" + fields.join(",") + "}")
}
