##! Replay recorded Stats CLI goldens against a loopback stub server.
use display

type Seen = {method: Str, target: Str}
type GoldenRun = {stdout: Str, stderr: Str, code: Int}

const HOST = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

proc read_request(connection: TcpConnection) -> Result[Seen, Error] {
  var data = b""
  var head = net.parse_request_head(data)?
  while head == null {
    data = bytes.concat([data, connection.recv(65536, timeout: 5s)?])
    head = net.parse_request_head(data)?
  }
  guard let parsed = head else { fail "missing request head" }
  var length = 0
  for header in parsed.headers {
    if header.name.lower() == "content-length" { length = header.value.parse_int() ?? 0 }
  }
  while data.len() < parsed.consumed + length {
    data = bytes.concat([data, connection.recv(65536, timeout: 5s)?])
  }
  Ok(Seen(method: parsed.method, target: parsed.target))
}

proc serve_golden(listener: TcpListener, routes: Map[Any], count: Int, deploy_token: Str, ingest_token: Str) -> Result[Unit, Error] {
  for _ in range(count) {
    let connection = listener.accept(timeout: 10s)?
    let request = read_request(connection)?
    let path_only = request.target.split("?")[0]
    var route_raw: Any = null
    if let Ok(value) = routes.get(request.method + " " + request.target) {
      route_raw = value
    } else if let Ok(value) = routes.get(request.method + " " + path_only) {
      route_raw = value
    }
    if route_raw == null { fail f"no recorded route for {request.method} {path_only}" }
    let route = route_raw.require(Map[Any])?
    let status = route.get("status")?.require(Int)?
    var body = route.get("body")?.require(Str)?
    body = body.replace("__DEPLOY_TOKEN__", with: deploy_token).replace("__INGEST_TOKEN__", with: ingest_token)
    let response = f"HTTP/1.1 {status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 5s)?
    connection.close()
  }
  Ok(())
}

proc run_case(work: Path, case_value: Map[Any], deploy_token: Str, ingest_token: Str) -> Result[Unit, Error] {
  let name = case_value.get("name")?.require(Str)?
  let routes = case_value.get("routes")?.require(Map[Any])?
  let count = case_value.get("count")?.require(Int)?
  let golden = case_value.get("golden")?.require(Map[Any])?
  let raw_args = case_value.get("args")?.require(List[Str])?
  let cred = work / Path("credential.json")
  guard cred.display().starts_with(work.display()) and cred.name() != "" else { fail "unsafe credential path" }
  if cred.exists()? { let _ = cred.remove() }
  if name.starts_with("deploy_mark") {
    let fields: Map[Any] = {name: "web", hostIds: [HOST], healthUrl: "https://web.example/health", unit: "web.service", createdAtMs: 1700000000000, deployToken: deploy_token, ingestToken: ingest_token}
    cred.write(json.encode(fields)? ?? "", mode: 0o600)?
  }
  let policy_path = f"{fs.cwd()?}/tests/goldens/verify_policy.json"
  let args = [word.replace("CREDENTIAL_FILE", with: cred.display()).replace("POLICY_FILE", with: policy_path) for word in raw_args]
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let argv = [word.replace("ORIGIN", with: origin) for word in args]
  let plan = process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @argv], accept: [0, 2, 3, 4, 5, 6, 7, 8])
  let child = process.spawn_duplex(plan, lifetime: 20s)?
  serve_golden(listener, routes, count, deploy_token, ingest_token)?
  var out = b""
  while let part = child.read_stdout(65536, timeout: 10s)? { out = bytes.concat([out, part]) }
  var err = b""
  while let part = child.read_stderr(65536, timeout: 10s)? { err = bytes.concat([err, part]) }
  let status = wait child?
  if cred.exists()? { let _ = cred.remove() }
  let code = status.exit_code()?
  let expected_code = golden.get("code")?.require(Int)?
  let expected_stdout = golden.get("stdout")?.require(Str)?
  let expected_stderr = golden.get("stderr")?.require(Str)?
  let machine = "--json" in args
  let actual_text = (out as Str).replace(cred.display(), with: "CREDENTIAL_FILE")
  let expected_text = expected_stdout
  var actual_stderr = err as Str
  var wanted_stderr = expected_stderr
  if actual_stderr != wanted_stderr { actual_stderr = actual_stderr.replace(origin, with: "ORIGIN") }
  if code != expected_code {
    fail f"{name}: exit {code}, expected {expected_code}; stdout {actual_text}; stderr {actual_stderr}"
  }
  if machine {
    let actual_doc = json.decode(actual_text)?.require(Map[Any])?
    let wanted_doc = json.decode(expected_text)?.require(Map[Any])?
    let normalized_actual = actual_doc.set("generatedAtMs", 0).set("origin", "ORIGIN")
    let normalized_expected = wanted_doc.set("generatedAtMs", 0).set("origin", "ORIGIN")
    if (json.encode(normalized_actual) ?? "") != (json.encode(normalized_expected) ?? "") {
      fail f"{name}: JSON mismatch\nactual {actual_text}\nexpected {expected_text}"
    }
  } else if actual_text != expected_text {
    fail f"{name}: stdout mismatch\nactual {actual_text}\nexpected {expected_text}"
  }
  if actual_stderr != wanted_stderr {
    fail f"{name}: stderr mismatch\nactual {actual_stderr}\nexpected {wanted_stderr}"
  }
  Ok(())
}

