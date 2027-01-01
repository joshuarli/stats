use frame_error
use service_record

proc node(groups: List[List[Int]]) -> Result[Str, Error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {decodeFrame} from './cloudflare/src/ingest/frame.ts';
import {validateSample} from './cloudflare/src/ingest/sample.ts';
import {canonicalJson} from './cloudflare/src/protocol.ts';
const groups=JSON.parse(process.argv[1]);
const header=readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0,38);
const body=groups.flatMap((group,i)=>[i+1,i+2,i+3,128,32,0,...group]);
const result=decodeFrame(Buffer.concat([header,Buffer.from([groups.length,...body])]));
if (!result.ok) process.stdout.write(result.code);
else { const sample=validateSample(result.batch.samples.at(-1)); process.stdout.write(sample.ok ? canonicalJson(sample.sample.services) : 'sample-error'); }
"""
  let input = json.encode(groups)?
  run.text node --input-type=module -e $source $input
}

proc native(groups: List[List[Int]]) -> Result[Str, Error] {
  var state = service_record.empty()
  var result = ""
  for group in groups {
    match service_record.decode(bytes.from_ints([@group, 42])?, 0, state) {
      Ok(found) => {
        assert found.offset == group.len()
        state = found.state
        result = found.payload
      }
      Err(error) => {
        match error {
          frame_error.FrameError.InvalidFrame {..} => return "invalid_frame"
          frame_error.FrameError.InvalidBatch {..} => return "invalid_batch"
          else => fail "unexpected error"
        }
      }
    }
  }
  Ok(result)
}

test absolute_and_delta_shapes_match_node [process, fs, error] {
  for shape in [0, 1, 3, 4, 5, 7] {
    let count = 1 + shape % 2 + shape / 2 % 2 + 4 * (shape / 4 % 2)
    var first = [1, 0, 3, 97, 112, 112, shape]
    var second = [1, 1, shape + 8]
    for i in range(count) { first += [i + 1]; second += [1] }
    assert native([first])? == node([first])?
    assert native([first, second])? == node([first, second])?
  }
  for record in [[0], [1, 0, 3, 97, 112, 112, 16], [2, 0, 1, 97, 0, 1, 0, 1, 98, 16]] {
    assert native([record])? == node([record])?
  }
}

test missing_predecessors_and_rejections_match_node [process, fs, error] {
  let first = [1, 0, 1, 97, 0, 1]
  let maximum = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  let big = [1, 0, 1, 97, 0, @maximum]
  for groups in [
    [[17]], [[1, 1]], [[1, 0, 0]], [[1, 0, 1, 47]], [[1, 0, 1, 255]],
    [[1, 0, 1, 97, 32]], [[1, 0, 1, 97, 17]], [[1, 0, 1, 97, 2]],
    [[1, 0, 1, 97, 8]], [[1, 0, 1, 97, 0, 128, 0]],
    [[2, 0, 1, 97, 16, 1]], [first, [1, 0, 1, 97]],
    [first, [1, 1, 12]], [big, [1, 1, 8, 1]],
    [[1, 0, 1, 97, 16], [1, 1, 8, 1]],
    [first, [0], [1, 1, 8, 1]],
  ] {
    assert native(groups)? == node(groups)?
  }
  let first_result = service_record.decode(bytes.from_ints(first)?, 0, service_record.empty())?
  let gap = service_record.State(entries: first_result.state.entries, previous: null)
  assert service_record.decode(bytes.from_ints([1, 1, 8, 1])?, 0, gap) is Err(frame_error.FrameError.InvalidFrame {..})
  let next = service_record.decode(bytes.from_ints([1, 1, 0, 2])?, 0, gap)?
  assert next.payload == """[{"cpuUsec":"2","name":"a"}]"""
}

test memory_shape_changes_do_not_break_cpu_delta [process, fs, error] {
  let first = [1, 0, 1, 97, 1, 5, 10]
  for second in [[1, 1, 8, 2], [1, 1, 11, 2, 20, 30], [1, 1, 9, 2, 30]] {
    assert native([first, second])? == node([first, second])?
  }
}

test absent_group_preserves_dictionary_only [process, fs, error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {decodeFrame} from './cloudflare/src/ingest/frame.ts';
import {validateSample} from './cloudflare/src/ingest/sample.ts';
import {canonicalJson} from './cloudflare/src/protocol.ts';
const header=readFileSync('fixtures/v2/frames/minimal.stb2').subarray(0,38);
const first=[1,2,3,128,32,0,1,0,1,97,0,1];
const gap=[2,3,4,1,0,0,1,2,3,4];
const last=[3,4,5,128,32,0,...JSON.parse(process.argv[1])];
const result=decodeFrame(Buffer.concat([header,Buffer.from([3,...first,...gap,...last])]));
if (!result.ok) process.stdout.write(result.code);
else { const sample=validateSample(result.batch.samples[2]); process.stdout.write(sample.ok ? canonicalJson(sample.sample.services) : 'sample-error'); }
"""
  let first = service_record.decode(bytes.from_ints([1, 0, 1, 97, 0, 1])?, 0, service_record.empty())?
  let state = service_record.State(entries: first.state.entries, previous: null)
  let absolute = [1, 1, 0, 2]
  let absolute_json = json.encode(absolute)?
  let expected = run.text node --input-type=module -e $source $absolute_json
  assert service_record.decode(bytes.from_ints(absolute)?, 0, state)?.payload == expected
  let delta = [1, 1, 8, 2]
  let delta_json = json.encode(delta)?
  let rejected = run.text node --input-type=module -e $source $delta_json
  assert rejected == "invalid_frame"
  assert service_record.decode(bytes.from_ints(delta)?, 0, state) is Err(frame_error.FrameError.InvalidFrame {..})
}

