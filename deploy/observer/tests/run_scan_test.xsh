use cycle
use health
use hosts-check as hosts_check
use incident
use outbox_state as outbox
use run_scan
use scan

const SERVER = r"""
import http from 'node:http';
const server = http.createServer((req, res) => { res.writeHead(req.url === '/fail' ? 503 : 204).end(); });
server.listen(0, '127.0.0.1', () => console.log(server.address().port));
"""
const NODE = r"""
import {existsSync, readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {appendRotating, Outbox, recordIncident} from './deploy/observer/observer.mjs';
const dir = process.argv[1];
for (let phase = 0; phase < 2; phase++) {
  const box = new Outbox(dir);
  box.transition('evidence-space', false);
  const checks = [
    ['hosts', {ok:phase === 1, result:{payload:{hosts:[]}}}],
    ['health', {ok:true}],
    ['smolrunners', phase === 0 ? {ok:false,reason:'controller'} : {ok:true,verified:true,disconnected:[],pending:0,active:1,capacity:2}],
    ['web', {ok:phase === 0}], ['db', {ok:true}],
  ];
  for (const [condition, result] of checks) {
    appendRotating(resolve(dir, 'evidence.jsonl'), {at:new Date().toISOString(), condition, ...result}, {reserveBytes:0});
    box.transition(condition, !result.ok);
  }
  for (const [service, state] of [['stuff', phase === 0 ? 'incident' : 'ok'], ['other', phase === 0 ? 'unknown' : 'silent']]) {
    appendRotating(resolve(dir, 'evidence.jsonl'), {at:new Date().toISOString(), condition:`incident:${service}`, state}, {reserveBytes:0});
    recordIncident(box, service, state);
  }
}
function rows(name) { const p=resolve(dir,name); return existsSync(p) ? readFileSync(p,'utf8').trim().split('\n').map(line=>{const {at,...rest}=JSON.parse(line); return rest;}) : []; }
console.log(JSON.stringify({evidence:rows('evidence.jsonl'),alerts:rows('alerts.jsonl'),open:[...new Outbox(dir).open]}));
"""
const INTERRUPTED = r"""
use deploy.observer.cycle
use deploy.observer.incident
use deploy.observer.run_scan
use deploy.observer.scan
proc check(kind: scan.Kind) -> Result[cycle.CheckResult, Error] {
  if kind == .Health {
    print "blocked"
    io.flush_stdout()
    time.sleep(60s)
  }
  Ok(cycle.CheckResult(false, {ok:false}))
}
proc observed(service: Str) -> Result[incident.Observation, Error] { incident.interpret(null) }
cli main(dir: Path) {
  let _ = run_scan.run_cycle(dir, cycle.State(false), false, null, null, null, false, 1, check, observed, reserve_bytes: 0)?
}
"""

proc rows(dir: Path, name: Str) -> Result[List[Map[Any]], Error] {
  let file = dir / name
  return [] unless file.exists()
  let result: List[Map[Any]] = collect {
    for line in file.read_lines()? { yield json.decode(line)?.require(Map[Any])?.remove("at") }
  }
  Ok(result)
}

proc check(kind: scan.Kind) -> Result[cycle.CheckResult, Error] {
  let scratch = fp"{e"RUN_SCAN_TEST_DIR"?}"
  let phase = (scratch / "phase.txt").read_text()?.parse_int()?
  let open = outbox.reconstruct(scratch)?.open
  if kind == .Hosts {
    let value = hosts_check.interpret(phase == 1, b"{\"payload\":{\"hosts\":[]}}")?
    return Ok(cycle.CheckResult(value.ok, value.wire))
  }
  if kind == .Health {
    assert "hosts" in open == (phase == 0)
    time.sleep(20ms)
    let value = health.interpret(health.Response(status: 200, content_type: "application/json", body: "{\"service\":\"stats\",\"status\":\"ok\",\"checks\":{}}"))
    return Ok(cycle.CheckResult(value.ok, {ok: value.ok}))
  }
  if kind == .Runner {
    assert rows(scratch, "evidence.jsonl")?.len() == phase * 7 + 2
    return Ok(cycle.runner_failure(.Controller)) when phase == 0
    return Ok(cycle.runner_status(true, cycle.RunnerSnapshot(verified: true, disconnected: [], pending: 0, active: 1, capacity: 2)))
  }
  fail "unexpected callback"
}

