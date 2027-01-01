##! STC1 host history frames in the order expected by the Stats client.

## Numeric values with an optional validity mask.
export type Column = {name: Str, is_byte: Bool, values: List[Float?]}

## One device's sampled columns.
export type Series = {id: Str, name: Str?, columns: List[Column]}
## The longest series determines the sampling step for the whole family.
export type Group = {step_ms: Int, series: List[Series]}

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

## Encode the summary columns for one host and time window.
export pure summary(host_id: Str, range: Str, from_ms: Int, to_ms: Int, resolution_text: Str, step: Int, columns: List[Column]) -> Result[Bytes, Error] {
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
