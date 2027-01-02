use fixture
use routes
use transport

type Reply = {status: Int, body: Bytes}
type Case = {name: Str, first_ack: Str, duplicate_ack: Str, snapshot_first: fixture.Snapshot, snapshot_replay: fixture.Snapshot, snapshot_crossed: fixture.Snapshot}

proc clock_now() -> Int { fixture.NOW }

proc cases() -> Result[List[Case], Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/corpus_ingest_test/cases.json".read_text()?)?.require(List[Case])?
}

proc exchange(database: Path, body: Bytes) -> Result[Reply, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body:)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, null, clock_now)
    match result {
      Ok(response) => Reply(status: response.status, body: response.body)
      Err(_) => Reply(status: 500, body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}")
    }
  }
}

proc compare(name: Str) {
  var found: Case? = null
  for item in cases()? { if item.name == name { found = item } }
  guard let recorded = found else { fail "missing recorded corpus ingest case" }
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(native_root)?
    let frame = fp"fixtures/v2/frames/{name}.stb2".read_bytes()?
    let first = exchange(native, frame)?
    assert first.status == 200
    assert first.body.hex() == recorded.first_ack
    assert first.body.len() >= 8 and bytes.unpack_le(first.body, 1, offset: 5)? > 0
    assert fixture.snapshot(native)? == recorded.snapshot_first
    let before = fixture.snapshot(native)?
    assert before.samples != "[]" and before.rollups != "[]"
    let replay = exchange(native, frame)?
    assert replay.status == 200
    assert replay.body.hex() == recorded.duplicate_ack
    assert bytes.unpack_le(replay.body, 1, offset: 5)? == 0 and bytes.unpack_le(replay.body, 1, offset: 6)? > 0
    let replayed = fixture.snapshot(native)?
    assert replayed == recorded.snapshot_replay
    assert replayed.samples == before.samples and replayed.rollups == before.rollups and replayed.pending == before.pending
    let crossed_reply = exchange(native, frame)?
    assert crossed_reply.status == 200 and crossed_reply.body.hex() == recorded.duplicate_ack
    assert crossed_reply.body == replay.body
    let crossed = fixture.snapshot(native)?
    assert crossed == recorded.snapshot_crossed
    assert crossed.samples == before.samples and crossed.rollups == before.rollups and crossed.pending == before.pending
  }
}

test gpu_power_matches_node_both_writers { compare("gpu-power") }
test linux_power_matches_node_both_writers { compare("linux-power") }
test services_matches_node_both_writers { compare("services") }
test service_boundaries_match_node_both_writers { compare("services-boundaries") }
test histogram_matches_node_both_writers { compare("block-histogram") }
