use frame_error
use system_record

const NODE = """import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {readFileSync} from 'node:fs'; const r=decodeFrame(readFileSync(process.argv[1])); if(!r.ok) process.exit(1); process.stdout.write(JSON.stringify(r.batch.system));"""
const NODE_CODE = """import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {readFileSync} from 'node:fs'; const r=decodeFrame(readFileSync(process.argv[1])); process.stdout.write(r.ok ? 'ok' : r.code);"""
type NodeSystem = {agent: Str, hostname: Str, kernel: Str, arch: Str, threads: Int, os: Str?, model: Str?, cores: Int?, sockets: Int?, maxMhz: Int?}

test fixtures_match_node_and_record_boundary [fs, process, error] {
  for name in ["system", "linux-normal-system"] {
    let file = fp"fixtures/v2/frames/{name}.stb2"
    let frame = file.read_bytes()?
    let got = system_record.decode(frame, 39)?
    assert got.offset == 140
    let expected = run.text node --input-type=module -e $NODE $file
    let node = json.decode(expected)?.require(NodeSystem)?
    assert got.system == system_record.System(agent: node.agent, hostname: node.hostname, kernel: node.kernel, arch: node.arch, threads: node.threads, os: node.os, model: node.model, cores: node.cores, sockets: node.sockets, max_mhz: node.maxMhz)
    for end in range(140) {
      if end >= 39 { assert system_record.decode(frame[..end], 39) is Err(_) }
    }
  }
}

test exact_bytes_and_invalid_controls [error] {
  let minimal = bytes.from_ints([0, 1, 97, 1, 98, 1, 107, 1, 120, 1, 42])?
  let got = system_record.decode(minimal, 0)?
  assert got.offset == 10
  assert got.system == system_record.System(agent: "a", hostname: "b", os: null, kernel: "k", arch: "x", threads: 1, model: null, cores: null, sockets: null, max_mhz: null)
  assert system_record.decode(bytes.from_ints([32])?, 0) is Err(_)
  assert system_record.decode(bytes.from_ints([0, 1, 0, 1, 98, 1, 107, 1, 120, 1])?, 0) is Err(_)
  assert system_record.decode(bytes.from_ints([0, 1, 255, 1, 98, 1, 107, 1, 120, 1])?, 0) is Err(_)
  assert system_record.decode(bytes.from_ints([0, 1, 97, 1, 98, 1, 107, 1, 120, 0])?, 0) is Err(_)
  assert system_record.decode(bytes.from_ints([0, 129, 0, 97])?, 0) is Err(_)
  assert system_record.decode(minimal, -1) is Err(_)
  assert system_record.decode(bytes.from_ints([32])?, 0) is Err(frame_error.FrameError.InvalidFrame {..})
  assert system_record.decode(bytes.from_ints([0, 1, 0, 1, 98, 1, 107, 1, 120, 1])?, 0) is Err(frame_error.FrameError.InvalidBatch {..})
  assert system_record.decode(bytes.from_ints([0, 1, 97, 1, 98, 1, 107, 1, 120, 0])?, 0) is Err(frame_error.FrameError.InvalidBatch {..})
}

test malformed_records_match_node_rejection [fs, process, error] { |ctx|
  let original = p"fixtures/v2/frames/system.stb2".read_bytes()?
  let path_value = test.temp_dir(ctx, name: "system-node")? / "frame.stb2"
  let invalid = [
    bytes.from_ints([32])?,
    bytes.from_ints([0, 1, 0, 1, 98, 1, 107, 1, 120, 1])?,
    bytes.from_ints([0, 1, 255, 1, 98, 1, 107, 1, 120, 1])?,
    bytes.from_ints([0, 1, 97, 1, 98, 1, 107, 1, 120, 0])?,
    bytes.from_ints([0, 129, 0, 97])?,
  ]
  let valid = bytes.from_ints([0, 1, 97, 1, 98, 1, 107, 1, 120, 1])?
  path_value.write(bytes.concat([original[..39], valid, original[140..]]))
  let actual = system_record.decode(valid, 0)?
  let node_text = run.text node --input-type=module -e $NODE $path_value
  let node = json.decode(node_text)?.require(NodeSystem)?
  assert actual.system == system_record.System(agent: node.agent, hostname: node.hostname, kernel: node.kernel, arch: node.arch, threads: node.threads, os: node.os, model: node.model, cores: node.cores, sockets: node.sockets, max_mhz: node.maxMhz)
  let codes = ["invalid_frame", "invalid_batch", "invalid_frame", "invalid_batch", "invalid_frame"]
  for i in range(invalid.len()) {
    let record = invalid[i]
    assert system_record.decode(record, 0) is Err(_)
    path_value.write(bytes.concat([original[..39], record, original[140..]]))
    let result = run.text node --input-type=module -e $NODE_CODE $path_value
    assert result == codes[i]
  }
}
