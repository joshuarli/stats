use frame_error
use system_record
use wire

type ExpectedSample = {seq: Str, payload: Str?}
type ExpectedFrame = {name: Str, decoded: Bool, code: Str, hostId: Str, bootId: Str, samples: List[ExpectedSample]}

const NODE = r"""
import { readdirSync, readFileSync } from 'node:fs';
import { decodeFrame } from './cloudflare/src/ingest/frame.ts';
import { validateSample } from './cloudflare/src/ingest/sample.ts';
import { canonicalJson } from './cloudflare/src/protocol.ts';

const names = readdirSync('fixtures/v2/frames').filter(name => name.endsWith('.stb2')).sort();
const frames = names.map(name => {
  const result = decodeFrame(readFileSync(`fixtures/v2/frames/${name}`));
  if (!result.ok) return { name, decoded: false, code: result.code, hostId: '', bootId: '', samples: [] };
  const samples = result.batch.samples.map(wire => {
    const checked = validateSample(wire);
    return { seq: wire.seq.toString(), payload: checked.ok ? canonicalJson(checked.sample) : null };
  });
  return { name, decoded: true, code: '', hostId: result.batch.hostId, bootId: result.batch.bootId, samples };
});
process.stdout.write(JSON.stringify(frames));
"""

test every_stb2_frame_matches_node_decode_and_sample_validation [process, fs, error] {
  let names = [entry.name for entry in fs.children(p"fixtures/v2/frames")? if entry.kind == "file" and entry.name.ends_with(".stb2")] |> sort()
  let output = run.text node --input-type=module -e $NODE
  let expected = json.decode(output)?.require(List[ExpectedFrame])?
  assert !names.is_empty()
  assert names.len() == expected.len()
  let mismatches: List[Str] = collect {
    for i in range(names.len()) {
      let fixture = expected[i]
      yield f"fixture order mismatch at {i}" when names[i] != fixture.name
      let decoded = wire.decode(fp"fixtures/v2/frames/{fixture.name}".read_bytes()?)
      if !fixture.decoded {
        let code = match decoded {
          Ok(_) => "accepted"
          Err(frame_error.FrameError.UnknownVersion {..}) => "unknown_version"
          Err(frame_error.FrameError.InvalidBatch {..}) => "invalid_batch"
          Err(system_record.SystemError.InvalidBatch {..}) => "invalid_batch"
          Err(frame_error.FrameError.InvalidFrame {..}) => "invalid_frame"
          Err(_) => "unexpected_error"
        }
        yield f"{fixture.name}: Node {fixture.code}, XSH {code}" when code != fixture.code
      } else {
        if let Ok(batch) = decoded {
          yield f"{fixture.name}: host ID differs" when batch.host_id != fixture.hostId
          yield f"{fixture.name}: boot ID differs" when batch.boot_id != fixture.bootId
          if batch.samples.len() != fixture.samples.len() {
            yield f"{fixture.name}: sample count differs"
          } else {
            for j in range(fixture.samples.len()) {
              let expected_sample = fixture.samples[j]
              let actual_sample = batch.samples[j]
              if actual_sample.seq != expected_sample.seq { yield f"{fixture.name}: seq differs at sample {j}" }
              if expected_sample.payload == null {
                if actual_sample.sample != null { yield f"{fixture.name}: Node-rejected sample {j} accepted" }
              } else if actual_sample.sample == null {
                yield f"{fixture.name}: Node-valid sample {j} rejected"
              } else if actual_sample.sample.payload != expected_sample.payload {
                yield f"{fixture.name}: canonical payload differs at sample {j}"
              }
            }
          }
        } else { yield f"{fixture.name}: XSH rejected Node-valid frame" }
      }
    }
  }
  fail f"{mismatches.len()} corpus mismatches: {mismatches.join(", ")}" unless mismatches.is_empty()
}
