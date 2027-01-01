##! STB2 GPU and power records.
use frame_error
use varint

## Previous GPU counters.
export type Gpu = {active: varint.U64, total: varint.U64}
## GPU counters, canonical JSON and next unread offset.
export type GpuDecoded = {offset: Int, state: Gpu, payload: Str}
## Previous power counters in wire order and their presence shape.
export type Power = {shape: Int, values: List[varint.U64]}
## Power counters, canonical JSON and next unread offset.
export type PowerDecoded = {offset: Int, state: Power, payload: Str}

## Decode a GPU group using the preceding sample's GPU counters, if present.
export pure decode_gpu(data: Bytes, offset: Int, previous: Gpu?) -> Result[GpuDecoded, Error] {
  return Err(frame_error.FrameError.InvalidFrame("gpu head is truncated")) if offset < 0 or offset >= data.len()
  let head = bytes.unpack_le(data, 1, offset:)?
  return Err(frame_error.FrameError.InvalidFrame("gpu head sets a reserved bit")) if head > 1
  return Err(frame_error.FrameError.InvalidFrame("gpu is a delta without a predecessor of the same shape")) if head == 1 and previous == null
  let first = varint.read(data, offset + 1, "gpu")?
  let second = varint.read(data, first.offset, "gpu")?
  let active = if head == 1 and previous != null { varint.add(previous.active, first.value, "gpu")? } else { first.value }
  let total = if head == 1 and previous != null { varint.add(previous.total, second.value, "gpu")? } else { second.value }
  let state = Gpu(active:, total:)
  let payload = json.encode({active: varint.decimal(active), total: varint.decimal(total)})?
  Ok(GpuDecoded(second.offset, state, payload))
}

## Decode a power group using the preceding sample's matching shape, if present.
export pure decode_power(data: Bytes, offset: Int, previous: Power?) -> Result[PowerDecoded, Error] {
  return Err(frame_error.FrameError.InvalidFrame("power head is truncated")) if offset < 0 or offset >= data.len()
  let head = bytes.unpack_le(data, 1, offset:)?
  return Err(frame_error.FrameError.InvalidFrame("power head sets a reserved bit")) if head > 31
  let shape = head % 4 + head / 8 * 8
  return Err(frame_error.FrameError.InvalidFrame("power has no reading")) if shape == 0
  let delta = head / 4 % 2 == 1
  return Err(frame_error.FrameError.InvalidFrame("power is a delta without a predecessor of the same shape")) if delta and (previous == null or previous.shape != shape)
  let count = shape % 2 + shape / 2 % 2 * 2 + shape / 8 % 2 + shape / 16 * 2
  return Err(frame_error.FrameError.InvalidFrame("power is a delta without a predecessor of the same shape")) if delta and previous != null and previous.values.len() != count
  var cursor = offset + 1
  var values: List[varint.U64] = []
  for i in range(count) {
    let found = varint.read(data, cursor, "power")?
    cursor = found.offset
    let value = if delta and previous != null { varint.add(previous.values[i], found.value, "power")? } else { found.value }
    values += [value]
  }
  var fields: Map[Str] = {}
  var i = 0
  if shape % 2 == 1 { fields["gpuNj"] = varint.decimal(values[i]); i += 1 }
  if shape / 2 % 2 == 1 { fields["systemMwSum"] = varint.decimal(values[i]); fields["systemReadings"] = varint.decimal(values[i + 1]); i += 2 }
  if shape / 8 % 2 == 1 { fields["cpuNj"] = varint.decimal(values[i]); i += 1 }
  if shape / 16 == 1 { fields["batteryMwSum"] = varint.decimal(values[i]); fields["batteryReadings"] = varint.decimal(values[i + 1]) }
  Ok(PowerDecoded(cursor, Power(shape:, values:), json.encode(fields)?))
}
