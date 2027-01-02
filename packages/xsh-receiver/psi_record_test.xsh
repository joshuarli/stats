use psi_record

type Oracle = {groups: List[List[Int]], expected: List[Str?]}

proc reference(groups: List[List[Int]]) -> Result[Oracle, Error] {
  let source = r"""
import { readFileSync } from 'node:fs';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
import { canonicalJson } from './cloudflare/src/protocol.ts';
const groups = JSON.parse(process.argv[1]);
const header = readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0, 38);
const body = groups.flatMap((group, i) => [i + 1, i + 2, i + 3, 128, 1, 0, ...group]);
const frame = decodeFrame(Buffer.from([...header, groups.length, ...body]));
if (!frame.ok) { process.stdout.write(JSON.stringify({groups, expected: []})); }
else process.stdout.write(JSON.stringify({groups, expected: frame.batch.samples.map(wire => { const sample = validateSample(wire); return sample.ok ? canonicalJson(sample.sample.psi) : null; })}));
"""
  let input = json.encode(groups)?
  let output = run.text node --input-type=module -e $source $input
  Ok(json.decode(output)?.require()?)
}

test psi_shapes_and_deltas_match_node {
  for groups in [
    [[1, 0, 0, 1, 127, 0]],
    [[7, 0, 0, 1, 2, 3, 1, 4, 5, 6, 7, 8, 9, 10, 11, 0, 12, 13, 14, 15]],
    [[1, 1, 0, 1, 2, 127, 3, 4, 5, 10], [1, 3, 5, 6, 7, 1, 8, 9, 10, 2]],
    [[2, 0, 1, 2, 3, 4], [2, 2, 4, 5, 6, 7]],
  ] {
    let expected = reference(groups)?
    assert expected.expected.len() == groups.len()
    var previous: psi_record.State? = null
    for i in range(groups.len()) {
      let input = bytes.from_ints([77, @groups[i], 88])?
      let decoded = psi_record.decode(input, 1, previous)?
      assert decoded.offset == input.len() - 1
      assert decoded.valid
      assert decoded.payload == expected.expected[i]
      previous = decoded.state
    }
  }
}

test psi_semantic_error_retains_delta_state {
  let groups = [[1, 0, 128, 194, 215, 47, 0, 0, 5], [1, 2, 0, 0, 0, 1]]
  let expected = reference(groups)?
  assert expected.expected[0] == null
  let first = psi_record.decode(bytes.from_ints(groups[0])?, 0, null)?
  assert !first.valid
  let second = psi_record.decode(bytes.from_ints(groups[1])?, 0, first.state)?
  assert second.valid
  assert second.payload == expected.expected[1]
}

test psi_structural_errors_reject {
  let max = [255,255,255,255,255,255,255,255,255,1]
  for group in [[], [0], [8], [1], [1, 4], [1, 2, 0, 0, 0, 1], [1, 0, 128, 0, 0, 0, 0], [1, 0, 0, 0, 0]] {
    assert psi_record.decode(bytes.from_ints(group)?, 0, null) is Err(_)
    assert (reference([group])?).expected.is_empty()
  }
  let previous = psi_record.decode(bytes.from_ints([1, 0, 0, 0, 0, @max])?, 0, null)?
  let delta = [1, 2, 0, 0, 0, 1]
  assert psi_record.decode(bytes.from_ints(delta)?, 0, previous.state) is Err(_)
  assert (reference([[1, 0, 0, 0, 0, @max], delta])?).expected.is_empty()
  assert psi_record.decode(bytes.from_ints([1, 3, 0, 0, 0, 0, 0, 0, 0, 0])?, 0, previous.state) is Err(_)
}

test psi_fixture_values_match_node {
  let source = r"""
import { readdirSync, readFileSync } from 'node:fs';
import { encodeFrame } from './cloudflare/src/ingest/encode.ts';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
import { canonicalJson } from './cloudflare/src/protocol.ts';
const cases = [];
for (const name of readdirSync('fixtures/v2/sources').filter(name => name.endsWith('.json'))) {
  const input = JSON.parse(readFileSync(`fixtures/v2/sources/${name}`, 'utf8'));
  for (const item of input.samples ?? []) {
    if (item.psi === undefined) continue;
    const sample = { seq: '1', atMs: '2', monoMs: '3', psi: item.psi };
    const frame = encodeFrame({ hostId: input.hostId, bootId: input.bootId, samples: [sample] }, { delta: false });
    const decoded = decodeFrame(frame);
    if (!decoded.ok) throw new Error(decoded.message);
    const result = validateSample(decoded.batch.samples[0]);
    let offset = 39;
    for (let i = 0; i < 5; i++) while (frame[offset++] & 128) {}
    cases.push({ groups: [[...frame.subarray(offset)]], expected: [result.ok ? canonicalJson(result.sample.psi) : null] });
  }
}
process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Oracle])?
  assert cases.len() > 10
  for item in cases {
    let decoded = psi_record.decode(bytes.from_ints(item.groups[0])?, 0, null)?
    assert decoded.offset == item.groups[0].len()
    if item.expected[0] == null { assert !decoded.valid } else {
      assert decoded.valid
      assert decoded.payload == item.expected[0]
    }
  }
}

test psi_average_boundaries_match_node {
  let limit = [255, 193, 215, 47]
  let over = [128, 194, 215, 47]
  for index in range(6) {
    for value in [limit, over] {
      var body = [1, 1]
      for field in range(8) {
        if field == index + (if index > 2 { 1 } else { 0 }) { body += value } else { body += [0] }
      }
      let expected = reference([body])?
      let decoded = psi_record.decode(bytes.from_ints(body)?, 0, null)?
      assert decoded.valid == (value == limit)
      if decoded.valid { assert decoded.payload == expected.expected[0] } else { assert expected.expected[0] == null }
    }
  }
}
