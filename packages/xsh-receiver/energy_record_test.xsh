use energy_record
use frame_error
use varint

const NODE = r"""
import {decodeFrame} from './cloudflare/src/ingest/frame.ts';
import {validateSample} from './cloudflare/src/ingest/sample.ts';
import {canonicalJson} from './cloudflare/src/protocol.ts';
const kind=process.argv[1], records=JSON.parse(process.argv[2]);
const header=[83,84,66,50,2,0,...Array(32).fill(0),records.length];
const mask=kind==='gpu'?[128,8]:[128,16];
const frame=Uint8Array.from([...header,...records.flatMap((r,i)=>[i+1,2,3,...mask,0,...r])]);
const result=decodeFrame(frame);
if(!result.ok) process.stdout.write(JSON.stringify({ok:false,code:result.code,message:result.message,payloads:[]}));
else process.stdout.write(JSON.stringify({ok:true,code:null,message:null,payloads:result.batch.samples.map(s=>{const x=validateSample(s); return x.ok?canonicalJson(x.sample[kind]):null;})}));
"""
const NODE_FIXTURE = r"""
import {readFileSync} from 'node:fs'; import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {canonicalJson} from './cloudflare/src/protocol.ts';
const decoded=decodeFrame(readFileSync(process.argv[1])); if(!decoded.ok) throw new Error(decoded.message); process.stdout.write(JSON.stringify(decoded.batch.samples.map(s=>{const x=validateSample(s); if(!x.ok) throw new Error(x.message); return {gpu:x.sample.gpu===undefined?null:canonicalJson(x.sample.gpu),power:x.sample.power===undefined?null:canonicalJson(x.sample.power)};})));
"""
type Oracle = {ok: Bool, code: Str?, message: Str?, payloads: List[Str?]}
type Fixture = {gpu: Str?, power: Str?}

proc reference(kind: Str, records: List[List[Int]]) -> Result[Oracle, Error] {
  let input = json.encode(records)?
  let output = run.text node --input-type=module -e $NODE $kind $input
  json.decode(output)?.require()
}

test gpu_absolute_and_delta_match_node {
  let max = [255,255,255,255,255,255,255,255,255,1]
  for records in [[[0,0,0]], [[0,@max,7]], [[0,10,20],[1,3,4]], [[0,0,0],[1,@max,@max]]] {
    let expected = reference("gpu", records)?
    assert expected.ok
    var previous: energy_record.Gpu? = null
    for i in range(records.len()) {
      let data = bytes.from_ints([77,@records[i],88])?
      let got = energy_record.decode_gpu(data, 1, previous)?
      assert got.offset == data.len() - 1
      assert got.payload == expected.payloads[i]
      previous = got.state
    }
  }
}

test power_all_shapes_and_delta_match_node {
  for bits in range(1, 16) {
    let shape = bits % 4 + bits / 4 % 2 * 8 + bits / 8 * 16
    let count = shape % 2 + shape / 2 % 2 * 2 + shape / 8 % 2 + shape / 16 * 2
    var first = [shape]
    var second = [shape + 4]
    for i in range(count) { first += [i + 1]; second += [1] }
    let expected = reference("power", [first, second])?
    assert expected.ok
    let start = energy_record.decode_power(bytes.from_ints(first)?, 0, null)?
    let end = energy_record.decode_power(bytes.from_ints(second)?, 0, start.state)?
    assert start.payload == expected.payloads[0]
    assert end.payload == expected.payloads[1]
    assert end.offset == second.len()
  }
}

