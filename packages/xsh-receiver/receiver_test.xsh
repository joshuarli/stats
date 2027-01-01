use receiver

const NOW = 1793510460000
const HOST = "h_0123456789abcdef0123456789abcdef"
const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const GATEWAY = "synthetic-gateway"

type Reply = {head: Bytes, body: Bytes}
type Snapshot = {hosts: Str, samples: Str, versions: Str, rollups: Str, pending: Str, systems: Str}

proc oracle(command: Str, database: Path, token_file: Path) -> Result[Bytes, Error] {
  let result = run.capture --bytes node packages/xsh-receiver/oracle/oracle.ts $command $database $token_file
  if !result.status.ok { fail "Node oracle failed" }
  Ok(result.stdout)
}

proc setup(root: FsRoot) -> Result[Path, Error] {
  let dir = root.host_path()?
  let token_file = dir / "token"
  token_file.write(TOKEN, mode: 0o600)
  let database = dir / "host.db"
  let _ = oracle("setup", database, token_file)?
  Ok(database)
}

proc snapshot(database: Path) -> Result[Snapshot, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    let hosts = json.encode(sqlite.rows(db, "SELECT * FROM hosts ORDER BY host_id")?)?
    let samples = json.encode(sqlite.rows(db, "SELECT * FROM samples ORDER BY host_id, boot_id, seq")?)?
    let versions = json.encode(sqlite.rows(db, "SELECT * FROM host_history_versions ORDER BY host_id")?)?
    let rollups = json.encode(sqlite.rows(db, "SELECT * FROM rollups ORDER BY host_id, resolution, bucket_ms")?)?
    let pending = json.encode(sqlite.rows(db, "SELECT * FROM rollup_pending_hours ORDER BY host_id, hour_ms")?)?
    let systems = json.encode(sqlite.rows(db, "SELECT * FROM host_system ORDER BY host_id")?)?
    Snapshot(hosts:, samples:, versions:, rollups:, pending:, systems:)
  }
}

proc exchange(database: Path, request: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(request, timeout: 2s)
  receiver.serve(server, database, GATEWAY, NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.len() == 0
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

pure post(body: Bytes, token: Str, media: Str) -> Bytes {
  let length = body.len()
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: {media}\r\nContent-Length: {length}\r\n\r\n"
  bytes.concat([bytes.from_text(header), body])
}

pure history_request(extra: Str) -> Bytes {
  bytes.from_text(f"GET /api/v1/hosts/{HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\n{extra}\r\n")
}

test node_replays_native_ingest_and_native_replays_node_duplicate {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let token_file = root.host_path()? / "token"
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.head.find(b"\r\nContent-Type: application/vnd.stats.ingest-ack.v2\r\n") != null
    assert reply.head.find(b"Retry-After:") == null
    assert reply.body == b"STA2\x02\x01\x00\x00"
    let _ = oracle("replay", database, token_file)?
  }
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let token_file = root.host_path()? / "token"
    let _ = oracle("seed", database, token_file)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body == b"STA2\x02\x00\x01\x00"
    with control = fs.tempdir_in(p".work/tmp")? {
      let reference = setup(control)?
      let reference_token = control.host_path()? / "token"
      let _ = oracle("seed", reference, reference_token)?
      let _ = oracle("replay", reference, reference_token)?
      assert snapshot(database)? == snapshot(reference)?
    }
  }
}

test node_replays_native_multi_and_history_matches_node_bytes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let token_file = root.host_path()? / "token"
    let frame = p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?
    let reply = exchange(database, post(frame, TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body.hex() == "53544132020200020101808080808080801001"
    let expected = oracle("history", database, token_file)?
    let headers = f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"
    let actual = exchange(database, history_request(headers))?
    assert actual.head.starts_with(b"HTTP/1.1 200 ")
    assert actual.body == expected
    let _ = oracle("replay-multi", database, token_file)?
  }
}

test seventh_request_matches_the_host_rate_limit_without_another_charge {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let request = post(frame, TOKEN, "application/vnd.stats.ingest.v2")
    for _ in range(6) {
      let reply = exchange(database, request)?
      assert reply.head.starts_with(b"HTTP/1.1 200 ")
      assert reply.head.find(b"Retry-After:") == null
    }
    let before = snapshot(database)?
    let refused = exchange(database, request)?
    assert refused.head.starts_with(b"HTTP/1.1 429 ")
    assert refused.head.find(b"\r\nRetry-After: 60\r\n") != null
    assert refused.body == bytes.from_text(json.encode({error: {code: "rate_limited", message: "host request rate exceeded"}})?)
    assert snapshot(database)? == before
  }
}

test unauthorized_and_invalid_requests_leave_database_untouched {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = setup(root)?
    let before = snapshot(database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let unauthenticated = exchange(database, history_request(""))?
    assert unauthenticated.head.starts_with(b"HTTP/1.1 401 ")
    let crossed = exchange(database, history_request(f"Authorization: Bearer {TOKEN}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
    assert crossed.head.starts_with(b"HTTP/1.1 401 ")
    let wrong = exchange(database, post(frame, GATEWAY, "application/vnd.stats.ingest.v2"))?
    assert wrong.head.starts_with(b"HTTP/1.1 401 ")
    let media = exchange(database, post(frame, TOKEN, "application/json"))?
    assert media.head.starts_with(b"HTTP/1.1 415 ")
    let malformed = exchange(database, post(b"broken", TOKEN, "application/vnd.stats.ingest.v2"))?
    assert malformed.head.starts_with(b"HTTP/1.1 400 ")
    let oversized = exchange(database, b"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nContent-Length: 65537\r\n\r\n")?
    assert oversized.head.starts_with(b"HTTP/1.1 413 ")
    assert snapshot(database)? == before
  }
}
