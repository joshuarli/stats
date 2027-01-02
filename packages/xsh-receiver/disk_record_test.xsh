use disk_metrics
use disk_record
use frame_error
use varint

const NODE = """import {readFileSync} from 'node:fs'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; const h=readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0,39); const r=decodeFrame(Buffer.concat([h,Buffer.from([1,2,3,32,0,...JSON.parse(process.argv[1])])])); if(!r.ok) process.stdout.write(r.code); else { const s=validateSample(r.batch.samples[0]); process.stdout.write(s.ok ? canonicalJson(s.sample.disks) : 'sample-error'); }"""
const NODE_DISKS = """import {readFileSync} from 'node:fs'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; const r=decodeFrame(readFileSync(process.argv[1])); if(!r.ok) process.exit(1); process.stdout.write(JSON.stringify(r.batch.samples.map(x=>{ const s=validateSample(x); return s.ok ? canonicalJson(s.sample.disks) : null; })));"""
const NODE_MULTI = """import {readFileSync} from 'node:fs'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; const h=readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0,38); const r=decodeFrame(Buffer.concat([h,Buffer.from(JSON.parse(process.argv[1]))])); if(!r.ok) process.stdout.write(r.code); else process.stdout.write(canonicalJson(validateSample(r.batch.samples.at(-1)).sample.disks));"""

proc node(record: List[Int]) -> Result[Str, Error] {
  let input = json.encode(record)?
  run.text node --input-type=module -e $NODE $input
}

