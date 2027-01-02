use cycle
use incident
use outbox_state as outbox

# Expected snapshots and flush results were recorded once from observer.mjs
# under Node 26.13.1 before the Node implementation was deleted. No Node runs here.
const AT = 1704067200123
const DATE = "2024-01-01T00:00:00.123Z"
const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"

type Snapshot = {open: List[Str], pending: List[Map[Any]], evidence: List[Map[Any]], receipts: List[Map[Any]]}
type Reference = {first: Bool, second: Bool, third: Bool, snapshots: List[Snapshot], attempts: List[Str], writes: List[Str], writeCount: Int}

proc rows(dir: Path, name: Str) -> Result[List[Map[Any]], Error] {
  let file = dir / name
  return [] unless file.exists()
  let result: List[Map[Any]] = collect {
    for line in file.read_lines()? {
      let row = json.decode(line)?.require(Map[Any])?
      yield row.remove("at")
    }
  }
  Ok(result)
}

proc snapshot(dir: Path) -> Result[Snapshot, Error] {
  let state = outbox.reconstruct(dir)?
  let pending: List[Map[Any]] = [{id: item.id, condition: item.condition, transition: item.transition} for item in state.pending]
  Ok(Snapshot(open: state.open, pending:, evidence: rows(dir, "evidence.jsonl")?, receipts: rows(dir, "runner-delivered.jsonl")?))
}

proc round(dir: Path, state: cycle.State, ok: Bool, incident_state: incident.State) -> Result[cycle.State, Error] {
  let envelope = json.encode({payload: {incident: {state: incident_state}}})?
  let observation = incident.interpret(json.decode(envelope)?.require()?)?
  let check = cycle.CapturedCheck("health", cycle.CheckResult(ok:, wire: {ok}))
  cycle.run_round(dir, state, false, [check], [cycle.Incident("stuff", observation)], AT, reserve_bytes: 0)
}

test delivery_survives_cycle_restart_and_recovery [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "cycle-delivery")?
  let actual_dir = root / "actual"
  actual_dir.mkdir()
  outbox.transition(actual_dir, "smolrunners", true, true, DATE, A)
  outbox.transition(actual_dir, "smolrunners-worker", true, true, DATE, B)
  let expected = json.read(p"deploy/observer/tests/fixtures/cycle_delivery.json")?.require(Reference)?
  var state = round(actual_dir, cycle.State(false), false, .Incident)?
  var snapshots = [snapshot(actual_dir)?]
  let first = outbox.flush(actual_dir, [.Success, .Failure], DATE)?
  snapshots += [snapshot(actual_dir)?]
  assert !state.exhausted
  state = round(actual_dir, cycle.State(false), true, .Healthy)?
  assert !state.exhausted
  snapshots += [snapshot(actual_dir)?]
  let second = outbox.flush(actual_dir, [.Success], DATE)?
  snapshots += [snapshot(actual_dir)?]
  let third = outbox.flush(actual_dir, [], DATE)?
  snapshots += [snapshot(actual_dir)?]
  assert first == expected.first and second == expected.second and third == expected.third
  assert !first and second and third
  assert json.encode(snapshots)? == json.encode(expected.snapshots)?
  assert expected.attempts == [A, B, B] and expected.writes == [A, B] and expected.writeCount == 2
  assert snapshots[0].pending.len() == 2 and snapshots[0].receipts.is_empty()
  assert snapshots[1].pending.len() == 1 and snapshots[1].pending[0].get("id")?.require(Str)? == B
  assert snapshots[1].receipts.len() == 1 and snapshots[3].receipts.len() == 2
  assert snapshots[2].open == ["smolrunners", "smolrunners-worker"]
  assert snapshots[3].pending.is_empty() and snapshots[3] == snapshots[4]
}
