##! STC1 host history frames in the order expected by the Stats client.

## Values are pre-rounded; columns follow the production schema order.
export type Column = {name: Str, is_byte: Bool, values: List[Float?]}

## One device's sampled columns.
export type Series = {id: Str, name: Str?, columns: List[Column]}
## The longest series determines the sampling step for the whole family.
export type Group = {step_ms: Int, series: List[Series]}
## Device families included after summary in a dashboard bundle.
export type Fleet = {disks: Group, nets: Group, filesystems: Group}

type Axis = {values: Bytes, index: Int}
## History families supported by the dashboard frame writer.
export enum Kind: Str { Summary = "summary", Disks = "disks", Nets = "nets", Filesystems = "filesystems" }
type Family = {kind: Kind, step_ms: Int, series: List[Series]}

pure encode_column(item: Column) -> Result[Bytes, Error] {
  var chunks = []
  var nullable = false
  for value in item.values { if value == null { nullable = true } }
  if nullable {
    var current = 0
    var bit = 1
    let mask: List[Int] = collect {
      for value in item.values {
        if value != null { current += bit }
        bit *= 2
        if bit == 256 { yield current; current = 0; bit = 1 }
      }
      yield current when bit != 1
    }
    chunks += [bytes.from_ints(mask)?, bytes.zero((8 - mask.len() % 8) % 8)?]
  }
  for value in item.values {
    let v = value ?? 0.0
    if item.is_byte { chunks += [bytes.pack_le(v.floor()?, 1)?] } else { chunks += [bytes.pack_float(v, "binary64", "little")?] }
  }
  let size = item.values.len() * (if item.is_byte { 1 } else { 8 })
  chunks += [bytes.zero((8 - size % 8) % 8)?]
  Ok(bytes.concat(chunks))
}

pure bundle(host_id: Str, range: Str, from_ms: Int, to_ms: Int, resolution_text: Str, step: Int, columns: List[Column], fleet: Fleet) -> Result[Bytes, Error] {
  let families = [Family(.Summary, step, [Series(id: "", name: null, columns:)]), Family(.Disks, fleet.disks.step_ms, fleet.disks.series), Family(.Nets, fleet.nets.step_ms, fleet.nets.series), Family(.Filesystems, fleet.filesystems.step_ms, fleet.filesystems.series)]
  let host_json = json.encode(host_id)?
  var entries = []
  var tables = []
  var payload = []
  var payload_size = 0
  var axes: List[Axis] = []
  var column_index = 0
  for family in families {
    var series = []
    for item in family.series {
      let table_index = tables.len()
      fail "too many tables" when table_index >= 16384
      let series_meta = if family.kind == .Summary { "{}" } else {
        let id = json.encode(item.id)?
        if let name = item.name { f"""{{"id":{id},"name":{json.encode(name)?}}}""" } else { f"""{{"id":{id}}}""" }
      }
      series += [f"""{{"metadata":{series_meta},"table":"{table_index}"}}"""]
      let count = if item.columns.is_empty() { 0 } else { item.columns[0].values.len() }
      fail "too many rows" when count > 16384
      var descriptors = []
      var names = []
      for column in item.columns {
        fail "mismatched column length" when column.values.len() != count
        var found = false
        var nullable = false
        for value in column.values {
          if value == null { nullable = true } else { found = true }
        }
        continue unless found
        fail "invalid column name" when column.name == "" or column.name in names
        names += [column.name]
        fail "too many columns" when column_index >= 131072
        let name = json.encode(column.name)?
        let wire_type = if column.is_byte { "u8" } else { "f64" }
        var reference = null
        if column.name == "atMs" and !column.is_byte {
          let values = bytes.concat(collect { for value in column.values { yield bytes.pack_float(value ?? 0.0, "binary64", "little")? } })
          for axis in axes { if axis.values == values { reference = axis.index; break } }
          if reference == null { axes += [Axis(values:, index: column_index)] }
        }
        if let previous = reference {
          descriptors += [f"""{{"name":{name},"type":"{wire_type}","ref":{previous}}}"""]
        } else {
          let null_text = if nullable { "true" } else { "false" }
          descriptors += [f"""{{"name":{name},"type":"{wire_type}","nullable":{null_text}}}"""]
          let data = encode_column(column)?
          payload_size += data.len()
          fail "frame too large" when payload_size > 33554432
          payload += [data]
        }
        column_index += 1
      }
      let fields = descriptors.join(",")
      tables += [f"""{{"name":"{table_index}","rows":{count},"columns":[{fields}]}}"""]
    }
    let kind = family.kind
    let form = if kind == .Summary { "points" } else { "series" }
    let series_json = series.join(",")
    let family_step = family.step_ms
    entries += [f"""{{"name":"{kind}","node":{{"form":"{form}","metadata":{{"hostId":{host_json},"range":"{range}","kind":"{kind}","fromMs":{from_ms},"toMs":{to_ms},"resolution":"{resolution_text}","stepMs":{family_step}}},"series":[{series_json}]}}}}"""]
  }
  let entry_json = entries.join(",")
  let table_json = tables.join(",")
  let meta = f"""{{"metadata":{{"format":"stats-history","node":{{"form":"bundle","metadata":{{"hostId":{host_json}}},"entries":[{entry_json}]}}}},"tables":[{table_json}]}}"""
  let metadata = bytes.from_text(meta)
  let padding = (8 - (16 + metadata.len()) % 8) % 8
  let body = bytes.concat(payload)
  let length = 16 + metadata.len() + padding + body.len()
  fail "frame too large" if length > 33554432 or metadata.len() > 4194304
  bytes.concat([b"STC1", bytes.pack_le(1, 2)?, bytes.zero(2)?, bytes.pack_le(metadata.len(), 4)?, bytes.pack_le(length, 4)?, metadata, bytes.zero(padding)?, body])
}

