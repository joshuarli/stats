use fixture
use routes
use storage
use transport

type Frames = {valid: List[Int], bad_flags: List[Int], bad_pressure: List[Int], missing_base: List[Int], truncated: List[Int], bad_counter: List[Int], overflow: List[Int], no_swap: List[Int]}
type Reply = {status: Int, media: Str, body: Str}
type MainReplies = {wrong: Reply, accepted: Reply, history: Reply, replay: Reply, history2: Reply}
type MalformedCase = {key: Str, reply: Reply, unchanged: Bool}
type Snap = fixture.Snapshot

proc clock_now() -> Int { fixture.NOW }

proc frames() -> Result[Frames, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/memory_parity_test/frames.json".read_text()?)?.require(Frames)?
}

proc main_replies() -> Result[MainReplies, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/memory_parity_test/main_replies.json".read_text()?)?.require(MainReplies)?
}

proc malformed_case(key: Str) -> Result[MalformedCase, Error] {
  for item in json.decode(p"packages/xsh-receiver/fixtures/node/memory_parity_test/malformed.json".read_text()?)?.require(List[MalformedCase])? {
    if item.key == key { return item }
  }
  fail "missing recorded malformed memory reply"
}

proc expected_snapshot(name: Str) -> Result[Snap, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/memory_parity_test/{name}".read_text()?)?.require(Snap)?
}

proc routed(database: Path, request: transport.Request) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(request, db, null, clock_now) {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc history_response(database: Path) -> Result[transport.Response, Error] {
  let request = transport.Request(method: "GET", target: f"/api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary", authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(request, db, "user:synthetic", clock_now) {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc post(token: Str, body: Bytes) -> transport.Request {
  transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {token}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body:)
}

proc check_reply(actual: transport.Response, reference: Reply) {
  assert actual.status == reference.status
  assert actual.media == reference.media
  assert actual.body.hex() == reference.body
}

test memory_http_parity_accept_replay_and_history {
  let frames = frames()?
  let replies = main_replies()?
  let valid = bytes.from_ints(frames.valid)?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(native_root)?
    let before = fixture.snapshot(database)?
    let wrong_reply = routed(database, post("nft_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", valid))?
    assert wrong_reply.status == 401
    check_reply(wrong_reply, replies.wrong)
    assert fixture.snapshot(database)? == before
    let accepted = routed(database, post(fixture.TOKEN, valid))?
    assert accepted.status == 200 and accepted.media == "application/vnd.stats.ingest-ack.v2"
    assert accepted.body.hex() == "5354413202040000"
    check_reply(accepted, replies.accepted)
    assert fixture.snapshot(database)? == expected_snapshot("accepted_snapshot.json")?
    let stored = fixture.snapshot(database)?
    let rows = storage.history(database, fixture.HOST)?
    assert rows.len() == 4
    assert rows[0].payload == """{"atMs":"1793510400000","mem":{"available":"600","pressure":"warn","swapFree":"300","swapIn":"100","swapOut":"200","swapTotal":"400","total":"1000"},"monoMs":"1000","seq":"1"}"""
    assert rows[1].payload == """{"atMs":"1793510415000","mem":{"available":"500","pressure":"critical","swapFree":"250","swapIn":"160","swapOut":"230","swapTotal":"400","total":"1000"},"monoMs":"16000","seq":"2"}"""
    assert rows[1].delta == """{"intervalMs":15000,"swap":{"swapIn":"60","swapOut":"30"},"disks":{},"nets":{}}"""
    assert rows[2].payload == """{"atMs":"1793510430000","monoMs":"31000","seq":"3","uptimeMs":"31000"}"""
    assert rows[3].payload == """{"atMs":"1793510445000","mem":{"available":"700","pressure":"normal","swapFree":"350","swapIn":"500","swapOut":"600","swapTotal":"400","total":"1000"},"monoMs":"46000","seq":"4"}"""
    assert rows[3].delta == """{"intervalMs":15000,"disks":{},"nets":{}}"""
    let history = history_response(database)?
    assert history.status == 200 and history.media == "application/vnd.stats.history.v1"
    assert history.body.starts_with(b"STC1")
    check_reply(history, replies.history)
    assert fixture.snapshot(database)? == expected_snapshot("history_snapshot.json")?
    let replay = routed(database, post(fixture.TOKEN, valid))?
    assert replay.status == 200 and replay.body.hex() == "5354413202000400"
    check_reply(replay, replies.replay)
    assert fixture.snapshot(database)? == expected_snapshot("replay_snapshot.json")?
    let after_replay = fixture.snapshot(database)?
    assert after_replay.samples == stored.samples and after_replay.rollups == stored.rollups
    let history_again = history_response(database)?
    check_reply(history_again, replies.history2)
    assert history_again.body == history.body
  }
}

proc malformed_parity(key: Str, data: List[Int]) {
  let frames = frames()?
  let valid = bytes.from_ints(frames.valid)?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(native_root)?
    let accepted = routed(database, post(fixture.TOKEN, valid))?
    assert accepted.status == 200
    let before = fixture.snapshot(database)?
    let candidate = bytes.from_ints(data)?
    let expected = malformed_case(key)?
    let actual = routed(database, post(fixture.TOKEN, candidate))?
    assert fixture.snapshot(database)? == before
    assert expected.reply.status == 400 and actual.status == 400
    assert expected.unchanged
    check_reply(actual, expected.reply)
  }
}

test memory_http_parity_rejects_reserved_flags_without_writes {
  malformed_parity("bad_flags", frames()?.bad_flags)
}

test memory_http_parity_rejects_invalid_pressure_without_writes {
  malformed_parity("bad_pressure", frames()?.bad_pressure)
}

test memory_http_parity_rejects_missing_swap_base_without_writes {
  malformed_parity("missing_base", frames()?.missing_base)
}

test memory_http_parity_rejects_noncanonical_counter_without_writes {
  malformed_parity("bad_counter", frames()?.bad_counter)
}

test memory_http_parity_rejects_overflow_without_writes {
  malformed_parity("overflow", frames()?.overflow)
}

test memory_http_parity_rejects_delta_without_swap {
  malformed_parity("no_swap", frames()?.no_swap)
}

test memory_http_parity_rejects_truncated_memory_without_writes {
  malformed_parity("truncated", frames()?.truncated)
}
