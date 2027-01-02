# Execute the incumbent HTTP health server with the exact sample used by XSH.
const HEALTH_ORACLE = r"""
import { readFileSync } from 'node:fs';
import { healthServer } from './deploy/observer/runners.mjs';
const { sample } = JSON.parse(readFileSync(process.argv[1], 'utf8'));
const server = healthServer(() => sample && ({ at: performance.now() + sample.at, result: sample.result }));
await new Promise(done => server.listen(0, '127.0.0.1', done));
const response = await fetch(`http://127.0.0.1:${server.address().port}/health`);
console.log(JSON.stringify({ status: response.status, body: await response.json() }));
await new Promise(done => server.close(done));
"""

# The controller and scenarios are supplied by XSH; Node only calls runnerCheck.
const CHECK_ORACLE = """
const url = process.argv[1];
process.argv[1] = './deploy/observer/runner-health.xsh';
const { runnerCheck } = await import('./deploy/observer/observer.mjs');
console.log(JSON.stringify(await runnerCheck(url, () => ({ queued: 0, stalled: [], warming: false }))));
"""

type HealthCase = {age: Int, result: Str?}

proc compare(root: FsRoot, sample: Str) -> Result[Str, Error] {
  root.write(p"input.json", "{\"now\":0,\"sample\":" + sample + "}")
  let input = root.host_path()? / p"input.json"
  let expected = run.capture --text --timeout=5s node --input-type=module -e $HEALTH_ORACLE $input
  assert expected.status.ok, expected.stderr
  let actual = run.capture --text --timeout=5s xsh deploy/observer/runner-health.xsh -- $input
  assert actual.status.ok, actual.stderr
  assert json.decode(actual.stdout)? == json.decode(expected.stdout)?, actual.stdout
  Ok(actual.stdout)
}

test offline_runner_health_matches_javascript_and_redacts {
  let root = fs.tempdir_in(p".work/tmp")?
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
  for case in cases {
    let sample = if case.result == null { "null" } else { f"{{\"at\":{-case.age},\"result\":" + case.result + "}" }
    let output = compare(root, sample)?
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

enum Scenario { Healthy, Pending, Scheduler, Lanes, Controller }

test runner_check_results_project_without_normalizing_fields {
  let root = fs.tempdir_in(p".work/tmp")?
  let cases: List[Scenario] = [.Healthy, .Pending, .Scheduler, .Lanes, .Controller]
  for scenario in cases {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/operationalz"
    if scenario == .Controller { listener.close() }
    let command = process.command_argv("node", ["node", "--input-type=module", "-e", CHECK_ORACLE, url])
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
    match scenario {
      Healthy => { assert fields.get("ok")?.require(Bool)? }
      Pending => { assert fields.get("pending")?.require(Int)? == 2 }
      Scheduler => { assert fields.get("reason")?.require(Str)? == "scheduler" }
      Lanes => { assert fields.get("reason")?.require(Str)? == "lanes" }
      Controller => { assert json.decode(result)? == json.decode("""{"ok":false,"reason":"controller"}""")? }
    }
    let _ = compare(root, """{"at":0,"result":""" + result.trim() + "}")?
  }
}
