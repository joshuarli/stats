use cycle
use incident
use outbox_state as outbox
use scan

const AT = 1704067200000
# This driver copies the incumbent's private loop ordering and uses its actual
# exported durable writer, Outbox and incident reader. It never starts main.
const NODE = r"""
import {readFileSync, writeFileSync, existsSync} from 'node:fs';
import {resolve} from 'node:path';
const dir = process.argv[1];
const {Outbox, appendRotating, incidentCheck, recordIncident} = await import('./deploy/observer/observer.mjs');
writeFileSync(resolve(dir, 'statsctl.mjs'), `import {readFileSync} from 'node:fs';
export async function main(args, {io}) { io.stdout(readFileSync(new URL('./current.json', import.meta.url), 'utf8')); return 0; }`);
function rows(name) {
  const p = resolve(dir, name);
  return existsSync(p) ? readFileSync(p, 'utf8').trim().split('\n').filter(Boolean).map(line => {const {at,...rest} = JSON.parse(line); return rest;}) : [];
}
function snapshot(box, name) { return {name, open:[...box.open], evidence:rows('evidence.jsonl'), alerts:rows('alerts.jsonl')}; }
const snapshots = [];
for (const phase of [0,1]) {
  const box = new Outbox(dir);
  box.transition('evidence-space', phase === 0);
  const checks = [
    ['hosts', {ok: phase === 0, result:{payload:{hosts:[]}}}],
    ['health', {ok: phase !== 0}],
    ['smolrunners', phase === 0 ? {ok:false,reason:'controller'} : {ok:true,verified:true,disconnected:[],pending:0,active:1,capacity:2}],
    ['web', {ok:phase !== 0}], ['db', {ok:true}],
  ];
  for (const [condition,result] of checks) {
    appendRotating(resolve(dir,'evidence.jsonl'), {at:new Date().toISOString(),condition,...result}, {reserveBytes:0});
    box.transition(condition,!result.ok);
    snapshots.push(snapshot(box,condition));
  }
  for (const [service,state] of [['stuff',phase === 0 ? 'incident' : 'ok'],['other',phase === 0 ? 'unknown' : 'silent']]) {
    writeFileSync(resolve(dir,'current.json'), JSON.stringify({payload:{incident:{state,secret:'synthetic-secret'}}}));
    const result = await incidentCheck(resolve(dir,'statsctl'),service);
    appendRotating(resolve(dir,'evidence.jsonl'), {at:new Date().toISOString(),condition:`incident:${service}`,...result}, {reserveBytes:0});
    recordIncident(box,service,result.state);
    snapshots.push(snapshot(box,`incident:${service}`));
  }
}
console.log(JSON.stringify(snapshots));
"""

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

test serial_replay_matches_incumbent_journals [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "scan-oracle")?
  let node_dir = root / "node"
  let actual_dir = root / "actual"
  node_dir.mkdir()
  actual_dir.mkdir()
  let node = process.which("node")?
  let reference = process.capture(process.command_argv(node, [node, p"--input-type=module", p"-e", fp"{NODE}", node_dir], env: {}, env_clear: true, timeout: 15s))?
  assert reference.status.ok, reference.stderr as Str
  let expected = json.decode(reference.stdout as Str)?.require(List[Snapshot])?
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