test recorded_command_goldens_replay {
  let cases = json.read(p"tests/goldens/commands.json")?.require(List[Map[Any]])?
  let work = p"../../.work/tmp/golden-commands".resolve()?
  work.mkdir(parents: true)?
  work.chmod(0o700)?
  assert work.name() != "" and work.display() != ""
  guard work.display().ends_with("/golden-commands") else { fail "unsafe golden scratch directory" }
  let deploy_token = "nft_" + "D".repeat(43)?
  let ingest_token = "nft_" + "I".repeat(43)?
  for case_value in cases { run_case(work, case_value, deploy_token, ingest_token)? }
  for entry in fs.children(work)? |> collect() {
    if entry.name == "credential.json" and entry.path.starts_with(work) and entry.path.display().starts_with(work.display()) { let _ = entry.path.remove() }
  }
}

test recorded_verify_release_goldens {
  let evidence = f"{fs.cwd()?}/tests/goldens/release_evidence"
  let replay = f"{fs.cwd()?}/tests/goldens/release_replay"
  let expected_json = p"tests/goldens/verify_release.json".read_text()?
  let result = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "verify", "release", "--evidence", evidence, "--now", "1200", "--json"], accept: [0, 2, 3, 4, 5, 6, 7, 8]))?
  assert result.status.exit_code()? == 0
  let actual = json.decode(result.stdout as Str)?.require(Map[Any])?.set("generatedAtMs", 0)
  let wanted = json.decode(expected_json)?.require(Map[Any])?
  assert (json.encode(actual) ?? "") == (json.encode(wanted) ?? "")
  let replay_result = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "verify", "release", "--evidence", replay, "--replay", "--json"], accept: [0, 2, 3, 4, 5, 6, 7, 8]))?
  assert replay_result.status.exit_code()? == 0
  let replay_actual = json.decode(replay_result.stdout as Str)?.require(Map[Any])?.set("generatedAtMs", 0)
  let replay_wanted = json.decode(p"tests/goldens/verify_release_replay.json".read_text()?)?.require(Map[Any])?
  assert (json.encode(replay_actual) ?? "") == (json.encode(replay_wanted) ?? "")
  let text = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "verify", "release", "--evidence", evidence, "--now", "1200"], accept: [0, 2, 3, 4, 5, 6, 7, 8]))?
  assert text.status.exit_code()? == 0
  assert (text.stdout as Str) == p"tests/goldens/verify_release.txt".read_text()?
}
