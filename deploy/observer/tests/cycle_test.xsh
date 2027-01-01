use cycle
use incident
use outbox_state as outbox

const AT = 1704067200123
const FIXTURE = r"""[
 {"low":true,"reserve":0,"checks":[{"condition":"hosts","ok":true,"has_result":true,"result":null},{"condition":"health","ok":false,"has_result":false},{"condition":"smolrunners","ok":true,"has_result":false,"runner":{"verified":true,"disconnected":[],"pending":0,"active":2,"capacity":4}}],"incidents":[{"service":"stuff","envelope":{"payload":{"incident":{"state":"incident","secret":"synthetic-secret","reason":null,"operations":[{"state":"clear"},{"state":"failing","operation":"work"}],"coverage":null}}}}]},
 {"low":true,"reserve":9007199254740991,"checks":[{"condition":"health","ok":true,"has_result":false},{"condition":"web","ok":false,"has_result":false},{"condition":"smolrunners","ok":false,"has_result":false,"runner":{"reason":"controller"}}],"incidents":[{"service":"stuff","envelope":{"payload":{"incident":{"state":"unknown"}}}}]},
 {"low":true,"reserve":9007199254740991,"checks":[{"condition":"web","ok":false,"has_result":false}],"incidents":[]},
 {"low":false,"reserve":0,"checks":[{"condition":"health","ok":true,"has_result":false},{"condition":"smolrunners","ok":false,"has_result":false,"runner":{"reason":"controller"}},{"condition":"smolrunners","ok":false,"has_result":false,"runner":{"reason":"lanes"}},{"condition":"smolrunners","ok":false,"has_result":false,"runner":{"reason":"scheduler"}}],"incidents":[{"service":"stuff","envelope":{"payload":{"incident":{"state":"cancelling"}}}}]},
 {"low":true,"reserve":9007199254740991,"checks":[{"condition":"health","ok":false,"has_result":false}],"incidents":[{"service":"stuff","envelope":{"payload":{"incident":{"state":"silent"}}}}]},
 {"low":false,"reserve":0,"checks":[],"incidents":[{"service":"stuff","envelope":null},{"service":"stuff","envelope":{"payload":{"incident":{"state":"ok"}}}}]}
]"""

# Uses the actual exported append, outbox and incident routines. The private
# main-loop closure is reproduced only as the reference driver, not as an oracle
# substitute for those routines. No observer loop or network client is started.
const NODE = r"""
import {readFileSync, writeFileSync, existsSync} from 'node:fs';
import {resolve} from 'node:path';
const dir = process.argv[1], input = process.argv[2];
const {appendRotating, appendDurable, EvidenceExhausted, Outbox, recordIncident, incidentCheck} = await import('./deploy/observer/observer.mjs');
writeFileSync(resolve(dir, 'statsctl.mjs'), `import {readFileSync} from 'node:fs';
export async function main(args, {io}) { io.stdout(readFileSync(new URL('./current.json', import.meta.url), 'utf8')); return 0; }`);
const phases = JSON.parse(readFileSync(input, 'utf8'));
const box = new Outbox(dir, undefined);
let exhausted = false;
function record(value, reserveBytes) {
  try { appendRotating(resolve(dir, 'evidence.jsonl'), {at:new Date().toISOString(), ...value}, {reserveBytes}); exhausted = false; }
  catch (e) {
    if (!(e instanceof EvidenceExhausted)) throw e;
    if (!exhausted) appendDurable(resolve(dir, 'exhaustion.jsonl'), {at:new Date().toISOString(), condition:'evidence', ok:false, exhausted:e.message});
    exhausted = true;
  }
}
function rows(name) {
  const p = resolve(dir, name);
  return existsSync(p) ? readFileSync(p, 'utf8').trim().split('\n').filter(Boolean).map(line => { const {at, ...rest} = JSON.parse(line); return rest; }) : [];
}
const snapshots = [];
for (const phase of phases) {
  box.transition('evidence-space', phase.low);
  for (const c of phase.checks) {
    record({condition:c.condition, ok:c.ok, ...(c.has_result ? {result:c.result} : {}), ...(c.runner ?? {})}, phase.reserve);
    box.transition(c.condition, !c.ok);
  }
  for (const i of phase.incidents) {
    writeFileSync(resolve(dir, 'current.json'), JSON.stringify(i.envelope));
    const result = await incidentCheck(resolve(dir, 'statsctl'), i.service);
    record({condition:`incident:${i.service}`, ...result}, phase.reserve);
    recordIncident(box, i.service, result.state);
  }
  snapshots.push({exhausted, evidence:rows('evidence.jsonl'), exhaustion:rows('exhaustion.jsonl'), alerts:rows('alerts.jsonl')});
}
console.log(JSON.stringify(snapshots));
"""

