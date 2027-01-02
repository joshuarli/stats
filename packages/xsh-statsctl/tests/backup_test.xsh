##! Backup export, retry and import behaviour against loopback stubs.
use display

type Req = {method: Str, target: Str}
type Resp = {status: Int, body: Str}

proc receive(connection: TcpConnection) -> Result[Req, Error] {
  var data = b""
  var head = net.parse_request_head(data)?
  while head == null {
    data = bytes.concat([data, connection.recv(65536, timeout: 60s)?])
    head = net.parse_request_head(data)?
  }
  guard let parsed = head else { fail "missing request" }
  var length = 0
  for header in parsed.headers {
    if header.name.lower() == "content-length" { length = header.value.parse_int() ?? 0 }
  }
  while data.len() < parsed.consumed + length {
    data = bytes.concat([data, connection.recv(65536, timeout: 60s)?])
  }
  Ok(Req(method: parsed.method, target: parsed.target))
}

proc respond(connection: TcpConnection, reply: Resp) -> Result[Unit, Error] {
  let response = f"HTTP/1.1 {reply.status} fixture\r\nContent-Type: application/json\r\nContent-Length: {reply.body.byte_len()}\r\nConnection: close\r\n\r\n" + reply.body
  connection.send(bytes.from_text(response), timeout: 60s)?
  connection.close()
  Ok(())
}

proc manifest_text(object: Str, rows: Int, sha: Str) -> Str {
  let zeros = "0".repeat(64)?
  f"""{{"format":"stats-export/1","object":"{object}","schema":{{"sha256":"{zeros}"}},"alarmAtMs":null,"exportedAtMs":0,"tables":[{{"name":"samples","columns":["id"],"key":["id"],"sql":"CREATE TABLE samples(id INTEGER PRIMARY KEY)","rows":{rows},"sha256":"{sha}"}}]}}"""
}

test backup_export_serial_and_import_receipts {
  let dir = Path(f"{fs.cwd()?}/../../.work/tmp/backup-test-fixture").normalize()
  guard dir.display().ends_with("/.work/tmp/backup-test-fixture") else { fail "unsafe scratch path" }
  if dir.exists()? { dir.remove()? }
  dir.mkdir(parents: true)?
  dir.chmod(0o700)?
  let out = dir / Path("backup")
  let rows = "[1]\n[2]\n"
  let real_sha = hash.sha256(bytes.from_text(rows)).hex()
  let manifest = manifest_text("installation", 2, real_sha)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let plan = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "backup", "export", "--out", out.display(), "--serial", "--origin", origin], accept: [0, 2, 3, 4, 5, 6, 7, 8])
  let child = process.spawn_duplex(plan, lifetime: 60s)?
  for _ in range(3) {
    let connection = listener.accept(timeout: 60s)?
    let request = receive(connection)?
    let path = request.target.split("?")[0]
    let body = if path == "/api/v1/admin/objects" {
      r"""{"objects":["installation"]}"""
    } else if path.ends_with("/manifest") {
      manifest
    } else {
      r"""{"rows":[[1],[2]],"next":null}"""
    }
    respond(connection, Resp(status: 200, body: body))?
  }
  while let _ = child.read_stdout(65536, timeout: 60s)? {}
  while let _ = child.read_stderr(65536, timeout: 60s)? {}
  let status = wait child?
  assert status.exit_code()? == 0
  assert (out / Path("index.json")).exists()?
  assert (out / Path("installation/samples.ndjson")).read_text()? == rows
  assert (out / Path("installation/.samples.page.json")).exists()? == false
  assert (out / Path(".export-source.json")).exists()? == false
  assert (out / Path("index.json")).metadata()?.mode.word_and(0o777) == 0o600
  assert (out / Path("installation")).metadata()?.mode.word_and(0o777) == 0o700

  let import_dir = dir / Path("import")
  import_dir.mkdir(parents: false)?
  let objects = ["installation", "observe:stuff"]
  let import_sha = hash.sha256(bytes.from_text("[1]\n")).hex()
  let index = f"""{{"format":"stats-backup/1","exportFormat":"stats-export/1","origin":"{origin}","createdAtMs":0,"objects":["installation","observe:stuff"]}}"""
  (import_dir / Path("index.json")).write(index)?
  for object in objects {
    let folder = import_dir / Path(object.replace(":", with: "-"))
    folder.mkdir(parents: false)?
    (folder / Path("samples.ndjson")).write("[1]\n")?
    (folder / Path("manifest.json")).write(manifest_text(object, 1, import_sha))?
  }
  var digest = import_sha
  for attempt in range(2) {
    let listener2 = net.listen("127.0.0.1", 0)?
    let origin2 = f"http://127.0.0.1:{listener2.port}"
    let plan2 = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "backup", "import", "--in", import_dir.display(), "--serial", "--origin", origin2, "--json"], accept: [0, 2, 3, 4, 5, 6, 7, 8])
    let child2 = process.spawn_duplex(plan2, lifetime: 60s)?
    var seen_urls: List[Str] = []
    let expected_requests = if attempt == 0 { 6 } else { 3 }
    for _ in range(expected_requests) {
      let connection = listener2.accept(timeout: 60s)?
      let request = receive(connection)?
      seen_urls += [request.target]
      let body = if request.target.ends_with("/begin") {
        r"""{"state":"importing","progress":[]}"""
      } else if request.target.ends_with("/rows") {
        "{}"
      } else {
        let object = request.target.split("/")[5]
        f"""{{"object":"{object}","state":"open","tables":[{{"name":"samples","rows":1,"sha256":"{digest}"}}]}}"""
      }
      respond(connection, Resp(status: 200, body: body))?
    }
    var output = b""
    while let part = child2.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    while let _ = child2.read_stderr(65536, timeout: 60s)? {}
    let status2 = wait child2?
    assert seen_urls.len() == expected_requests
    if attempt == 0 {
      assert status2.exit_code()? == 0
    } else {
      assert status2.exit_code()? == 4
      let document = json.decode(output as Str)?.require(Map[Any])?
      assert document.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "contract"
    }
    listener2.close()
    if attempt == 0 { digest = "0".repeat(64)? }
  }
  listener.close()
  if dir.exists()? and dir.display().starts_with(f"{fs.cwd()?}/../../.work/tmp/") { let _ = dir.remove() }
}

