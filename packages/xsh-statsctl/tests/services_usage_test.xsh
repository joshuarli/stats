use service_usage

type FreshnessCase = {report: Str, expected: Str}
type ServerCase = {id: Str, machine: Bool, requests: List[Str], code: Int, stdout: Str, stderr: Str}
type OptionCase = {id: Str, args: List[Str], requests: List[Str], code: Int, stdout: Str, stderr: Str}
type Fixture = {freshness_cases: List[FreshnessCase], usage_cases: List[ServerCase], option_cases: List[OptionCase], reasons_cases: List[ServerCase], malformed_cases: List[ServerCase], transport_cases: List[ServerCase], empty_cases: List[ServerCase]}

const HOST_A = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const HOST_B = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const HOST_C = "h_cccccccccccccccccccccccccccccccc"
const HOST_D = "h_dddddddddddddddddddddddddddddddd"

proc canonical(text: Str) -> Result[Str, Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  let base = doc.set("generatedAtMs", 0).set("origin", "ORIGIN")
  var result_doc = base
  if let Ok(raw_payload) = base.get("payload") {
    if let Ok(payload) = raw_payload.require(Map[Any]) {
      result_doc = base.set("payload", payload.set("fromMs", 0).set("toMs", 0))
    }
  }
  Ok(json.encode(result_doc)?)
}

proc normalize_target(target: Str) -> Str {
  rx"\?fromMs=[0-9]+&toMs=[0-9]+".replace(target, with: "?fromMs=FROM&toMs=TO")
}

proc normalize_text(text: Str, origin: Str, raw_targets: List[Str]) -> Str {
  var result = text.replace(origin, with: "ORIGIN")
  for target in raw_targets { result = result.replace(target, with: normalize_target(target)) }
  result
}

proc requested(connection: TcpConnection) -> Result[Str, Error] {
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 60s)?]); head = net.parse_request_head(request)? }
  assert head != null
  Ok(head.target)
}

proc respond(connection: TcpConnection, status: Int, body: Str) {
  let response = f"HTTP/1.1 {status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  let _ = connection.send(bytes.from_text(response), timeout: 60s)
  connection.close()
}

proc check_result(item: ServerCase, code: Int, output: Str, errors: Str, origin: Str, raw_targets: List[Str], strip_header: Bool) -> Result[Unit, Error] {
  let text0 = normalize_text(output, origin, raw_targets)
  let stderr = normalize_text(errors, origin, raw_targets)
  let text = if !item.machine and strip_header { text0.split("\n")[1..].join("\n") } else { text0 }
  assert ([normalize_target(target) for target in raw_targets] |> sort()) == item.requests, item.id
  assert code == item.code, item.id
  if item.machine {
    assert canonical(text)? == canonical(item.stdout)?, item.id
  } else {
    assert text == item.stdout, item.id
  }
  assert stderr == item.stderr, item.id
  Ok(())
}

proc fixture() -> Result[Fixture, Error] {
  json.read(p"tests/fixtures/services_usage.json")?.require(Fixture)
}

test freshness_and_null_retirement {
  let recorded = fixture()?
  let service = service_usage.Service(name: "web", hostIds: [HOST_A], unit: "web.service")
  for item in recorded.freshness_cases {
    let report = service_usage.report(json.decode(item.report)?)?
    let payload = service_usage.build([service], [], [], [service_usage.HostReport(host_id: HOST_A, report:)], "1h", 1, 2000000, true)?
    let groups = payload.get("hosts")?.require(List[Map[Any]])?
    let rows = groups[0].get("services")?.require(List[Map[Any]])?
    assert json.encode(rows[0].get("cgroup")?)? == json.encode(json.decode(item.expected)?)?
  }
}