test malformed_groups_match_node_classification {
  let max = [255,255,255,255,255,255,255,255,255,1]
  assert energy_record.decode_gpu(b"x", -1, null) is Err(frame_error.FrameError.InvalidFrame {..})
  assert energy_record.decode_power(b"x", -1, null) is Err(frame_error.FrameError.InvalidFrame {..})
  for records in [[[]], [[2]], [[1,1,2]], [[0,128,0,1]], [[0,@max,1],[1,1,0]], [[0,255,255,255,255,255,255,255,255,255,2,1]]] {
    let expected = reference("gpu", records)?
    assert !expected.ok and expected.code == "invalid_frame"
    var previous: energy_record.Gpu? = null
    var failed = false
    for record in records {
      let got = energy_record.decode_gpu(bytes.from_ints(record)?, 0, previous)
      if let Ok(value) = got { previous = value.state } else {
        assert got is Err(frame_error.FrameError.InvalidFrame {..})
        if let Err(error) = got { assert error.message == expected.message }
        failed = true
        break
      }
    }
    assert failed
  }
  for records in [[[]], [[0]], [[32]], [[4]], [[1]], [[5,1]], [[1,@max],[5,1]], [[1,1],[6,1,2]]] {
    let expected = reference("power", records)?
    assert !expected.ok and expected.code == "invalid_frame"
    var previous: energy_record.Power? = null
    var failed = false
    for record in records {
      let got = energy_record.decode_power(bytes.from_ints(record)?, 0, previous)
      if let Ok(value) = got { previous = value.state } else {
        assert got is Err(frame_error.FrameError.InvalidFrame {..})
        if let Err(error) = got { assert error.message == expected.message }
        failed = true
        break
      }
    }
    assert failed
  }
}

test real_gpu_power_frames_match_node {
  for name in ["gpu-power", "gpu-power.absolute"] {
    let file = fp"fixtures/v2/frames/{name}.stb2"
    let raw = run.text node --input-type=module -e $NODE_FIXTURE $file
    let expected = json.decode(raw)?.require(List[Fixture])?
    let data = file.read_bytes()?
    var offset = 39
    var previous_gpu: energy_record.Gpu? = null
    var previous_power: energy_record.Power? = null
    for item in expected {
      let seq = varint.read(data, offset)?
      let at = varint.read(data, seq.offset)?
      let mono = varint.read(data, at.offset)?
      let present = varint.read(data, mono.offset)?
      let unavailable = varint.read(data, present.offset)?
      offset = unavailable.offset
      var gpu: energy_record.Gpu? = null
      var power: energy_record.Power? = null
      if present.value.lo / 1024 % 2 == 1 {
        let found = energy_record.decode_gpu(data, offset, previous_gpu)?
        assert found.payload == item.gpu
        offset = found.offset
        gpu = found.state
      } else { assert item.gpu == null }
      if present.value.lo / 2048 % 2 == 1 {
        let found = energy_record.decode_power(data, offset, previous_power)?
        assert found.payload == item.power
        offset = found.offset
        power = found.state
      } else { assert item.power == null }
      previous_gpu = gpu
      previous_power = power
    }
    assert offset == data.len()
  }
}

test linux_power_first_samples_match_node {
  let file = p"fixtures/v2/frames/linux-power.stb2"
  let raw = run.text node --input-type=module -e $NODE_FIXTURE $file
  let expected = json.decode(raw)?.require(List[Fixture])?
  let data = file.read_bytes()?
  var offset = 39
  var previous: energy_record.Power? = null
  for i in range(3) {
    let seq = varint.read(data, offset)?
    let at = varint.read(data, seq.offset)?
    let mono = varint.read(data, at.offset)?
    let present = varint.read(data, mono.offset)?
    let unavailable = varint.read(data, present.offset)?
    let found = energy_record.decode_power(data, unavailable.offset, previous)?
    assert found.payload == expected[i].power
    offset = found.offset
    previous = found.state
  }
}

test power_full_u64_and_zero_delta_match_node {
  let max = [255,255,255,255,255,255,255,255,255,1]
  for bits in range(1, 16) {
    let shape = bits % 4 + bits / 4 % 2 * 8 + bits / 8 * 16
    let count = shape % 2 + shape / 2 % 2 * 2 + shape / 8 % 2 + shape / 16 * 2
    var first = [shape]
    var second = [shape + 4]
    for _ in range(count) { first += max; second += [0] }
    let expected = reference("power", [first, second])?
    assert expected.ok
    let start = energy_record.decode_power(bytes.from_ints(first)?, 0, null)?
    let end = energy_record.decode_power(bytes.from_ints(second)?, 0, start.state)?
    assert start.payload == expected.payloads[0]
    assert end.payload == expected.payloads[1]
  }
}