test backup_export_retries_server_failures {
  let dir = Path(f"{fs.cwd()?}/../../.work/tmp/backup-retry-fixture").normalize()
  guard dir.display().ends_with("/.work/tmp/backup-retry-fixture") else { fail "unsafe scratch path" }
  if dir.exists()? { dir.remove()? }
  dir.mkdir(parents: true)?
  dir.chmod(0o700)?
  let out = dir / Path("backup")
  let sha = hash.sha256(bytes.from_text("[1]\n")).hex()
  let manifest = manifest_text("installation", 1, sha)
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let plan = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "backup", "export", "--out", out.display(), "--origin", origin], accept: [0, 2, 3, 4, 5, 6, 7, 8])
  let child = process.spawn_duplex(plan, lifetime: 60s)?
  var reads: List[Str] = []
  for index in range(5) {
    let connection = listener.accept(timeout: 60s)?
    let request = receive(connection)?
    let path = request.target.split("?")[0]
    let name = path.split("/")[-1]
    reads += [name]
    let reply = if index == 0 {
      Resp(status: 200, body: r"""{"objects":["installation"]}""")
    } else if index == 1 or index == 3 {
      Resp(status: 500, body: r"""{"error":{"message":"down"}}""")
    } else if name == "manifest" {
      Resp(status: 200, body: manifest)
    } else {
      Resp(status: 200, body: r"""{"rows":[[1]],"next":null}""")
    }
    respond(connection, reply)?
  }
  while let _ = child.read_stdout(65536, timeout: 60s)? {}
  while let _ = child.read_stderr(65536, timeout: 60s)? {}
  let status = wait child?
  assert status.exit_code()? == 0
  assert reads == ["objects", "manifest", "manifest", "rows", "rows"]
  assert (out / Path("installation/samples.ndjson")).read_text()? == "[1]\n"
  listener.close()
  if dir.exists()? and dir.display().starts_with(f"{fs.cwd()?}/../../.work/tmp/") { let _ = dir.remove() }
}
