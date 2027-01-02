# Expected health responses and runner check results were recorded once from
# observer.mjs and runners.mjs under Node 26.13.1 before their deletion. No Node runs here.
type HealthCase = {age: Int, result: Str?}

proc compare(root: FsRoot, sample: Str, expected: Map[Any]) -> Result[Str, Error] {
  root.write(p"input.json", "{\"now\":0,\"sample\":" + sample + "}")
  let input = root.host_path()? / p"input.json"
  let actual = run.capture --text --timeout=5s xsh deploy/observer/runner-health.xsh -- $input
  assert actual.status.ok, actual.stderr
  let output = json.decode(actual.stdout)?.require(Map[Any])?
  assert output.get("status")?.require(Int)? == expected.get("status")?.require(Int)?
  assert output.get("body")? == expected.get("body")?
  Ok(actual.stdout)
}

test offline_runner_health_matches_recorded_javascript_and_redacts {
  let root = fs.tempdir_in(p".work/tmp")?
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
    let sample = if item.result == null { "null" } else { f"{{\"at\":{-item.age},\"result\":" + item.result + "}" }
    let output = compare(root, sample, responses[index])?
    assert "private-token" not in output and "12345" not in output, output
  }
  for result in ["{}", """{"ok":false}""", """{"ok":false,"queued":null,"stalled":[]}"""] {
    root.write(p"invalid.json", """{"now":0,"sample":{"at":0,"result":""" + result + "}}")
    let input = root.host_path()? / p"invalid.json"
    let rejected = run.capture --text --timeout=5s xsh deploy/observer/runner-health.xsh -- $input
    assert !rejected.status.ok
    assert rejected.stdout == ""
  }
}

const CHECK_CHILD = r"""
use cycle
use runner-check as runner_check

proc observe(policy: Any, status: Map[Any]) -> Result[Map[Any], Error] {
  Ok({queued: 0, stalled: [], warming: false})
}

cli main(url: Str) {
  let result = runner_check.check_observed(url, observe)?
  print (json.encode(result.wire)?)
}
"""

enum Scenario { Healthy, Pending, Scheduler, Lanes, Controller }

proc prepare_check(root: FsRoot) -> Result[Unit, Error] {
  root.write(p"child.xsh", CHECK_CHILD)
  for name in ["runner-check.xsh", "cycle.xsh", "evidence.xsh", "incident.xsh", "outbox_state.xsh"] {
    (p"deploy/observer" / name).copy(to: root.host_path()? / name)
  }
  Ok(())
}

test runner_check_results_project_without_normalizing_fields {
  let root = fs.tempdir_in(p".work/tmp")?
  prepare_check(root)?
  let fixtures = json.read(p"deploy/observer/tests/fixtures/runner_health.json")?.require(Map[Any])?
  let scenarios = fixtures.get("scenarios")?.require(Map[Any])?
  let cases: List[Scenario] = [.Healthy, .Pending, .Scheduler, .Lanes, .Controller]
  for scenario in cases {
    let name = match scenario {
      Healthy => "Healthy",
      Pending => "Pending",
      Scheduler => "Scheduler",
      Lanes => "Lanes",
      Controller => "Controller",
    }
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/operationalz"
    if scenario == .Controller { listener.close() }
    let dir = root.host_path()?
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", url], env: {XSH_MODULE_PATH: dir.display()})
    let child = process.spawn_duplex(command, lifetime: 10s)?
    if scenario != .Controller {
      let connection = listener.accept(timeout: 5s)?
      let _ = connection.recv(4096, timeout: 5s)?
      let pending = if scenario == .Healthy { 0 } else { 2 }
      let age = if scenario == .Scheduler or scenario == .Lanes { 31000 } else { 0 }
      let sampled = time.now() - age
      let lanes = if scenario == .Lanes { "{}" } else { """{"pilot":{"connected":true}}""" }
      let body = """{"ok":true,"policy":{"labels":["mac"],"lanes":[{"name":"pilot","trusted_refs":["refs/heads/main"],"trusted_repositories":["owner/repo"],"trusted_events":["push"],"trusted_workflows":["build.yml"]}]},"scheduler":{"assigned":{"pilot":0},"active":[],"max_concurrency":1,"sampled_at_ms":""" + f"{sampled}" + ",\"unconfirmed_removals\":" + f"{pending}" + """},"github_session":{"connected":true,"lanes":""" + lanes + """},"vm_execution":{"verified":true}}"""
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok
    let result = output as Str
    let fields = json.decode(result)?.require(Map[Any])?
    let fixture = scenarios.get(name)?.require(Map[Any])?
    assert fields == fixture.get("check")?.require(Map[Any])?
    match scenario {
      Healthy => { assert fields.get("ok")?.require(Bool)? }
      Pending => { assert fields.get("pending")?.require(Int)? == 2 }
      Scheduler => { assert fields.get("reason")?.require(Str)? == "scheduler" }
      Lanes => { assert fields.get("reason")?.require(Str)? == "lanes" }
      Controller => { assert json.decode(result)? == json.decode("""{"ok":false,"reason":"controller"}""")? }
    }
    let sample = """{"at":0,"result":""" + result.trim() + "}"
    let expected_health = fixture.get("health")?.require(Map[Any])?
    let _ = compare(root, sample, expected_health)?
  }
}
