use wire

type Source = {hostId: Str, bootId: Str, samples: List[Any]}
type OracleFrame = {frame: List[Int], expected: List[Str?]}

test uptime_frames_match_node {
  let source = r"""
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
const cpu = { user: '1', system: '2', idle: '3', total: '6' };
const sample = (seq, values) => ({ seq: String(seq), atMs: String(seq + 100), monoMs: String(seq + 10), ...values });
const groups = [
  [sample(1, { uptimeMs: '0' }), sample(2, { uptimeMs: '18446744073709551615', cpuCount: 4096 })],
  [sample(1, { cpu, uptimeMs: '4294967295', cpuCount: 1 }), sample(2, { cpu, uptimeMs: '4294967296', cpuCount: 4 }), sample(3, { cpu, uptimeMs: '3' })],
  [sample(1, { uptimeMs: '4', cpuCount: 0 }), sample(2, { uptimeMs: '5', cpuCount: 4097 }), sample(3, { uptimeMs: '6', cpuCount: 2 })],
  [sample(1, { cpuCount: 1 }), sample(2, { cpu, uptimeMs: '8' }), sample(3, { cpu }), sample(4, { uptimeMs: '9' })]
];
const canonical = value => value === null || typeof value !== 'object' ? value : Array.isArray(value) ? value.map(canonical) : Object.fromEntries(Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([k, v]) => [k, canonical(v)]));
const cases = [];
for (const samples of groups) for (const delta of [false, true]) {
  const frame = encodeFrame({ hostId: 'h_0123456789abcdef0123456789abcdef', bootId: '3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f', samples }, { delta });
  const decoded = decodeFrame(frame);
  if (!decoded.ok) throw new Error(decoded.message);
  const expected = decoded.batch.samples.map(item => { const result = validateSample(item); return result.ok ? JSON.stringify(canonical(result.sample)) : null; });
  cases.push({ frame: [...frame], expected });
}
process.stdout.write(JSON.stringify(cases));
"""
  let file = module.path()
  assert file != null
  let root = file.parent().parent().parent()
  let output = cd (root) { run.text node --input-type=module -e $source }?
  let cases = json.decode(output)?.require(List[OracleFrame])?
  assert cases.len() == 8
  for item in cases {
    let batch = wire.decode(bytes.from_ints(item.frame)?)?
    assert batch.samples.len() == item.expected.len()
    for i in range(item.expected.len()) {
      let sample = batch.samples[i].sample
      if item.expected[i] == null { assert sample == null } else { assert sample != null; assert sample.payload == item.expected[i] }
    }
  }
}

test uptime_malformed_frames_fail_whole {
  let header = p"fixtures/v2/frames/minimal.stb2".read_bytes()?[..39]
  for body in [[1, 2, 3, 8, 0], [1, 2, 3, 8, 0, 2, 1], [1, 2, 3, 8, 0, 1, 1], [1, 2, 3, 8, 0, 0, 128, 0], [1, 2, 3, 2, 0, 0]] {
    assert wire.decode(bytes.concat([header, bytes.from_ints(body)?])) is Err(_)
  }
  let max = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let first = [1, 2, 3, 8, 0, 0, @max]
  let second = [2, 3, 4, 8, 0, 1, 1]
  assert wire.decode(bytes.concat([header[..38], bytes.from_ints([2, @first, @second])?])) is Err(_)
}

test minimal_fixture_matches_canonical_sample {
  let root = p"fixtures/v2"
  let source = json.read(root / "sources/minimal.json")?.require(Source)?
  let frame = (root / "frames/minimal.stb2").read_bytes()?
  let batch = wire.decode(frame)?
  assert batch.host_id == source.hostId
  assert batch.boot_id == source.bootId
  assert batch.samples.len() == 1
  let sample = batch.samples[0].sample
  assert sample != null
  assert sample.payload == json.encode(source.samples[0])?
  assert sample.seq == "900000"
  assert sample.at_ms == 1793510400000
  assert sample.mono_ms == 900000000
}

