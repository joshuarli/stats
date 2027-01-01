use filesystem_record
use frame_error

const NODE = """import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {readFileSync} from 'node:fs'; const r=decodeFrame(readFileSync(process.argv[1])); if(!r.ok){process.stdout.write(r.code+'\\n'+r.message);process.exit(0)} const v=validateSample(r.batch.samples[0]); if(!v.ok)process.exit(2); process.stdout.write(JSON.stringify(v.sample.filesystems));"""
const NODE_SECOND = """import {decodeFrame} from './cloudflare/src/ingest/frame.ts'; import {validateSample} from './cloudflare/src/ingest/sample.ts'; import {readFileSync} from 'node:fs'; const r=decodeFrame(readFileSync(process.argv[1])); if(!r.ok)process.exit(1); const v=validateSample(r.batch.samples[1]); if(!v.ok)process.exit(2); process.stdout.write(JSON.stringify(v.sample.filesystems));"""

test definitions_references_and_bounds [error] {
  let input = bytes.from_ints([1, 0, 1, 47, 2, 150, 1, 25, 99])?
  let first = filesystem_record.decode(input, 0, filesystem_record.empty())?
  assert first.offset == 8
  assert first.payload == "[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"150\",\"available\":\"25\"}]"
  let second = filesystem_record.decode(bytes.from_ints([1, 1, 1, 2])?, 0, first.state)?
  assert second.offset == 4
  assert second.payload == "[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"1\",\"available\":\"2\"}]"
  assert filesystem_record.decode(bytes.from_ints([1, 2])?, 0, first.state) is Err(frame_error.FrameError.InvalidFrame {..})
  assert filesystem_record.decode(bytes.from_ints([1, 0, 1, 97, 2, 0, 0])?, 0, first.state) is Err(frame_error.FrameError.InvalidBatch {..})
  assert filesystem_record.decode(bytes.from_ints([1, 0, 1, 47, 13, 0, 0])?, 0, filesystem_record.empty()) is Err(frame_error.FrameError.InvalidFrame {..})
}

test dictionary_across_samples_matches_node [fs, process, error] { |ctx|
  let header = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let first = bytes.from_ints([1, 0, 1, 47, 2, 4, 3])?
  let second = bytes.from_ints([1, 1, 7, 5])?
  let sample = bytes.from_ints([1, 1, 1, 128, 2, 0])?
  let file = test.temp_dir(ctx, name: "filesystem-dictionary")? / "frame.stb2"
  file.write(bytes.concat([header[..38], bytes.from_ints([2])?, sample, first, sample, second]))
  let state = filesystem_record.decode(first, 0, filesystem_record.empty())?.state
  let decoded = filesystem_record.decode(second, 0, state)?
  let expected = run.text node --input-type=module -e $NODE_SECOND $file
  assert decoded.payload == expected
}

test real_fixture_matches_node [fs, process, error] {
  let file = p"fixtures/v2/frames/linux-normal.stb2"
  let data = file.read_bytes()?
  let actual = filesystem_record.decode(data, 261, filesystem_record.empty())?
  let expected = run.text node --input-type=module -e $NODE $file
  assert actual.payload == expected
}

test synthetic_node_differential [fs, process, error] { |ctx|
  let original = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let header = original[..39]
  let prefix = bytes.from_ints([1, 1, 1, 128, 2, 0])?
  let test_path = test.temp_dir(ctx, name: "filesystem-node")? / "frame.stb2"
  let cases = [
    bytes.from_ints([0])?,
    bytes.from_ints([1, 0, 1, 47, 2, 150, 1, 25])?,
    bytes.from_ints([1, 0, 1, 97, 2, 0, 0])?,
    bytes.from_ints([1, 0, 1, 47, 13, 0, 0])?,
    bytes.from_ints([1, 1, 0, 0])?,
    bytes.from_ints([1, 0, 1, 47, 2, 128])?,
    bytes.from_ints([1, 0, 1, 47, 2, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1, 0])?,
    bytes.from_ints([1, 0, 3, 47, 195, 169, 12, 0, 0])?,
    bytes.from_ints([1, 0, 2, 47, 0, 2, 0, 0])?,
    bytes.from_ints([2, 0, 1, 47, 2, 0, 0, 1, 0, 0])?,
    bytes.from_ints([2, 0, 1, 47, 2, 0, 0, 0, 1, 47, 2, 0, 0])?,
    bytes.from_ints([17])?,
    bytes.from_ints([])?,
    bytes.from_ints([1])?,
    bytes.from_ints([1, 0])?,
    bytes.from_ints([1, 0, 0])?,
    bytes.from_ints([1, 0, 128, 2])?,
    bytes.from_ints([1, 0, 255, 1])?,
    bytes.from_ints([1, 0, 2, 47])?,
    bytes.from_ints([1, 0, 1, 255])?,
    bytes.from_ints([1, 0, 1, 47])?,
    bytes.from_ints([1, 0, 1, 47, 13])?,
    bytes.from_ints([1, 0, 1, 47, 2])?,
    bytes.from_ints([1, 0, 1, 47, 2, 128])?,
    bytes.from_ints([1, 0, 1, 47, 2, 0, 128])?,
    bytes.from_ints([2, 0, 1, 47, 2, 0, 0, 0, 1, 47, 2, 0, 0])?,
  ]
  for record in cases {
    test_path.write(bytes.concat([header, prefix, record]))
    let expected = run.text node --input-type=module -e $NODE $test_path
    match filesystem_record.decode(record, 0, filesystem_record.empty()) {
      Ok(decoded) => assert decoded.payload == expected
      Err(frame_error.FrameError.InvalidFrame {message, ..}) => assert expected == "invalid_frame\n" + message
      Err(frame_error.FrameError.InvalidBatch {message, ..}) => assert expected == "invalid_batch\n" + message
      Err(_) => fail "unexpected decoder error"
    }
  }
}
