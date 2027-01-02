use fixture
use routes
use transport

proc clock_now() -> Int { fixture.NOW }

test rejected_sample_response_keeps_json_codes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let original = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let body = bytes.concat([original[..39], bytes.from_ints([1, 2, 3, 16, 0, 1])?])
    let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body:)
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let response = routes.handle(request, db, null, clock_now)?
      assert response.status == 400
      assert response.body == b"{\"error\":{\"code\":\"invalid_sample\",\"message\":\"no samples were accepted\"},\"rejected\":[{\"code\":\"invalid_sample\",\"seq\":\"1\"}]}"
    }
  }
}
