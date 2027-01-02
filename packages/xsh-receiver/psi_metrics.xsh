##! Validation and canonical encoding of pressure metrics.
use counters

## One pressure resource, with an optional complete full-pressure group.
export type Group = {some10: Str, some60: Str, some300: Str, total: Str, full10: Str?, full60: Str?, full300: Str?, fullTotal: Str?}
## Optional pressure resources in a sample.
export type Psi = {cpu: Group?, memory: Group?, io: Group?}

pure average(value: Str) -> Bool {
  rx"^(0|[1-9][0-9]{0,5})\.[0-9]{2}$".matches(value)
}

pure valid_group(group: Group, fields: Record) -> Bool {
  return false unless average(group.some10) and average(group.some60) and average(group.some300) and counters.valid_decimal(group.total)
  let full = "full10" in fields
  for key in ["full60", "full300", "fullTotal"] {
    return false when key in fields != full
  }
  if full {
    return false when group.full10 == null or group.full60 == null or group.full300 == null or group.fullTotal == null
    return average(group.full10) and average(group.full60) and average(group.full300) and counters.valid_decimal(group.fullTotal)
  }
  group.full10 == null and group.full60 == null and group.full300 == null and group.fullTotal == null
}

pure valid_resource(group: Group?, fields: Record, key: Str) -> Result[Bool, Error] {
  return false when key in fields != (group != null)
  if group != null {
    let raw = fields.get(key)?.require(Record)?
    return valid_group(group, raw)
  }
  true
}

## Validate a decoded PSI object with its raw fields so explicit nulls fail.
export pure valid(value: Psi, fields: Record) -> Result[Bool, Error] {
  return false when value.cpu == null and value.memory == null and value.io == null
  valid_resource(value.cpu, fields, "cpu")? and valid_resource(value.memory, fields, "memory")? and valid_resource(value.io, fields, "io")?
}

pure group_fields(group: Group) -> Map[Str] {
  var fields: Map[Str] = {some10: group.some10, some60: group.some60, some300: group.some300, total: group.total}
  if group.full10 != null { fields["full10"] = group.full10 }
  if group.full60 != null { fields["full60"] = group.full60 }
  if group.full300 != null { fields["full300"] = group.full300 }
  if group.fullTotal != null { fields["fullTotal"] = group.fullTotal }
  fields
}

## Render a validated PSI object in canonical stored JSON order.
export pure encode(value: Psi) -> Result[Str, Error] {
  var fields: Map[Map[Str]] = {}
  if value.cpu != null { fields["cpu"] = group_fields(value.cpu) }
  if value.memory != null { fields["memory"] = group_fields(value.memory) }
  if value.io != null { fields["io"] = group_fields(value.io) }
  json.encode(fields)
}
