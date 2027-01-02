use runners

# Expected health responses and runner check results were recorded once from
# observer.mjs and runners.mjs under Node 26.13.1 at revision c7a90118. No Node runs here.
type HealthCase = {age: Int, result: Str?}
type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type Snapshot = {open: List[Str], pending: List[Pending]}

proc compare(sample: Map[Any]?, lane_order: List[Str], expected: Map[Any]) -> Result[Str, Error] {
  let reply = runners.health_response(0, sample, lane_order)?
  assert reply.status == expected.get("status")?.require(Int)?
  let actual_body = json.decode(json.encode(reply.body)?)?
  let expected_body = json.decode(json.encode(expected.get("body")?)?)?
  assert actual_body == expected_body
  Ok(json.encode(reply.body)?)
}

test health_projection_matches_recorded_javascript_and_redacts {
  let fixtures = json.read(p"deploy/observer/tests/fixtures/runner_health.json")?.require(Map[Any])?
  let responses = fixtures.get("responses")?.require(List[Map[Any]])?
  let base = """{"ok":true,"reason":"","pending":0,"verified":true,"disconnected":[],"queued":0,"queued_by_lane":{},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""
  let prefix = """{"ok":false,"reason":"lanes","pending":2,"verified":false,"disconnected":["pilot"],"queued":null,"queued_by_lane":{"pilot":null},"stalled":[{"lane":"pilot","reason":"demand unseen"}],"secret":"private-token","oldest":{"id":12345}}"""
  var lane = ""
  while lane.byte_len() < 270 { lane += "x" }
  let long = """{"ok":false,"reason":"","pending":0,"verified":true,"disconnected":[],"queued":null,"queued_by_lane":{""" + "\"" + lane + """":null},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""
  let cases: List[HealthCase] = [
    HealthCase(0, null),
    HealthCase(30001, base),
    HealthCase(30001, """{"ok":false}"""),
    HealthCase(0, """{"ok":true,"reason":"controller","pending":0,"verified":true,"disconnected":[],"queued":0,"queued_by_lane":{},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""),
    HealthCase(0, """{"ok":false,"reason":"controller"}"""),
    HealthCase(0, """{"ok":false,"pending":null,"stalled":[]}"""),
    HealthCase(0, """{"ok":false,"verified":true,"pending":2,"stalled":[]}"""),
    HealthCase(0, """{"ok":true,"verified":true,"stalled":[]}"""),
    HealthCase(0, base),
    HealthCase(0, prefix),
    HealthCase(0, """{"ok":false,"reason":"scheduler","pending":0,"verified":true,"disconnected":[],"queued":0,"queued_by_lane":{},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""),
    HealthCase(0, """{"ok":false,"reason":"","pending":0,"verified":true,"disconnected":[],"queued":0,"queued_by_lane":{},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""),
    HealthCase(0, """{"ok":false,"reason":"","pending":0,"verified":true,"disconnected":[],"queued":null,"queued_by_lane":{"zulu":null,"alpha":null},"stalled":[],"secret":"private-token","oldest":{"id":12345}}"""),
    HealthCase(29900, long),
  ]
  assert responses.len() == cases.len()
  for index in range(cases.len()) {
    let item = cases[index]
    let sample_text = if item.result == null { "null" } else { f"{{\"at\":{-item.age},\"result\":" + item.result + "}" }
    var queued_present = false
    var lane_order: List[Str] = []
    if item.result != null {
      let result_text = item.result ?? ""
      let result_doc = "{\"result\":" + result_text + "}"
      queued_present = "queued" in json.declared_keys(result_doc, path: ["result"])?
      if queued_present and "\"queued\":null" in result_text and "\"queued_by_lane\":" in result_text {
        lane_order = json.declared_keys(result_doc, path: ["result", "queued_by_lane"])?
      }
    }
    var sample: Map[Any]? = null
    if item.result != null {
      let decoded = json.decode(sample_text)?
      sample = decoded.require(Map[Any])?
    }
    let output = compare(sample, lane_order, responses[index])?
    assert "private-token" not in output and "12345" not in output, output
  }
}

const CHECK_CHILD = r"""
use runner-check as runner_check

cli main(url: Str) {
  let probed = runner_check.probe_observed(url)?
  print (json.encode({check: probed.check.wire, policy: probed.policy, assigned: probed.assigned})?)
}
"""

enum Scenario { HealthyCase, PendingCase, SchedulerCase, LanesCase, ControllerCase }

proc prepare_check(root: FsRoot) -> Result[Unit, Error] {
  root.write(p"child.xsh", CHECK_CHILD)
  (p"deploy/observer/runner-check.xsh").copy(to: root.host_path()? / "runner-check.xsh")
  Ok(())
}

proc strip_demand(fields: Map[Any]) -> Map[Any] {
  var result: Map[Any] = {}
  for {key, value} in fields {
    if key in ["queued", "stalled", "warming"] { continue }
    result[key] = value
  }
  result
}

proc project_like(source: Map[Any], shape: Map[Any]) -> Map[Any] {
  var result: Map[Any] = {}
  for {key, value} in source {
    if key in shape { result[key] = value }
  }
  result
}

test runner_check_results_project_without_normalizing_fields {
  let root = fs.tempdir_in(p".work/tmp")?
  prepare_check(root)?
  let fixtures = json.read(p"deploy/observer/tests/fixtures/runner_health.json")?.require(Map[Any])?
  let scenarios = fixtures.get("scenarios")?.require(Map[Any])?
  let cases: List[Scenario] = [.HealthyCase, .PendingCase, .SchedulerCase, .LanesCase, .ControllerCase]
  for scenario in cases {
    let name = match scenario {
      HealthyCase => "Healthy",
      PendingCase => "Pending",
      SchedulerCase => "Scheduler",
      LanesCase => "Lanes",
      ControllerCase => "Controller",
    }
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/operationalz"
    if scenario == .ControllerCase { listener.close() }
    let dir = root.host_path()?
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", url], env: {XSH_MODULE_PATH: dir.display()})
    let child = process.spawn_duplex(command, lifetime: 10s)?
    if scenario != .ControllerCase {
      let connection = listener.accept(timeout: 5s)?
      let _ = connection.recv(4096, timeout: 5s)?
      let pending = if scenario == .HealthyCase { 0 } else { 2 }
      let age = if scenario == .SchedulerCase or scenario == .LanesCase { 31000 } else { 0 }
      let sampled = time.now() - age
      let lanes = if scenario == .LanesCase { "{}" } else { """{"pilot":{"connected":true}}""" }
      let body = """{"ok":true,"policy":{"labels":["mac"],"lanes":[{"name":"pilot","trusted_refs":["refs/heads/main"],"trusted_repositories":["owner/repo"],"trusted_events":["push"],"trusted_workflows":["build.yml"]}]},"scheduler":{"assigned":{"pilot":0},"active":[],"max_concurrency":1,"sampled_at_ms":""" + f"{sampled}" + ",\"unconfirmed_removals\":" + f"{pending}" + """},"github_session":{"connected":true,"lanes":""" + lanes + """},"vm_execution":{"verified":true}}"""
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok
    let result = output as Str
    let probed = json.decode(result)?.require(Map[Any])?
    let probe_check = probed.get("check")?.require(Map[Any])?
    let fixture = scenarios.get(name)?.require(Map[Any])?
    let expected_check = fixture.get("check")?.require(Map[Any])?
    if scenario == .ControllerCase {
      assert probe_check == expected_check
    } else {
      assert probe_check == strip_demand(expected_check)
      let policy_value: Any? = (probed.get("policy") ?? null).require(Any?) ?? null
      let lanes = runners.policy_lanes(policy_value)?
      var callback_status = probe_check
      let assigned_value: Any? = (probed.get("assigned") ?? null).require(Any?) ?? null
      if assigned_value != null { callback_status = callback_status.set("assigned", assigned_value) }
      let states = [runners.ScanStatus(key: lane.key, lane_name: lane.name, next_ms: 0, has_result: true, jobs: [], expires_ms: 1000) for lane in lanes]
      let demand = runners.queue_snapshot(true, callback_status, 0, lanes, states, {})?
      var wire = probe_check
      for {key: key, value: value} in demand.sample { wire = wire.set(key, value) }
      let stalled_rows = match demand.sample.get("stalled") { Ok(value) => value.require(List[Any])?, Err(_) => [] }
      let status_ok = probe_check.get("ok")?.require(Bool)? ?? false
      let warming = status_ok and (demand.sample.get("warming")?.require(Bool)? ?? false) and stalled_rows.is_empty()
      let ok = status_ok and (demand.sample.get("queued") ?? null) != null and stalled_rows.is_empty()
      wire = wire.set("warming", warming).set("ok", ok)
      assert project_like(wire, expected_check) == expected_check
      let lane_order = [lane.name for lane in lanes]
      let sample: Map[Any] = {at: 0, result: wire}
      let expected_health = fixture.get("health")?.require(Map[Any])?
      let _ = compare(sample, lane_order, expected_health)?
    }
    if scenario == .ControllerCase {
      let expected_health = fixture.get("health")?.require(Map[Any])?
      let sample: Map[Any] = {at: 0, result: probe_check}
      let _ = compare(sample, [], expected_health)?
    }
  }
}
