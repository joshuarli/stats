##! Canonical network counters and per-interface deltas.
use counters

## One sampled network interface.
export type Net = {id: Str, rxBytes: Str, rxPackets: Str, rxDrops: Str, rxErrors: Str, txBytes: Str, txPackets: Str, txErrors: Str, txDrops: Str?}
type Row = {index: Int, text: Str}

## Interface names allowed in Stats samples and rollups.
export pure valid_id(id: Str) -> Bool { rx"\A[A-Za-z0-9_.:@-]{1,15}\z".matches(id) }

pure valid_values(value: Net) -> Bool {
  return false unless valid_id(value.id)
  for item in [value.rxBytes, value.rxPackets, value.rxDrops, value.rxErrors, value.txBytes, value.txPackets, value.txErrors] {
    return false unless counters.valid_decimal(item)
  }
  value.txDrops == null or counters.valid_decimal(value.txDrops)
}

pure valid_list(values: List[Net]) -> Bool {
  return false when values.len() > 16
  var seen = []
  for item in values {
    return false unless valid_values(item)
    return false when item.id in seen
    seen += [item.id]
  }
  true
}

## Validate decoded interfaces and their raw fields, including optional nulls.
export pure valid(values: List[Net], fields: List[Record]) -> Bool {
  return false when values.len() != fields.len() or !valid_list(values)
  for i in range(values.len()) {
    let item = values[i]
    return false when "txDrops" in fields[i] != (item.txDrops != null)
  }
  true
}

pure delta_row(before: Net, after: Net) -> Result[Str?, Error] {
  let old = [before.rxBytes, before.rxPackets, before.rxDrops, before.rxErrors, before.txBytes, before.txPackets, before.txErrors]
  let new = [after.rxBytes, after.rxPackets, after.rxDrops, after.rxErrors, after.txBytes, after.txPackets, after.txErrors]
  let result: List[Str] = collect {
    for i in range(old.len()) {
      let value = counters.decimal_difference(new[i], old[i])?
      return null when value == null
      yield value
    }
  }
  var optional = ""
  if before.txDrops != null and after.txDrops != null {
    let value = counters.decimal_difference(after.txDrops, before.txDrops)?
    return null when value == null
    optional = f""",\"txDrops\":\"{value}\""""
  }
  let id = json.encode(after.id)?
  f"""{{"id":{id},"rxBytes":"{result[0]}","rxPackets":"{result[1]}","rxDrops":"{result[2]}","rxErrors":"{result[3]}","txBytes":"{result[4]}","txPackets":"{result[5]}"{optional},"txErrors":"{result[6]}"}}"""
}

## Return Node-compatible JSON for the matching interfaces in two samples.
export pure compute(previous: List[Net]?, current: List[Net]?) -> Result[Str, Error] {
  return "{}" when previous == null or current == null
  fail "invalid network counter" unless valid_list(previous) and valid_list(current)
  var indexed: List[Row] = []
  var named = []
  for item in current {
    continue when item.id == "__proto__"
    for old in previous {
      continue when old.id != item.id
      let row = delta_row(old, item)?
      if row != null {
        let key = json.encode(item.id)?
        let entry = f"{key}:{row}"
        if rx"^(0|[1-9][0-9]{0,9})$".matches(item.id) and (item.id.byte_len() < 10 or item.id <= "4294967294") {
          indexed += [Row(item.id as Int, entry)]
        } else {
          named += [entry]
        }
      }
      break
    }
  }
  let ordered = [row.text for row in indexed |> sort-by .index] + named
  let content = ordered.join(",")
  f"{{{content}}}"
}
