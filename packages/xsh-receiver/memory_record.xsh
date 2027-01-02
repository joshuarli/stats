##! STB2 memory group decoding.
use frame_error
use varint

## Previous swap counters for a delta-coded memory group.
export type Swap = {swap_in: varint.U64, swap_out: varint.U64}
## The next offset, predecessor counters and canonical stored memory object.
export type Decoded = {offset: Int, swap: Swap?, payload: Str}

## Decode one memory group, rejecting malformed flags, integers and delta bases.
export pure decode(data: Bytes, offset: Int, previous: Swap?) -> Result[Decoded, Error] {
  return Err(frame_error.FrameError.InvalidFrame("mem head is truncated")) if offset < 0 or offset >= data.len()
  let head = bytes.unpack_le(data, 1, offset:)?
  return Err(frame_error.FrameError.InvalidFrame("mem head sets a reserved bit")) if head > 7
  let has_swap = head % 2 == 1
  let has_pressure = head / 2 % 2 == 1
  let delta = head / 4 == 1
  return Err(frame_error.FrameError.InvalidFrame("mem swap delta without swap activity")) if delta and !has_swap
  let total = varint.read(data, offset + 1, "mem total")?
  let available = varint.read(data, total.offset, "mem available")?
  let swap_total = varint.read(data, available.offset, "mem swapTotal")?
  let swap_free = varint.read(data, swap_total.offset, "mem swapFree")?
  var cursor = swap_free.offset
  var swap: Swap? = null
  var fields: Map[Str] = {
    total: varint.decimal(total.value), available: varint.decimal(available.value),
    swapTotal: varint.decimal(swap_total.value), swapFree: varint.decimal(swap_free.value),
  }
  if has_swap {
    return Err(frame_error.FrameError.InvalidFrame("mem swap is a delta without a predecessor of the same shape")) if delta and previous == null
    let first = varint.read(data, cursor, "mem swap")?
    let second = varint.read(data, first.offset, "mem swap")?
    cursor = second.offset
    let swap_in = if delta and previous != null { varint.add(previous.swap_in, first.value, "mem swap")? } else { first.value }
    let swap_out = if delta and previous != null { varint.add(previous.swap_out, second.value, "mem swap")? } else { second.value }
    swap = Swap(swap_in:, swap_out:)
    fields["swapIn"] = varint.decimal(swap_in)
    fields["swapOut"] = varint.decimal(swap_out)
  }
  if has_pressure {
    return Err(frame_error.FrameError.InvalidFrame("mem pressure is truncated")) if cursor >= data.len()
    let level = bytes.unpack_le(data, 1, offset: cursor)?
    return Err(frame_error.FrameError.InvalidFrame("mem pressure is not a known level")) if level > 2
    fields["pressure"] = ["normal", "warn", "critical"][level]
    cursor += 1
  }
  Ok(Decoded(offset: cursor, swap:, payload: json.encode(fields)?))
}
