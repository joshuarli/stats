use block_record

const NODE = """import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; import {readFileSync} from 'node:fs'; const frame=readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0,39); const r=decodeFrame(Buffer.concat([frame,Buffer.from([1,2,3,128,4,0]),Buffer.from(JSON.parse(process.argv[1]))])); if(!r.ok) process.stdout.write('frame'); else {const s=validateSample(r.batch.samples[0]); process.stdout.write(s.ok ? canonicalJson(s.sample.block) : 'sample');}"""

test fixture_matches_node [fs, process, error] {
  for fixture in [{name: "block-histogram", start: 51, end: 78}, {name: "linux-normal", start: 296, end: 321}, {name: "linux-normal-system", start: 397, end: 422}] {
    let file = fp"fixtures/v2/frames/{fixture.name}.stb2"
    let frame = file.read_bytes()?
    let got = block_record.decode(frame, fixture.start)?
    let node = run.text node --input-type=module -e "import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts'; import {readFileSync} from 'node:fs'; const r=decodeFrame(readFileSync(process.argv[1])); const s=validateSample(r.batch.samples[0]); process.stdout.write(canonicalJson(s.sample.block));" $file
    assert got.valid
    assert got.payload == node
    assert got.offset == fixture.end
    for end in range(fixture.end) {
      if end >= fixture.start { assert block_record.decode(frame[..end], fixture.start) is Err(_) }
    }
  }
}

test semantic_and_structural_controls_match_node [process, error] {
  let zero = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  let wrong = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  let maximum = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let large = [@maximum, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, @maximum, @maximum, 0, @maximum]
  let overflow = [@maximum, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, @maximum, @maximum, 0, @maximum]
  let invalid_bounds = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 1]
  let empty_total = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]
  let max_exceeds_total = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 2]
  for values in [zero, wrong, large, overflow, invalid_bounds, empty_total, max_exceeds_total] {
    let input = json.encode(values)?
    let node = run.text node --input-type=module -e $NODE $input
    let got = block_record.decode(bytes.from_ints(values)?, 0)?
    assert (if got.valid { got.payload } else { "sample" }) == node
  }
  for values in [[0], [128, 0], [255, 255, 255, 255, 255, 255, 255, 255, 255, 2]] {
    let input = json.encode(values)?
    assert (run.text node --input-type=module -e $NODE $input) == "frame"
    assert block_record.decode(bytes.from_ints(values)?, 0) is Err(_)
  }
}
