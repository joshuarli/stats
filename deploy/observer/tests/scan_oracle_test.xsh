use cycle
use incident
use outbox_state as outbox
use scan

# Expected snapshots were recorded once from observer.mjs under Node 26.13.1
# before the Node implementation was deleted. No Node runs here.
type Snapshot = {name: Str, open: List[Str], evidence: List[Map[Any]], alerts: List[Map[Any]]}

proc rows(dir: Path, name: Str) -> Result[List[Map[Any]], Error] {
  let file = dir / name
  return [] unless file.exists()
  let entries: List[Map[Any]] = collect {
    for line in file.read_lines()? { yield json.decode(line)?.require(Map[Any])?.remove("at") }
  }
  Ok(entries)
}

proc snapshot(dir: Path, name: Str) -> Result[Snapshot, Error] {
  Ok(Snapshot(name:, open: outbox.reconstruct(dir)?.open, evidence: rows(dir, "evidence.jsonl")?, alerts: rows(dir, "alerts.jsonl")?))
}

proc result(ok: Bool) -> cycle.CheckResult { cycle.CheckResult(ok:, wire: {ok}) }

const AT = 1704067200000

test serial_replay_matches_incumbent_journals [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "scan-oracle")?
  let actual_dir = root / "actual"
  actual_dir.mkdir()
  let expected = json.read(p"deploy/observer/tests/fixtures/scan_oracle.json")?.require(List[Snapshot])?
  var prior = cycle.State(false)
  let snapshots: List[Snapshot] = collect {
   for phase in range(2) {
    var state = scan.begin(actual_dir, prior, phase == 0, "web=http://127.0.0.1:1234", "db=127.0.0.1:4321", "stuff,other", true, 20, AT + phase * 1000, reserve_bytes: 0)?
    let host_result = cycle.CheckResult(phase == 0, {ok: phase == 0, result: {payload: {hosts: []}}})
    let runner = if phase == 0 { cycle.runner_failure(.Controller) } else { cycle.runner_status(true, cycle.RunnerSnapshot(verified: true, disconnected: [], pending: 0, active: 1, capacity: 2)) }
    let results = [host_result, result(phase != 0), runner, result(phase != 0), result(true)]
    for item in results {
      guard let next = scan.next(state) else { fail "missing scheduled check" }
      state = scan.complete_check(actual_dir, state, item, AT + phase * 1000 + state.index + 1, reserve_bytes: 0)?
      yield snapshot(actual_dir, next.condition)?
    }
    let states = if phase == 0 { ["incident", "unknown"] } else { ["ok", "silent"] }
    for name in states {
      guard let next = scan.next(state) else { fail "missing scheduled incident" }
      let envelope: Any? = json.decode("{\"payload\":{\"incident\":{\"state\":\"" + name + "\",\"secret\":\"synthetic-secret\"}}}")?.require()?
      state = scan.complete_incident(actual_dir, state, incident.interpret(envelope)?, AT + phase * 1000 + state.index + 1, reserve_bytes: 0)?
      yield snapshot(actual_dir, next.condition)?
    }
    assert scan.next(state) == null
    prior = state.state
   }
  }
  assert json.encode(snapshots)? == json.encode(expected)?
  assert "synthetic-secret" not in json.encode(snapshots)?
}
