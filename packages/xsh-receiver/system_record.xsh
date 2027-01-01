##! Bounded STB2 system-record decoding.
use varint

const CONTROL = rx"[\x00-\x1f\x7f-\x{9f}]"

## System record rejection classification.
export error SystemError = InvalidFrame(message: Str) | InvalidBatch(message: Str)

## System facts carried by a frame.
export type System = {
  agent: Str, hostname: Str, os: Str?, kernel: Str, arch: Str, threads: Int,
  model: Str?, cores: Int?, sockets: Int?, max_mhz: Int?,
}

## The decoded system and the first byte after it.
export type Decoded = {system: System, offset: Int}
type TextRead = {value: Str, offset: Int}
type NumberRead = {value: Int, offset: Int}

pure text(data: Bytes, start: Int, max: Int) -> Result[TextRead, Error] {
  let length = match varint.read(data, start) { Ok(found) => found, Err(_) => { return Err(SystemError.InvalidFrame("invalid system text length")) } }
  if length.value.hi != 0 or length.value.lo < 1 or length.value.lo > max * 4 { return Err(SystemError.InvalidFrame("invalid system text length")) }
  let end = length.offset + length.value.lo
  if end > data.len() { return Err(SystemError.InvalidFrame("truncated system text")) }
  let value = match data[length.offset..end].utf8() { Ok(found) => found, Err(_) => { return Err(SystemError.InvalidFrame("invalid system UTF-8")) } }
  if value.count_chars() > max or CONTROL.matches(value) { return Err(SystemError.InvalidBatch("invalid system text")) }
  Ok(TextRead(value:, offset: end))
}

pure bounded(data: Bytes, start: Int, max: Int) -> Result[NumberRead, Error] {
  let result = match varint.read(data, start) { Ok(found) => found, Err(_) => { return Err(SystemError.InvalidFrame("invalid system number")) } }
  if result.value.hi != 0 or result.value.lo < 1 or result.value.lo > max { return Err(SystemError.InvalidBatch("system number out of range")) }
  Ok(NumberRead(value: result.value.lo, offset: result.offset))
}

## Decode one system record at OFFSET without consuming following records.
export pure decode(data: Bytes, offset: Int) -> Result[Decoded, Error] {
  if offset < 0 or offset >= data.len() { return Err(SystemError.InvalidFrame("truncated system mask")) }
  let mask = bytes.unpack_le(data, 1, offset:)?
  if mask > 31 { return Err(SystemError.InvalidFrame("reserved system mask")) }
  let agent = text(data, offset + 1, 32)?
  let hostname = text(data, agent.offset, 64)?
  var cursor = hostname.offset
  var os: Str? = null
  if mask % 2 == 1 { let found = text(data, cursor, 128)?; os = found.value; cursor = found.offset }
  let kernel = text(data, cursor, 64)?
  let arch = text(data, kernel.offset, 16)?
  let threads = bounded(data, arch.offset, 4096)?
  cursor = threads.offset
  var model: Str? = null
  var cores: Int? = null
  var sockets: Int? = null
  var max_mhz: Int? = null
  if mask / 2 % 2 == 1 { let found = text(data, cursor, 128)?; model = found.value; cursor = found.offset }
  if mask / 4 % 2 == 1 { let found = bounded(data, cursor, 4096)?; cores = found.value; cursor = found.offset }
  if mask / 8 % 2 == 1 { let found = bounded(data, cursor, 256)?; sockets = found.value; cursor = found.offset }
  if mask / 16 % 2 == 1 { let found = bounded(data, cursor, 100000)?; max_mhz = found.value; cursor = found.offset }
  Ok(Decoded(system: System(agent: agent.value, hostname: hostname.value, os:, kernel: kernel.value, arch: arch.value, threads: threads.value, model:, cores:, sockets:, max_mhz:), offset: cursor))
}