test disk_absolute_matches_node_and_keeps_boundary {
  let record = [1, 0, 8, 0, 3, 115, 100, 97, 61, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  let decoded = disk_record.decode(bytes.from_ints([@record, 42])?, 0, disk_record.empty())?
  assert decoded.offset == record.len()
  assert decoded.payload == node(record)?
  assert decoded.state.entries.len() == 1
}

test disk_delta_and_absent_previous {
  let first = disk_record.decode(bytes.from_ints([1, 0, 8, 0, 3, 115, 100, 97, 1, 1, 2, 3, 4, 5])?, 0, disk_record.empty())?
  let next = disk_record.decode(bytes.from_ints([1, 1, 3, 1, 1, 1, 1, 1])?, 0, first.state)?
  assert next.payload == """[{"id":"8:0","ioMs":"6","name":"sda","reads":"2","readSectors":"3","writes":"4","writeSectors":"5"}]"""
  let absent = disk_record.State(entries: first.state.entries, previous: null)
  assert disk_record.decode(bytes.from_ints([1, 1, 3, 1, 1, 1, 1, 1])?, 0, absent) is Err(frame_error.FrameError.InvalidFrame {..})
  let absolute = disk_record.decode(bytes.from_ints([1, 1, 0, 1, 2, 3, 4])?, 0, absent)?
  assert absolute.state.entries.len() == 1
}

test disk_rejections_match_node {
  for record in [
    [17],
    [1, 1],
    [1, 0, 8, 0, 0],
    [1, 0, 8, 0, 1, 47],
    [1, 0, 128, 32, 0, 1, 97],
    [1, 0, 8, 0, 1, 97, 64],
    [1, 0, 8, 0, 1, 97, 2, 0, 0, 0, 0],
  ] {
    let expected = node(record)?
    let got = disk_record.decode(bytes.from_ints(record)?, 0, disk_record.empty())
    if expected == "invalid_batch" { assert got is Err(frame_error.FrameError.InvalidBatch {..}) } else { assert expected == "invalid_frame"; assert got is Err(frame_error.FrameError.InvalidFrame {..}) }
  }
}

pure after_numbers(data: Bytes, start: Int, count: Int) -> Result[Int, Error] {
  var cursor = start
  for _ in range(count) { cursor = varint.read(data, cursor)?.offset }
  Ok(cursor)
}

pure disk_start(data: Bytes, start: Int) -> Result[Int, Error] {
  var cursor = start
  let seq = varint.read(data, cursor)?
  let at = varint.read(data, seq.offset)?
  let mono = varint.read(data, at.offset)?
  let present = varint.read(data, mono.offset)?
  let unavailable = varint.read(data, present.offset)?
  let mask = present.value.lo
  cursor = unavailable.offset
  if mask % 2 == 1 {
    let head = bytes.unpack_le(data, 1, offset: cursor)?
    cursor = after_numbers(data, cursor + 1, 4 + head % 2 + head / 2 % 2)?
  }
  if mask / 2 % 2 == 1 { cursor = after_numbers(data, cursor, 3)? }
  if mask / 4 % 2 == 1 {
    let head = bytes.unpack_le(data, 1, offset: cursor)?
    cursor = after_numbers(data, cursor + 1, 4 + 2 * (head % 2))?
    if head / 2 % 2 == 1 { cursor += 1 }
  }
  if mask / 8 % 2 == 1 { cursor = after_numbers(data, cursor + 1, 1)? }
  if mask / 16 % 2 == 1 { cursor = after_numbers(data, cursor, 1)? }
  Ok(cursor)
}

test real_linux_normal_first_disk_matches_node {
  let file = p"fixtures/v2/frames/linux-normal.stb2"
  let data = file.read_bytes()?
  let start = disk_start(data, 39)?
  let raw = run.text node --input-type=module -e $NODE_DISKS $file
  let expected = json.decode(raw)?.require(List[Str])?
  let got = disk_record.decode(data, start, disk_record.empty())?
  assert got.payload == expected[0]
  assert got.offset > start
}

test real_disk_latency_all_samples_match_node {
  let file = p"fixtures/v2/frames/disk-latency.stb2"
  let data = file.read_bytes()?
  let raw = run.text node --input-type=module -e $NODE_DISKS $file
  let expected = json.decode(raw)?.require(List[Str])?
  var offset = 39
  var state = disk_record.empty()
  for value in expected {
    let start = disk_start(data, offset)?
    let got = disk_record.decode(data, start, state)?
    assert got.payload == value
    state = got.state
    offset = got.offset
  }
  assert offset == data.len()
}

test disk_shapes_deltas_and_overflow {
  let max = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let first = disk_record.decode(bytes.from_ints([1, 0, 8, 0, 1, 97, 0, @max, 2, 3, 4])?, 0, disk_record.empty())?
  assert "18446744073709551615" in first.payload
  let values = json.decode(first.payload)?.require_exact(List[disk_metrics.Disk])?
  assert first.payload == disk_metrics.canonical(values)?
  assert disk_record.decode(bytes.from_ints([1, 1, 2, 1, 0, 0, 0])?, 0, first.state) is Err(frame_error.FrameError.InvalidFrame {..})
  assert disk_record.decode(bytes.from_ints([1, 1, 3, 0, 0, 0, 0, 0])?, 0, first.state) is Err(frame_error.FrameError.InvalidFrame {..})
  let reset = disk_record.decode(bytes.from_ints([1, 1, 33, 1, 2, 3, 4, 5, 7])?, 0, first.state)?
  assert "\"inFlight\":\"7\"" in reset.payload
  assert "\"ioMs\":\"5\"" in reset.payload
}

test dictionary_and_duplicate_identity_controls {
  let first = disk_record.decode(bytes.from_ints([1, 0, 8, 0, 1, 97, 0, 1, 2, 3, 4])?, 0, disk_record.empty())?
  assert disk_record.decode(bytes.from_ints([1, 0, 8, 0, 1, 97, 0, 1, 2, 3, 4])?, 0, first.state) is Err(frame_error.FrameError.InvalidFrame {..})
  let duplicate = [2, 0, 8, 0, 1, 97, 0, 1, 2, 3, 4, 0, 8, 0, 1, 98, 0, 1, 2, 3, 4]
  assert disk_record.decode(bytes.from_ints(duplicate)?, 0, disk_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
  assert node(duplicate)? == "invalid_frame"
  assert disk_record.decode(bytes.from_ints([1, 0, 8, 0, 1, 255])?, 0, disk_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
  assert disk_record.decode(bytes.from_ints([1, 0, 8, 0, 1, 47])?, 0, disk_record.empty()) is Err(frame_error.FrameError.InvalidBatch {..})
}

test all_disk_shapes_match_node {
  for bits in range(32) {
    let shape = bits % 2 + bits / 2 % 2 * 4 + bits / 4 % 2 * 8 + bits / 8 % 2 * 16 + bits / 16 * 32
    let count = 4 + bits % 2 + bits / 2 % 2 + bits / 4 % 2 + bits / 8 % 2
    var record = [1, 0, 8, 0, 1, 97, shape]
    for i in range(count) { record += [i + 1] }
    if bits / 16 == 1 { record += [9] }
    let payload = disk_record.decode(bytes.from_ints(record)?, 0, disk_record.empty())?.payload
    assert payload == node(record)?
    let values = json.decode(payload)?.require_exact(List[disk_metrics.Disk])?
    assert payload == disk_metrics.canonical(values)?
  }
}

proc node_multi(tail: List[Int]) -> Result[Str, Error] {
  let input = json.encode(tail)?
  run.text node --input-type=module -e $NODE_MULTI $input
}

test missing_group_preserves_dictionary_not_previous {
  let first = [1, 0, 8, 0, 1, 97, 0, 1, 2, 3, 4]
  let gap = [2, 3, 4, 1, 0, 0, 1, 2, 3, 4]
  let prefix = [3, 1, 2, 3, 32, 0, @first, @gap, 3, 4, 5, 32, 0]
  let decoded = disk_record.decode(bytes.from_ints(first)?, 0, disk_record.empty())?
  let absent = disk_record.State(entries: decoded.state.entries, previous: null)
  let delta = [1, 1, 2, 1, 1, 1, 1]
  assert node_multi([@prefix, @delta])? == "invalid_frame"
  assert disk_record.decode(bytes.from_ints(delta)?, 0, absent) is Err(frame_error.FrameError.InvalidFrame {..})
  let absolute = [1, 1, 0, 5, 6, 7, 8]
  assert disk_record.decode(bytes.from_ints(absolute)?, 0, absent)?.payload == node_multi([@prefix, @absolute])?
}

test delta_shapes_and_in_flight_match_node {
  for bits in range(16) {
    let shape = bits % 2 + bits / 2 % 2 * 4 + bits / 4 % 2 * 8 + bits / 8 % 2 * 16
    let count = 4 + bits % 2 + bits / 2 % 2 + bits / 4 % 2 + bits / 8 % 2
    var first = [1, 0, 8, 0, 1, 97, shape]
    var second = [1, 1, shape + 2 + 32]
    for i in range(count) { first += [i + 1]; second += [1] }
    second += [7]
    let initial = disk_record.decode(bytes.from_ints(first)?, 0, disk_record.empty())?
    let got = disk_record.decode(bytes.from_ints(second)?, 0, initial.state)?
    let frame = [2, 1, 2, 3, 32, 0, @first, 2, 3, 4, 32, 0, @second]
    assert got.payload == node_multi(frame)?
  }
}

test overflow_matches_node {
  let max = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let first = [1, 0, 8, 0, 1, 97, 0, @max, 2, 3, 4]
  let delta = [1, 1, 2, 1, 0, 0, 0]
  let frame = [2, 1, 2, 3, 32, 0, @first, 2, 3, 4, 32, 0, @delta]
  let initial = disk_record.decode(bytes.from_ints(first)?, 0, disk_record.empty())?
  assert disk_record.decode(bytes.from_ints(delta)?, 0, initial.state) is Err(frame_error.FrameError.InvalidFrame {..})
  assert node_multi(frame)? == "invalid_frame"
}