test every_service_delta_counter_checks_overflow [process, fs, error] {
  let maximum = [255, 255, 255, 255, 255, 255, 255, 255, 255, 1]
  for target in range(5) {
    var first = [1, 0, 1, 97, 4]
    var next = [1, 1, 12]
    for i in range(5) {
      if i == target { first += maximum; next += [1] } else { first += [0]; next += [0] }
    }
    assert native([first])? == node([first])?
    assert native([first, next])? == "invalid_frame"
    assert native([first, next])? == node([first, next])?
  }
  for record in [[1, 0, 1, 97], [1, 0, 1, 97, 0], [1, 0, 1, 97, 1, 1], [1, 0, 1, 97, 4, 1, 2, 3, 4]] {
    assert node([record])? == "invalid_frame"
    assert service_record.decode(bytes.from_ints(record)?, 0, service_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
  }
}

type Trace = {start: Int, end: Int, present: Bool, payload: Str}

proc traces(name: Str) -> Result[List[Trace], Error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import {stripTypeScriptTypes} from 'node:module';
import {validateSample} from './cloudflare/src/ingest/sample.ts';
import {canonicalJson} from './cloudflare/src/protocol.ts';
let source=readFileSync('cloudflare/src/ingest/frame.ts','utf8');
for (const file of ['protocol.ts','limits.ts']) source=source.replace(`../${file}`,pathToFileURL(`${process.cwd()}/cloudflare/src/${file}`).href);
const original='const services = on(GROUP.services) ? readServices(reader, dictionaries.services, previous?.services) : undefined;';
if (!source.includes(original)) throw new Error('service reader not found');
source=source.replace(original,`const serviceStart=reader.offset; ${original} globalThis.serviceTraces.push({start:serviceStart,end:reader.offset,present:services!==undefined});`);
globalThis.serviceTraces=[];
const {decodeFrame}=await import(`data:text/javascript,${encodeURIComponent(stripTypeScriptTypes(source))}`);
const result=decodeFrame(readFileSync(`fixtures/v2/frames/${process.argv[1]}.stb2`));
if (!result.ok) throw new Error(result.message);
process.stdout.write(JSON.stringify(globalThis.serviceTraces.map((trace,i)=>{
  const sample=validateSample(result.batch.samples[i]);
  if (!sample.ok) throw new Error('invalid sample');
  return {...trace,payload:trace.present ? canonicalJson(sample.sample.services) : ''};
})));
"""
  let output = run.text node --input-type=module -e $source $name
  Ok(json.decode(output)?.require()?)
}

test real_service_frames_match_node [process, fs, error] {
  for name in ["services", "services-boundaries"] {
    let data = fp"fixtures/v2/frames/{name}.stb2".read_bytes()?
    var state = service_record.empty()
    var seen = 0
    for trace in traces(name)? {
      if trace.present {
        let found = service_record.decode(data, trace.start, state)?
        assert found.offset == trace.end
        assert found.payload == trace.payload
        state = found.state
        seen += 1
      } else {
        state = service_record.State(entries: state.entries, previous: null)
      }
    }
    assert seen > 0
  }
}