proc observed(service: Str) -> Result[incident.Observation, Error] {
  let scratch = fp"{e"RUN_SCAN_TEST_DIR"?}"
  let phase = (scratch / "phase.txt").read_text()?.parse_int()?
  let recorded = rows(scratch, "evidence.jsonl")?
  assert recorded.len() == phase * 7 + (if service == "stuff" { 5 } else { 6 })
  let current = outbox.reconstruct(scratch)?
  if service == "other" { assert "incident:stuff" in current.open == (phase == 0) }
  let state = if service == "stuff" { if phase == 0 { "incident" } else { "ok" } } else { if phase == 0 { "unknown" } else { "silent" } }
  incident.interpret(json.decode(f"{{\"payload\":{{\"incident\":{{\"state\":\"{state}\",\"secret\":\"synthetic-secret\"}}}}}}")?.require()?)
}

proc unavailable(kind: scan.Kind) -> Result[cycle.CheckResult, Error] {
  fail "unavailable" if kind == .Health
  Ok(cycle.CheckResult(false, {ok: false}))
}

proc empty_incident(service: Str) -> Result[incident.Observation, Error] {
  fail "missing service" if service == ""
  incident.interpret(null)
}

proc healthy(kind: scan.Kind) -> Result[cycle.CheckResult, Error] {
  fail "unexpected check" if kind != .Hosts and kind != .Health
  Ok(cycle.CheckResult(true, {ok: true}))
}

proc invalid_incident(service: Str) -> Result[incident.Observation, Error] {
  fail "interrupted incident" if service == "stuff"
  incident.interpret(null)
}

test two_cycles_execute_ordered_probes_and_reopen_outbox { |ctx|
  let root = test.temp_dir(ctx, name: "run-scan")?
  let scratch = root / "actual"
  scratch.mkdir()
  let node_dir = root / "node"
  node_dir.mkdir()
  let node = process.which("node")?
  let server = process.spawn_duplex(process.command_argv(node, [node, "--input-type=module", "-e", SERVER], env_clear: true), lifetime: 30s)?
  defer { server.cancel(signal: "TERM", kill_after: 1s) }
  guard let port_line = server.read_stdout_line(128, timeout: 5s)? else { fail "server did not start" }
  let port = port_line as Str as Int
  var state = cycle.State(false)
  let start = time.now()
  let before = time.monotonic()?
  env ({RUN_SCAN_TEST_DIR: scratch.display()}) {
    for i in range(2) {
      (scratch / "phase.txt").write(f"{i}")
      let route = if i == 0 { "ok" } else { "fail" }
      let http = f"web=http://127.0.0.1:{port}/{route}"
      let tcp = f"db=127.0.0.1:{port}"
      state = run_scan.run_cycle(scratch, state, false, http, tcp, "stuff,other", true, 25, check, observed, reserve_bytes: 0)?
    }
  }
  assert !state.exhausted
  assert time.monotonic()? - before >= 85000000
  let lines = (scratch / "evidence.jsonl").read_lines()?
  assert lines.len() == 14
  var last = ""
  for line in lines {
    let at = json.decode(line)?.require(Map[Any])?.get("at")?.require(Str)?
    assert at >= last
    last = at
  }
  assert time.now() >= start
  let result = process.capture(process.command_argv(node, [node, "--input-type=module", "-e", NODE, node_dir], env_clear: true, timeout: 10s))?
  assert result.status.ok, result.stderr as Str
  let expected = json.decode(result.stdout as Str)?.require(Map[Any])?
  let actual: Map[Any] = {evidence: rows(scratch, "evidence.jsonl")?, alerts: rows(scratch, "alerts.jsonl")?, open: outbox.reconstruct(scratch)?.open}
  assert json.encode(actual)? == json.encode(expected)?
  assert "synthetic-secret" not in json.encode(actual)?
}

