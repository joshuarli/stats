use wire

type Source = {hostId: Str, bootId: Str, samples: List[Any]}

test minimal_fixture_matches_canonical_sample {
  let root = p"fixtures/v2"
  let source = json.read(root / "sources/minimal.json")?.require(Source)?
  let frame = (root / "frames/minimal.stb2").read_bytes()?
  let batch = wire.decode(frame)?
  assert batch.host_id == source.hostId
  assert batch.boot_id == source.bootId
  assert batch.samples.len() == 1
  assert batch.samples[0].payload == json.encode(source.samples[0])?
  assert batch.samples[0].seq == "900000"
  assert batch.samples[0].at_ms == 1793510400000
  assert batch.samples[0].mono_ms == 900000000
}

test cpu_delta_uses_previous_sample {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let delta = bytes.from_ints([1, 2, 3, 1, 0, 7, 1, 2, 3, 4, 5, 6])?
  let pair = bytes.concat([frame[..38], bytes.from_ints([2])?, frame[39..], delta])
  let batch = wire.decode(pair)?
  assert batch.samples.len() == 2
  assert batch.samples[1].payload == "{\"atMs\":\"2\",\"cpu\":{\"idle\":\"90000003\",\"iowait\":\"100004\",\"steal\":\"5\",\"system\":\"2000002\",\"total\":\"93100006\",\"user\":\"1000001\"},\"monoMs\":\"3\",\"seq\":\"1\"}"
  let no_base = bytes.concat([frame[..39], delta])
  assert wire.decode(no_base) is Err(_)
}

test cpu_u64_counters_and_overflow {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let max = bytes.from_ints([1, 2, 3, 1, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1, 0, 0, 0])?
  let single = bytes.concat([frame[..39], max])
  assert wire.decode(single)?.samples[0].payload == "{\"atMs\":\"2\",\"cpu\":{\"idle\":\"0\",\"system\":\"0\",\"total\":\"0\",\"user\":\"18446744073709551615\"},\"monoMs\":\"3\",\"seq\":\"1\"}"
  let delta = bytes.from_ints([2, 3, 4, 1, 0, 4, 1, 0, 0, 0])?
  assert wire.decode(bytes.concat([frame[..38], bytes.from_ints([2])?, max, delta])) is Err(_)
}

test malformed_frames_fail_whole {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  for i in range(frame.len()) { assert wire.decode(frame[..i]) is Err(_) }
  assert wire.decode(bytes.concat([frame, b"x"])) is Err(_)
  assert wire.decode(bytes.concat([frame[..5], bytes.from_ints([1])?, frame[6..]])) is Err(_)
  let unsupported = bytes.concat([frame[..54], bytes.from_ints([2])?, frame[55..]])
  assert wire.decode(unsupported) is Err(_)
}

test acknowledgment_matches_corpus_and_preserves_u64 {
  let root = p"fixtures/v2/frames/acks"
  assert wire.ack(2, 0, [])? == (root / "all-accepted.sta2").read_bytes()?
  assert wire.ack(0, 2, [])? == (root / "all-duplicates.sta2").read_bytes()?
  assert wire.ack(8, 4, ["12", "13", "14", "15"])? == (root / "sixteen.sta2").read_bytes()?
  assert wire.ack(1, 0, ["18446744073709551615"])? == bytes.from_ints([83,84,65,50,2,1,0,1,255,255,255,255,255,255,255,255,255,1,3])?
  assert wire.ack(1, 0, ["7", "7"])? == bytes.from_ints([83,84,65,50,2,1,0,2,7,3,7,3])?
  assert wire.ack(1, 0, ["18446744073709551616"]) is Err(_)
  assert wire.ack(1, 0, ["01"]) is Err(_)
  assert wire.ack(0, 0, ["1"]) is Err(_)
  assert wire.ack(16, 1, []) is Err(_)
}