test cpu_delta_uses_previous_sample {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let delta = bytes.from_ints([1, 2, 3, 1, 0, 7, 1, 2, 3, 4, 5, 6])?
  let pair = bytes.concat([frame[..38], bytes.from_ints([2])?, frame[39..], delta])
  let batch = wire.decode(pair)?
  assert batch.samples.len() == 2
  let sample = batch.samples[1].sample
  assert sample != null
  assert sample.payload == "{\"atMs\":\"2\",\"cpu\":{\"idle\":\"90000003\",\"iowait\":\"100004\",\"steal\":\"5\",\"system\":\"2000002\",\"total\":\"93100006\",\"user\":\"1000001\"},\"monoMs\":\"3\",\"seq\":\"1\"}"
  let no_base = bytes.concat([frame[..39], delta])
  assert wire.decode(no_base) is Err(_)
}

test cpu_u64_counters_and_overflow {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let max = bytes.from_ints([1, 2, 3, 1, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1, 0, 0, 0])?
  let single = bytes.concat([frame[..39], max])
  let sample = wire.decode(single)?.samples[0].sample
  assert sample != null
  assert sample.payload == "{\"atMs\":\"2\",\"cpu\":{\"idle\":\"0\",\"system\":\"0\",\"total\":\"0\",\"user\":\"18446744073709551615\"},\"monoMs\":\"3\",\"seq\":\"1\"}"
  let delta = bytes.from_ints([2, 3, 4, 1, 0, 4, 1, 0, 0, 0])?
  assert wire.decode(bytes.concat([frame[..38], bytes.from_ints([2])?, max, delta])) is Err(_)
}

test partial_acceptance_preserves_wire_predecessors {
  let root = p"fixtures/v2"
  let source = json.read(root / "sources/partial-acceptance.json")?.require(Source)?
  let batch = wire.decode((root / "frames/partial-acceptance.stb2").read_bytes()?)?
  assert batch.samples.len() == 4
  assert batch.samples[0].seq == "1" and batch.samples[0].sample == null
  assert batch.samples[2].seq == "9007199254740992" and batch.samples[2].sample == null
  for i in [1, 3] {
    let sample = batch.samples[i].sample
    assert sample != null
    assert sample.payload == json.encode(source.samples[i])?
  }
}

test cpu_shapes_are_decoded_in_wire_order {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  for shape in range(4) {
    var values = [11, 22, 33]
    if shape % 2 == 1 { values += [44] }
    if shape / 2 == 1 { values += [55] }
    values += [66]
    let input = bytes.concat([frame[..39], bytes.from_ints([1, 2, 3, 1, 0, shape, @values])?])
    let sample = wire.decode(input)?.samples[0].sample
    assert sample != null
    var cpu: Map[Str] = {user: "11", system: "22", idle: "33", total: "66"}
    if shape % 2 == 1 { cpu["iowait"] = "44" }
    if shape / 2 == 1 { cpu["steal"] = "55" }
    assert sample.payload == json.encode({seq: "1", atMs: "2", monoMs: "3", cpu})?
    let increments = [1 for _ in values]
    let pair = bytes.concat([frame[..38], bytes.from_ints([2, 1, 2, 3, 1, 0, shape, @values, 2, 3, 4, 1, 0, shape + 4, @increments])?])
    let next = wire.decode(pair)?.samples[1].sample
    assert next != null
    cpu["user"] = "12"
    cpu["system"] = "23"
    cpu["idle"] = "34"
    cpu["total"] = "67"
    if shape % 2 == 1 { cpu["iowait"] = "45" }
    if shape / 2 == 1 { cpu["steal"] = "56" }
    assert next.payload == json.encode({seq: "2", atMs: "3", monoMs: "4", cpu})?
  }
}

