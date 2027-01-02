use fixture
use routes
use transport

type ValidCase = {query: Str, status: Int, frame: Str}
type InvalidCase = {host: Str, query: Str, status: Int, frame: Str}
type Expected = {valid: List[ValidCase], invalid: List[InvalidCase]}

proc clock_now() -> Int { fixture.NOW }

proc expected() -> Result[Expected, Error] {
  json.decode(p"packages/xsh-receiver/fixtures/node/history_query_test/expected.json".read_text()?)?.require(Expected)?
}

proc frame_bytes(name: Str) -> Result[Bytes, Error] {
  fp"packages/xsh-receiver/fixtures/node/history_query_test/frames/{name}".read_bytes()?
}

proc exchange(database: Path, target: Str, authenticated = true) -> Result[transport.Response, Error] {
  let identity: Str? = if authenticated { "user:synthetic" } else { null }
  let request = transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, identity, clock_now)
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc history_target(host: Str, query: Str) -> Str { f"/api/v1/hosts/{host}/history{query}" }

test history_query_matches_node_for_supported_selection {
  let expected = expected()?
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(root)?
    native.write(p"packages/xsh-receiver/fixtures/node/linux-ingested.sqlite".read_bytes()?)
    for item in expected.valid {
      assert item.status == 200
      let actual = exchange(native, history_target(fixture.HOST, item.query))?
      assert actual.status == 200
      assert actual.body == frame_bytes(item.frame)?
    }
    assert exchange(native, history_target(fixture.HOST, "?kinds=summary,disks,nets,filesystems"), authenticated: false)?.status == 401
    assert exchange(native, history_target(fixture.HOST, "?kind=summary"), authenticated: false)?.status == 401
    assert exchange(native, history_target(fixture.HOST, "?extra=1&kind=summary"), authenticated: false)?.status == 401
    assert exchange(native, f"/api/v1/hosts/{fixture.HOST}/history/extra?kind=summary")?.status == 404
  }
}

test invalid_combinations_and_missing_host_match_node_status {
  let expected = expected()?
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    for item in expected.invalid {
      let actual = exchange(database, history_target(item.host, item.query))?
      assert actual.status == item.status
      assert actual.body == frame_bytes(item.frame)?
    }
  }
}