type RunnerInput = {verified: Bool?, disconnected: List[Str]?, pending: Int?, active: Int?, capacity: Int?, reason: cycle.RunnerReason?}
type CheckInput = {condition: Str, ok: Bool, has_result: Bool, result: Any?, runner: RunnerInput?}
type IncidentInput = {service: Str, envelope: Any?}
type Phase = {low: Bool, reserve: Int, checks: List[CheckInput], incidents: List[IncidentInput]}

proc rows(dir: Path, name: Str) -> Result[List[Map[Any]], Error] {
  let file = dir / name
  return [] unless file.exists()
  let result: List[Map[Any]] = collect {
    for line in file.read_lines()? {
      let row = json.decode(line)?.require(Map[Any])?
      assert row.get("at")?.require(Str)? == "2024-01-01T00:00:00.123Z"
      yield row.remove("at")
    }
  }
  Ok(result)
}

proc check(condition: Str, ok: Bool) -> cycle.CapturedCheck {
  cycle.CapturedCheck(condition:, result: cycle.CheckResult(ok:, wire: {ok}))
}

test ordinary_rounds_match_node [fs, process, env, time, net, error] { |ctx|
  let _ = module.load(p"deploy/observer/evidence.xsh")?
  let _ = module.load(p"deploy/observer/incident.xsh")?
  let root = test.temp_dir(ctx, name: "cycle-parity")?
  let node_dir = root / "node"
  let actual_dir = root / "actual"
  node_dir.mkdir()
  actual_dir.mkdir()
  let input = root / "fixture.json"
  input.write(FIXTURE)
  let node = process.which("node")?
  let reference = process.capture(process.command_argv(node, [node, p"--input-type=module", p"-e", fp"{NODE}", node_dir, input], env: {PATH: e"PATH"}, env_clear: true, timeout: 15s))?
  assert reference.status.ok
  let expected = json.decode(reference.stdout as Str)?.require(List[Any])?
  let phases = json.decode(FIXTURE)?.require(List[Phase])?
  var state = cycle.State(false)
  var snapshots: List[Any] = []
  for phase in phases {
    var checks: List[cycle.CapturedCheck] = []
    for item in phase.checks {
      var wire: Map[Any] = {ok: item.ok}
      if item.has_result { wire["result"] = item.result }
      var captured = cycle.CheckResult(ok: item.ok, wire:)
      if let runner = item.runner {
        if let reason = runner.reason {
          captured = cycle.runner_failure(reason)
        } else {
          guard let verified = runner.verified else { fail "missing runner verified" }
          guard let disconnected = runner.disconnected else { fail "missing runner disconnected" }
          guard let pending = runner.pending else { fail "missing runner pending" }
          guard let active = runner.active else { fail "missing runner active" }
          guard let capacity = runner.capacity else { fail "missing runner capacity" }
          captured = cycle.runner_status(item.ok, cycle.RunnerSnapshot(verified:, disconnected:, pending:, active:, capacity:))
        }
      }
      checks += [cycle.CapturedCheck(item.condition, captured)]
    }
    let incidents: List[cycle.Incident] = [cycle.Incident(item.service, incident.interpret(item.envelope)?) for item in phase.incidents]
    state = cycle.run_round(actual_dir, state, phase.low, checks, incidents, AT, reserve_bytes: phase.reserve)?
    snapshots += [{exhausted: state.exhausted, evidence: rows(actual_dir, "evidence.jsonl")?, exhaustion: rows(actual_dir, "exhaustion.jsonl")?, alerts: rows(actual_dir, "alerts.jsonl")?}]
  }
  assert json.encode(snapshots)? == json.encode(expected)?
  assert rows(actual_dir, "exhaustion.jsonl")?.len() == 2
  assert !("synthetic-secret" in json.encode(snapshots)?)
}