proc usage_run(item: ServerCase) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  var options = ["services", "usage", "--window", "6h", "--origin", origin]
  if item.machine { options += ["--json"] }
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 4]), lifetime: 60s)?
  let services = f"""{{"services":[{{"name":"web","hostIds":["{HOST_A}"],"healthUrl":null,"unit":"web.service","createdAtMs":1}},{{"name":"cache","hostIds":["{HOST_A}","{HOST_B}"],"healthUrl":null,"unit":"cache.service","createdAtMs":1}},{{"name":"batch","hostIds":["{HOST_B}"],"healthUrl":null,"unit":null,"createdAtMs":1}},{{"name":"idle","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  let hosts = f"""{{"hosts":[{{"hostId":"{HOST_A}","name":"webhost"}},{{"hostId":"{HOST_B}","name":"batchhost"}}]}}"""
  var raw_targets: List[Str] = []
  for _ in range(item.requests.len()) {
    let connection = listener.accept(timeout: 60s)?
    let target = requested(connection)?
    raw_targets += [target]
    var body = ""
    if target == "/api/v1/services" { body = services } else if target == "/api/v1/hosts" { body = hosts } else if target.starts_with(f"/api/v1/hosts/{HOST_A}/services?") {
      body = f"""{{"hostId":"{HOST_A}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":[{{"atMs":1,"cpuCores":0.5,"memoryBytes":512,"ioBytesPerSec":0}},{{"atMs":2,"cpuCores":1.75,"memoryBytes":1048576,"ioBytesPerSec":0}}]}},{{"name":"cache","points":[{{"atMs":1,"cpuCores":0.1,"memoryBytes":null,"ioBytesPerSec":null}}]}}]}}"""
    } else if target.starts_with(f"/api/v1/hosts/{HOST_B}/services?") {
      body = f"""{{"hostId":"{HOST_B}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1h","services":[{{"name":"batch","points":[{{"atMs":1,"cpuCores":2,"memoryBytes":2097152,"ioBytesPerSec":0}}]}},{{"name":"cache","points":[]}}]}}"""
    } else if target == f"/api/v1/hosts/{HOST_B}/latest" { body = """{"receivedAtMs":1,"retired":{"atMs":1},"sample":{}}""" } else if target.ends_with("/latest") { body = """{"receivedAtMs":8000000000000000,"sample":{}}""" } else { fail f"unexpected request: {target}" }
    respond(connection, 200, body)
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  check_result(item, status.exit_code()?, output as Str, errors as Str, origin, raw_targets, true)
}

test service_usage_fixture_cases {
  let recorded = fixture()?
  for item in recorded.usage_cases { usage_run(item)? }
}

test service_usage_option_errors_and_help {
  let recorded = fixture()?
  for item in recorded.option_cases {
    if "--window_1h_--window_6h" in item.id { continue }
    let actual = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @item.args]))?
    assert actual.status.exit_code()? == item.code, item.id
    let stdout = (actual.stdout as Str).replace("http://127.0.0.1:1", with: "ORIGIN")
    let stderr = (actual.stderr as Str).replace("http://127.0.0.1:1", with: "ORIGIN")
    if "--json" in item.args {
      assert canonical(stdout)? == canonical(item.stdout)?, item.id
    } else {
      assert stdout == item.stdout, item.id
    }
    assert stderr == item.stderr, item.id
  }
  let duplicate = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "services", "usage", "--window", "1h", "--window", "6h", "--origin", "http://127.0.0.1:1"]))?
  assert duplicate.status.exit_code()? == 2
  assert "cannot be repeated" in duplicate.stderr as Str
}

proc reasons_run(item: ServerCase) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  var options = ["services", "usage", "--origin", origin]
  if item.machine { options += ["--json"] }
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 4]), lifetime: 60s)?
  let listing = f"""{{"services":[{{"name":"seen","hostIds":["{HOST_A}"],"healthUrl":null,"unit":"seen.service","createdAtMs":1}},{{"name":"gone","hostIds":["{HOST_A}"],"healthUrl":null,"unit":"gone.service","createdAtMs":1}},{{"name":"invalid","hostIds":["{HOST_A}"],"healthUrl":null,"unit":"invalid","createdAtMs":1}},{{"name":"missing","hostIds":["{HOST_A}"],"healthUrl":null,"unit":null,"createdAtMs":1}},{{"name":"mac","hostIds":["{HOST_B}"],"healthUrl":null,"unit":"mac.service","createdAtMs":1}},{{"name":"old","hostIds":["{HOST_C}"],"healthUrl":null,"unit":"old.service","createdAtMs":1}},{{"name":"unknown","hostIds":["{HOST_D}"],"healthUrl":null,"unit":"unknown.service","createdAtMs":1}},{{"name":"unplaced","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  let host_list = f"""{{"hosts":[{{"hostId":"{HOST_A}","name":"a"}},{{"hostId":"{HOST_B}","name":"b"}},{{"hostId":"{HOST_C}","name":"c"}},{{"hostId":"{HOST_D}","name":"d"}}]}}"""
  var raw_targets: List[Str] = []
  for _ in range(item.requests.len()) {
    let connection = listener.accept(timeout: 60s)?
    let target = requested(connection)?
    raw_targets += [target]
    var code = 200
    var body = ""
    if target == "/api/v1/services" { body = listing } else if target == "/api/v1/hosts" { body = host_list } else if "/services?" in target {
      let host_id = target.split("/")[4]
      body = f"""{{"hostId":"{host_id}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[]}}"""
    } else if target == f"/api/v1/hosts/{HOST_A}/latest" { body = """{"receivedAtMs":8000000000000000,"sample":{"services":[{"name":"seen"},{"name":"gone","unavailable":true}]}}""" } else if target == f"/api/v1/hosts/{HOST_B}/latest" { body = """{"receivedAtMs":8000000000000000,"sample":{"unavailable":["services"]}}""" } else if target == f"/api/v1/hosts/{HOST_C}/latest" { body = """{"receivedAtMs":1,"retired":{"atMs":1},"sample":{}}""" } else if target == f"/api/v1/hosts/{HOST_D}/latest" { code = 404; body = "{}" } else { fail f"unexpected request: {target}" }
    respond(connection, code, body)
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  var errors = b""
  while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
  let status = wait child?
  check_result(item, status.exit_code()?, output as Str, errors as Str, origin, raw_targets, true)
}

test missing_cgroup_reasons_match_recorded_fixture {
  let recorded = fixture()?
  for item in recorded.reasons_cases { reasons_run(item)? }
}

test unsupported_collation_fails_closed {
  let list = [service_usage.Service(name: "alpha", hostIds: [], unit: null), service_usage.Service(name: "éclair", hostIds: [], unit: null)]
  assert service_usage.build(list, [], [], [], "1h", 1, 2, true) is Err(_)
}

test host_limit_rejects_before_resource_reads {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let ids: List[Str] = collect {
    for i in range(201) {
      let suffix = f"{i}"
      yield "h_" + "0".repeat(32 - suffix.byte_len())? + suffix
    }
  }
  let services = json.encode({services: [{name: "a", hostIds: ids[..200], healthUrl: null, unit: null, createdAtMs: 1}, {name: "b", hostIds: ids[200..], healthUrl: null, unit: null, createdAtMs: 1}]})?
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "services", "usage", "--origin", origin, "--json"], accept: [4]), lifetime: 60s)?
  for i in range(2) {
    let connection = listener.accept(timeout: 60s)?
    let request = connection.recv(4096, timeout: 60s)?
    let head = net.parse_request_head(request)?
    assert head != null
    assert head.target == (if i == 0 { "/api/v1/services" } else { "/api/v1/hosts" })
    let body = if i == 0 { services } else { """{"hosts":[]}""" }
    connection.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 60s)
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
  let envelope = json.decode(output as Str)?.require(Map[Any])?
  let failure = envelope.get("error")?.require(Map[Any])?
  assert failure.get("code")?.require(Str)? == "contract"
  assert failure.get("message")?.require(Str)? == "service usage exceeds the 200-host development limit"
  assert (wait child?).exit_code()? == 4
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}

proc resource_sample(id: Str) -> Result[Str, Error] {
  let valid = f"""{{"hostId":"{HOST_A}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":[{{"atMs":1,"cpuCores":1,"memoryBytes":1,"ioBytesPerSec":1}}]}}]}}"""
  match id {
    "malformed_empty" => Ok("{}")
    "malformed_level" => Ok(valid.replace("\"cpuCores\":1", with: "\"cpuCores\":-1"))
    "malformed_time" => Ok(valid.replace("\"atMs\":1", with: "\"atMs\":-1"))
    "malformed_series" => Ok(f"""{{"hostId":"{HOST_A}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":{{}}}}]}}""")
    else => { fail f"unknown sample {id}" }
  }
}

test malformed_resource_responses_match_recorded_fixtures {
  let recorded = fixture()?
  for item in recorded.malformed_cases {
    let body = resource_sample(item.id)?
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let options = ["services", "usage", "--origin", origin, "--json"]
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4]), lifetime: 60s)?
    let listing = f"""{{"services":[{{"name":"web","hostIds":["{HOST_A}"],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
    var raw_targets: List[Str] = []
    for _ in range(item.requests.len()) {
      let connection = listener.accept(timeout: 60s)?
      let target = requested(connection)?
      raw_targets += [target]
      let response_body = if target == "/api/v1/services" { listing } else if target == "/api/v1/hosts" { """{"hosts":[]}""" } else { body }
      respond(connection, 200, response_body)
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    check_result(item, status.exit_code()?, output as Str, errors as Str, origin, raw_targets, false)?
  }
}

test service_resource_transport_errors_match_recorded_fixtures {
  let recorded = fixture()?
  for item in recorded.transport_cases {
    let status_code = match item.id { "transport_401" => 401, "transport_404" => 404, else => 500 }
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let options = ["services", "usage", "--origin", origin, "--json"]
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 3, 4]), lifetime: 60s)?
    let listing = f"""{{"services":[{{"name":"web","hostIds":["{HOST_A}"],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
    var raw_targets: List[Str] = []
    for _ in range(item.requests.len()) {
      let connection = listener.accept(timeout: 60s)?
      let target = requested(connection)?
      raw_targets += [target]
      var status = 200
      var response_body = listing
      if target == "/api/v1/services" { response_body = listing } else if target == "/api/v1/hosts" { response_body = """{"hosts":[]}""" } else { response_body = "{}"; status = status_code }
      respond(connection, status, response_body)
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    check_result(item, status.exit_code()?, output as Str, errors as Str, origin, raw_targets, false)?
  }
}

test empty_service_list_matches_recorded_fixtures {
  let recorded = fixture()?
  for item in recorded.empty_cases {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    var options = ["services", "usage", "--origin", origin]
    if item.machine { options += ["--json"] }
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [0, 4]), lifetime: 60s)?
    var raw_targets: List[Str] = []
    for _ in range(item.requests.len()) {
      let connection = listener.accept(timeout: 60s)?
      let target = requested(connection)?
      raw_targets += [target]
      respond(connection, 200, if target == "/api/v1/services" { """{"services":[]}""" } else { """{"hosts":[]}""" })
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 60s)? { output = bytes.concat([output, part]) }
    var errors = b""
    while let part = child.read_stderr(65536, timeout: 60s)? { errors = bytes.concat([errors, part]) }
    let status = wait child?
    check_result(item, status.exit_code()?, output as Str, errors as Str, origin, raw_targets, false)?
  }
}