test sample_validation_keeps_sequence_and_other_samples {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let header = frame[..39]
  let cpu = [0, 11, 22, 33, 66]
  for count in [[0], [1], [128, 32], [129, 32]] {
    let input = bytes.concat([header, bytes.from_ints([1, 2, 3, 17, 0, @cpu, @count])?])
    let entry = wire.decode(input)?.samples[0]
    assert entry.seq == "1"
    if count == [1] or count == [128, 32] { assert entry.sample != null } else { assert entry.sample == null }
  }
  let wide = [128, 128, 128, 128, 128, 128, 128, 16]
  for fields in [[@wide, 2, 3], [1, @wide, 3], [1, 2, @wide]] {
    let entry = wire.decode(bytes.concat([header, bytes.from_ints([@fields, 1, 0, @cpu])?]))?.samples[0]
    assert entry.sample == null
  }
  let empty = bytes.concat([header, bytes.from_ints([1, 2, 3, 16, 0, 1])?])
  assert wire.decode(empty)?.samples[0].sample == null
}

test malformed_frames_fail_whole {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  for i in range(frame.len()) { assert wire.decode(frame[..i]) is Err(_) }
  assert wire.decode(bytes.concat([frame, b"x"])) is Err(_)
  assert wire.decode(bytes.concat([frame[..5], bytes.from_ints([1])?, frame[6..]])) is Err(_)
  for mask in [1, 16] {
    let invalid = bytes.concat([frame[..54], bytes.from_ints([mask])?, frame[55..]])
    assert wire.decode(invalid) is Err(_)
  }
}

test unavailable_load_is_distinct_from_an_invalid_group_mask {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let missing = bytes.concat([frame[..54], bytes.from_ints([2])?, frame[55..]])
  let item = wire.decode(missing)?.samples[0].sample
  assert item != null
  let fields = json.decode(item.payload)?.require(Record)?
  assert fields.get("unavailable")?.require(List[Str])? == ["load"]
  assert "cpu" in fields
  assert "load" not in fields
}

test acknowledgment_matches_corpus_and_preserves_u64 {
  let root = p"fixtures/v2/frames/acks"
  assert wire.ack(2, 0, [])? == (root / "all-accepted.sta2").read_bytes()?
  assert wire.ack(0, 2, [])? == (root / "all-duplicates.sta2").read_bytes()?
  assert wire.ack(2, 0, [wire.Rejection("1", .InvalidSample), wire.Rejection("9007199254740992", .InvalidSample)])? == (root / "partial.sta2").read_bytes()?
  assert wire.ack(8, 4, [wire.Rejection(s, .Conflict) for s in ["12", "13", "14", "15"]])? == (root / "sixteen.sta2").read_bytes()?
  assert wire.ack(0, 1, [wire.Rejection("10", .InvalidSample), wire.Rejection("11", .TooOld), wire.Rejection("12", .Conflict)])? == (root / "every-code.sta2").read_bytes()?
  assert wire.ack(1, 0, [wire.Rejection("18446744073709551615", .InvalidSample)])? == (root / "u64-max-seq.sta2").read_bytes()?
  assert wire.ack(1, 0, [wire.Rejection("7", .InvalidSample), wire.Rejection("7", .Conflict)])? == (root / "repeated-rejected-sequence.sta2").read_bytes()?
  assert wire.ack(1, 0, [wire.Rejection("18446744073709551615", .Conflict)])? == bytes.from_ints([83,84,65,50,2,1,0,1,255,255,255,255,255,255,255,255,255,1,3])?
  assert wire.ack(1, 0, [wire.Rejection("7", .Conflict), wire.Rejection("7", .Conflict)])? == bytes.from_ints([83,84,65,50,2,1,0,2,7,3,7,3])?
  assert wire.ack(1, 0, [wire.Rejection("18446744073709551616", .Conflict)]) is Err(_)
  assert wire.ack(1, 0, [wire.Rejection("01", .Conflict)]) is Err(_)
  assert json.decode("""{"seq":"1","code":"unknown"}""")?.require(wire.Rejection) is Err(_)
  assert wire.ack(0, 0, [wire.Rejection("1", .Conflict)]) is Err(_)
  assert wire.ack(16, 1, []) is Err(_)
}

test rejection_json_preserves_protocol_codes {
  for value in ["invalid_sample", "too_old", "conflict"] {
    let json_text = f"""{{"code":"{value}","seq":"42"}}"""
    let rejection = json.decode(json_text)?.require(wire.Rejection)?
    assert json.encode(rejection)? == json_text
  }
}