test rotation_and_checkpoint_are_real [fs, process, time, net, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "cycle-rotation")?
  var state = cycle.State(false)
  for i in range(3) {
    state = cycle.run_round(dir, state, false, [check(f"test{i}", false)], [], AT, rotate_bytes: 1, rotated_limit: 3, reserve_bytes: 0)?
  }
  assert !state.exhausted
  let lines = (dir / "evidence.jsonl").read_lines()?
  assert lines.len() == 2
  let head = json.decode(lines[0])?.require(Map[Any])?
  let checkpoint = head.get("checkpoint")?.require(Map[Any])?
  let archived = dir / checkpoint.get("rotatedTo")?.require(Str)?
  assert checkpoint.get("bytes")?.require(Int)? == fs.stat(archived)?.size
  assert checkpoint.get("sha256")?.require(Str)? == hash.sha256(archived)?.hex()
  assert rows(dir, "alerts.jsonl")?.len() == 3
  assert (fs.children(dir)? |> where .name.starts_with("evidence-") |> count()) == 2
}

test failure_ordering_and_propagation [fs, process, time, net, error] { |ctx|
  let root = test.temp_dir(ctx, name: "cycle-failures")?
  let evidence_failure = root / "evidence-failure"
  evidence_failure.mkdir()
  (evidence_failure / "evidence.jsonl").mkdir()
  assert cycle.run_round(evidence_failure, cycle.State(false), false, [check("health", false)], [], AT, reserve_bytes: 0) is Err(_)
  assert !(evidence_failure / "alerts.jsonl").exists()?
  assert !(evidence_failure / "exhaustion.jsonl").exists()?

  let exhaustion_failure = root / "exhaustion-failure"
  exhaustion_failure.mkdir()
  (exhaustion_failure / "exhaustion.jsonl").mkdir()
  assert cycle.run_round(exhaustion_failure, cycle.State(false), false, [check("health", false)], [], AT, reserve_bytes: 9007199254740991) is Err(_)
  assert !(exhaustion_failure / "alerts.jsonl").exists()?
  assert !(exhaustion_failure / "evidence.jsonl").exists()?

  # A full valid outbox allows the initial no-op space transition but rejects
  # the check transition. Its evidence must already be durable at that point.
  let outbox_failure = root / "outbox-failure"
  outbox_failure.mkdir()
  let alert = "{\"condition\":\"unused\",\"transition\":\"open\",\"delivery\":\"unconfigured\"}\n"
  (outbox_failure / "alerts.jsonl").write(alert.repeat(10000)?)
  assert cycle.run_round(outbox_failure, cycle.State(false), false, [check("health", false)], [], AT, reserve_bytes: 0) is Err(_)
  assert rows(outbox_failure, "evidence.jsonl")?.len() == 1
  assert (outbox_failure / "alerts.jsonl").read_text()? == alert.repeat(10000)?
  assert "health" not in outbox.reconstruct(outbox_failure)?.open

  # At the next outbox limit the first incident resolution succeeds, then the
  # second fails; later resolutions must not run.
  let incident_failure = root / "incident-failure"
  incident_failure.mkdir()
  let start = """{"condition":"incident:stuff","transition":"open","delivery":"unconfigured"}\n{"condition":"silent:stuff","transition":"open","delivery":"unconfigured"}\n"""
  (incident_failure / "alerts.jsonl").write(start + alert.repeat(9997)?)
  let observed = incident.interpret(json.decode(r"""{"payload":{"incident":{"state":"cancelling"}}}""")?.require()?)?
  assert cycle.run_round(incident_failure, cycle.State(false), false, [], [cycle.Incident("stuff", observed)], AT, reserve_bytes: 0) is Err(_)
  assert rows(incident_failure, "evidence.jsonl")?.len() == 1
  let snapshot = outbox.reconstruct(incident_failure)?
  assert "incident:stuff" not in snapshot.open
  assert "silent:stuff" in snapshot.open
  assert "cancelling:stuff" not in snapshot.open
  assert (incident_failure / "alerts.jsonl").read_lines()?.len() == 10000
}

test result_bounds_precede_writes [fs, process, time, net, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "cycle-bounds")?
  let checks = [check("health", false) for _ in range(257)]
  assert cycle.run_round(dir, cycle.State(false), true, checks, [], AT, reserve_bytes: 0) is Err(_)
  assert (fs.children(dir)? |> count()) == 0
}