## Encode a summary, or a summary and three device families as one bundle.
export pure summary(host_id: Str, range: Str, from_ms: Int, to_ms: Int, resolution_text: Str, step: Int, columns: List[Column], fleet: Fleet? = null) -> Result[Bytes, Error] {
  if let devices = fleet { return bundle(host_id, range, from_ms, to_ms, resolution_text, step, columns, devices) }
  var descriptors = []
  var payload = []
  for item in columns {
    var nullable = false
    for value in item.values { if value == null { nullable = true } }
    let name = json.encode(item.name)?
    let null_text = if nullable { "true" } else { "false" }
    let wire_type = if item.is_byte { "u8" } else { "f64" }
    descriptors += [f"""{{"name":{name},"type":"{wire_type}","nullable":{null_text}}}"""]
    payload += [encode_column(item)?]
  }
  let host_json = json.encode(host_id)?
  let fields = descriptors.join(",")
  let count = if columns.is_empty() { 0 } else { columns[0].values.len() }
  let meta = f"""{{"metadata":{{"format":"stats-history","node":{{"form":"points","metadata":{{"hostId":{host_json},"range":"{range}","kind":"summary","fromMs":{from_ms},"toMs":{to_ms},"resolution":"{resolution_text}","stepMs":{step}}},"series":[{{"metadata":{{}},"table":"0"}}]}}}},"tables":[{{"name":"0","rows":{count},"columns":[{fields}]}}]}}"""
  let metadata = bytes.from_text(meta)
  let padding = (8 - (16 + metadata.len()) % 8) % 8
  let body = bytes.concat(payload)
  let length = 16 + metadata.len() + padding + body.len()
  fail "frame too large" if length > 33554432 or metadata.len() > 4194304 or count > 16384
  bytes.concat([b"STC1", bytes.pack_le(1, 2)?, bytes.zero(2)?, bytes.pack_le(metadata.len(), 4)?, bytes.pack_le(length, 4)?, metadata, bytes.zero(padding)?, body])
}
