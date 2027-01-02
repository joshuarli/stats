use fixture
use routes
use transport

type Reply = {status: Int, body: Str}
type Expected = {label: Str, status: Int, body: Str}

proc clock_now() -> Int { fixture.NOW }

proc post_ingest(database: Path, frame: Bytes) -> Result[transport.Response, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body: frame)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, null, clock_now)
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc expected(label: Str) -> Result[Expected, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/frame_failure_test/expected.json".read_text()?)?.require(List[Expected])? {
    if item.label == label { return item }
  }
  fail "missing recorded frame failure"
}

proc parity(label: Str, frame: Bytes) {
  let reference = expected(label)?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let actual = post_ingest(database, frame)?
    assert fixture.snapshot(database)? == before
    assert actual.status == reference.status
    if actual.body.decode_lossy() != reference.body { test.fail(f"XSH {actual.status}: {actual.body.decode_lossy()}; Node {reference.status}: {reference.body}") }
    assert actual.body.decode_lossy() == reference.body
  }
}

test unknown_version_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity("unknown_version", bytes.concat([frame[..4], bytes.from_ints([3])?, frame[5..]]))
}

test four_byte_header_matches_node { parity("four_byte_header", b"STB2") }

test five_byte_header_matches_node { parity("five_byte_header", b"STB2\x02") }

test zero_sample_count_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity("zero_sample_count", bytes.concat([frame[..38], bytes.from_ints([0])?, frame[39..]]))
}

test excessive_sample_count_matches_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity("excessive_sample_count", bytes.concat([frame[..38], bytes.from_ints([17])?, frame[39..]]))
}

test reserved_flags_match_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity("reserved_flags", bytes.concat([frame[..5], bytes.from_ints([2])?, frame[6..]]))
}

test unsupported_version_precedes_truncated_header { parity("unsupported_version", b"STB2\x03") }

test wrong_magic_precedes_unknown_version { parity("wrong_magic", b"STB1\x03") }

test trailing_bytes_match_node {
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  parity("trailing_bytes", bytes.concat([frame, b"X"]))
}
