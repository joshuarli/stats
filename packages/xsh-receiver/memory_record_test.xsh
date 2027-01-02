use memory_record

const ORACLE = r"""
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
const records = JSON.parse(process.argv[1]);
const header = [83,84,66,50,2,0,...Array(32).fill(0),records.length];
const frame = Uint8Array.from([...header,...records.flatMap((r,i)=>[i+1,2,3,4,0,...r])]);
const result = decodeFrame(frame);
if (!result.ok) { process.stdout.write(JSON.stringify({ok:false, payloads:[]})); }
else {
  const canonical = value => value === null || typeof value !== 'object' ? value : Array.isArray(value) ? value.map(canonical) : Object.fromEntries(Object.entries(value).sort(([a],[b]) => a.localeCompare(b)).map(([k,v]) => [k,canonical(v)]));
  const payloads = result.batch.samples.map(sample => { const validated = validateSample(sample); return validated.ok ? JSON.stringify(canonical(validated.sample.mem)) : null; });
  process.stdout.write(JSON.stringify({ok:true,payloads}));
}
"""
type Oracle = {ok: Bool, payloads: List[Str?]}
type FixtureRecord = {record: List[Int], payload: Str}

test fixture_memory_values_match_node [process, error] {
  let source = r"""
import { readFileSync } from 'node:fs';
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
const names = ['macos-backlog-16', 'random-011'];
const canonical = value => value === null || typeof value !== 'object' ? value : Array.isArray(value) ? value.map(canonical) : Object.fromEntries(Object.entries(value).sort(([a],[b]) => a.localeCompare(b)).map(([k,v]) => [k,canonical(v)]));
const records = [];
for (const name of names) {
  const batch = JSON.parse(readFileSync(`fixtures/v2/sources/${name}.json`));
  for (const sample of batch.samples.filter(sample => sample.mem)) {
    const frame = encodeFrame({hostId:batch.hostId,bootId:batch.bootId,samples:[{seq:'1',atMs:'2',monoMs:'3',mem:sample.mem}]});
    const decoded = decodeFrame(frame);
    if (!decoded.ok) throw new Error(decoded.message);
    const validated = validateSample(decoded.batch.samples[0]);
    if (!validated.ok) throw new Error(validated.message);
    records.push({record:[...frame.slice(44)],payload:JSON.stringify(canonical(validated.sample.mem))});
  }
}
process.stdout.write(JSON.stringify(records));
"""
  let output = run.text node --input-type=module -e $source
  let records = json.decode(output)?.require(List[FixtureRecord])?
  assert records.len() > 16
  for record in records {
    let data = bytes.from_ints(record.record)?
    let decoded = memory_record.decode(data, 0, null)?
    assert decoded.offset == data.len()
    assert decoded.payload == record.payload
  }
}

test node_memory_records_match [process, error] {
  let max = [255,255,255,255,255,255,255,255,255,1]
  let vectors = [
    [[0,1,2,3,4]],
    [[1,1,2,3,4,5,6]],
    [[2,1,2,3,4,0]],
    [[2,1,2,3,4,1]],
    [[3,1,2,3,4,5,6,2]],
    [[3,@max,@max,@max,@max,0,0,2]],
    [[1,1,2,3,4,5,6],[5,9,8,7,6,1,2]],
    [[1,1,2,3,4,0,0],[5,1,1,1,1,@max,@max]],
  ]
  for records in vectors {
    let input = json.encode(records)?
    let output = run.text node --input-type=module -e $ORACLE $input
    let expected = json.decode(output)?.require(Oracle)?
    assert expected.ok
    var previous: memory_record.Swap? = null
    for i in range(records.len()) {
      let record = records[i]
      let raw = bytes.from_ints([77,@record,88])?
      let result = memory_record.decode(raw, 1, previous)?
      assert result.offset == raw.len() - 1
      assert result.payload == expected.payloads[i]
      previous = result.swap
    }
  }
}

test malformed_records_match_node [process, error] {
  let max = [255,255,255,255,255,255,255,255,255,1]
  let cases = [
    [[8]], [[4,1,2,3,4]], [[6,1,2,3,4]], [[1,1,2,3,4,5]],
    [[2,1,2,3,4]], [[2,1,2,3,4,3]], [[0,128,0,2,3,4]],
    [[0,255,255,255,255,255,255,255,255,255,2,2,3,4]], [[0,@max,2,3]],
    [[5,1,2,3,4,1,1]],
    [[1,1,2,3,4,5,6],[0,1,2,3,4],[5,1,2,3,4,1,1]],
    [[1,1,2,3,4,@max,0],[5,1,2,3,4,1,0]],
  ]
  for records in cases {
    let input = json.encode(records)?
    let output = run.text node --input-type=module -e $ORACLE $input
    let expected = json.decode(output)?.require(Oracle)?
    assert !expected.ok
    var previous: memory_record.Swap? = null
    var failed = false
    for record in records {
      let decoded = memory_record.decode(bytes.from_ints(record)?, 0, previous)
      if let Ok(value) = decoded { previous = value.swap } else { failed = true; break }
    }
    assert failed
  }
  assert memory_record.decode(b"", 0, null) is Err(_)
  assert memory_record.decode(b"x", -1, null) is Err(_)
}