test preflight_and_unavailable_input_stop_before_later_checks { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-fail")?
  for target in ["web=http://127.0.0.1:0/", "web=http://127.0.0.1:65536/", "web=http://127.0.0.1:1/path^bad"] {
    assert run_scan.run_cycle(dir, cycle.State(false), true, target, null, null, false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  }
  assert run_scan.run_cycle(dir, cycle.State(false), true, null, "db=127.0.0.1:65536", null, false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert run_scan.run_cycle(dir, cycle.State(false), true, null, null, null, false, 0, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert run_scan.run_cycle(dir, cycle.State(false), true, null, null, null, false, 2147483648, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert run_scan.run_cycle(dir, cycle.State(false), true, "x".repeat(65537)?, null, null, false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert run_scan.run_cycle(dir, cycle.State(false), true, null, null, "stuff,stuff", false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert (fs.children(dir)? |> count()) == 0
  assert run_scan.run_cycle(dir, cycle.State(false), false, null, null, "stuff", false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert rows(dir, "evidence.jsonl")?.len() == 1
  assert rows(dir, "evidence.jsonl")?[0].get("condition")?.require(Str)? == "hosts"
  assert "hosts" in outbox.reconstruct(dir)?.open
  let recovered = run_scan.run_cycle(dir, cycle.State(false), false, null, null, null, false, 1, healthy, empty_incident, reserve_bytes: 0)?
  assert !recovered.exhausted
  assert "hosts" not in outbox.reconstruct(dir)?.open
  assert rows(dir, "evidence.jsonl")?.len() == 3
}

test refused_loopback_and_unknown_incident { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-refused")?
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  listener.close()
  outbox.transition(dir, "incident:stuff", true, false, "2024-01-01T00:00:00.000Z", null)
  let http = f"web=http://127.0.0.1:{port}/"
  let tcp = f"db=127.0.0.1:{port}"
  let state = run_scan.run_cycle(dir, cycle.State(false), false, http, tcp, "stuff", false, 1, healthy, empty_incident, reserve_bytes: 0)?
  assert !state.exhausted
  let open = outbox.reconstruct(dir)?.open
  assert "web" in open and "db" in open and "incident:stuff" in open
  let evidence = rows(dir, "evidence.jsonl")?
  assert [row.get("condition")?.require(Str)? for row in evidence] == ["hosts", "health", "web", "db", "incident:stuff"]
  assert evidence[2].get("ok")?.require(Bool)? == false
  assert evidence[3].get("ok")?.require(Bool)? == false
}

test exhaustion_state_survives_and_recovers { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-space")?
  var state = run_scan.run_cycle(dir, cycle.State(false), true, null, null, null, false, 1, healthy, empty_incident, reserve_bytes: 9007199254740991)?
  assert state.exhausted
  assert rows(dir, "exhaustion.jsonl")?.len() == 1
  state = run_scan.run_cycle(dir, state, true, null, null, null, false, 1, healthy, empty_incident, reserve_bytes: 9007199254740991)?
  assert state.exhausted and rows(dir, "exhaustion.jsonl")?.len() == 1
  state = run_scan.run_cycle(dir, state, false, null, null, null, false, 1, healthy, empty_incident, reserve_bytes: 0)?
  assert !state.exhausted
  assert rows(dir, "evidence.jsonl")?.len() == 2
  assert "evidence-space" not in outbox.reconstruct(dir)?.open
}

test incident_failure_leaves_completed_checks_durable { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-incident-fail")?
  assert run_scan.run_cycle(dir, cycle.State(false), false, null, null, "stuff,other", false, 1, healthy, invalid_incident, reserve_bytes: 0) is Err(_)
  let evidence = rows(dir, "evidence.jsonl")?
  assert [row.get("condition")?.require(Str)? for row in evidence] == ["hosts", "health"]
  assert !(dir / "alerts.jsonl").exists()?
}

test failed_journal_stops_before_any_later_probe { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-journal")?
  (dir / "evidence.jsonl").mkdir()
  assert run_scan.run_cycle(dir, cycle.State(false), false, null, null, "stuff", false, 1, unavailable, empty_incident, reserve_bytes: 0) is Err(_)
  assert !(dir / "alerts.jsonl").exists()?
}

test interrupted_acquisition_preserves_prior_step { |ctx|
  let dir = test.temp_dir(ctx, name: "run-scan-interrupt")?
  let script = dir / "interrupt.xsh"
  script.write(INTERRUPTED)
  let runtime = process.which("xsh")?
  let scratch = f"{fs.cwd()?}/.work/tmp"
  let child = process.spawn_duplex(process.command_argv(runtime, [runtime, script, "--", dir], env: {XSH_MODULE_PATH: ".", HOME: scratch, XDG_CACHE_HOME: scratch}, env_clear: true), lifetime: 10s)?
  let line = child.read_stdout_line(128, timeout: 5s)?
  assert line == b"blocked"
  child.cancel(signal: "TERM", kill_after: 1s)
  assert rows(dir, "evidence.jsonl")?.len() == 1
  assert "hosts" in outbox.reconstruct(dir)?.open
}
