use cycle
use incident
use outbox_state as outbox

const AT = 1704067200123
const DATE = "2024-01-01T00:00:00.123Z"
const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
const NODE = r"""
import {createServer} from 'node:http';
import {readFileSync, writeFileSync, existsSync} from 'node:fs';
import {resolve} from 'node:path';
import {Outbox, appendRotating, incidentCheck, recordIncident} from './deploy/observer/observer.mjs';
const dir = process.argv[1];
writeFileSync(resolve(dir, 'statsctl.mjs'), `import {readFileSync} from 'node:fs';
export async function main(args, {io}) { io.stdout(readFileSync(new URL('./current.json', import.meta.url), 'utf8')); return 0; }`);
const attempts = [], writes = new Set();
let writeCount = 0;
const server = createServer((req, res) => {
  const id = req.headers['idempotency-key'];
  attempts.push(id);
  req.resume();
  req.on('end', () => {
    if (req.method !== 'POST' || req.url !== '/' || !id) { res.writeHead(400).end(); return; }
    if (!writes.has(id)) { writes.add(id); writeCount++; }
    if (attempts.length === 2) { res.writeHead(503).end(); return; }
    res.writeHead(204).end();
  });
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
function rows(name) {
  const p = resolve(dir, name);
  return existsSync(p) ? readFileSync(p, 'utf8').trim().split('\n').filter(Boolean).map(line => { const {at, ...rest} = JSON.parse(line); return rest; }) : [];
}
function snapshot() {
  const fresh = new Outbox(dir);
  return {open:[...fresh.open], pending:fresh.pending.map(({id,condition,transition}) => ({id,condition,transition})), evidence:rows('evidence.jsonl'), receipts:rows('runner-delivered.jsonl')};
}
async function round(ok, state) {
  const box = new Outbox(dir);
  appendRotating(resolve(dir, 'evidence.jsonl'), {at:new Date().toISOString(), condition:'health', ok}, {reserveBytes:0});
  box.transition('health', !ok);
  writeFileSync(resolve(dir, 'current.json'), JSON.stringify({payload:{incident:{state}}}));
  const result = await incidentCheck(resolve(dir, 'statsctl'), 'stuff');
  appendRotating(resolve(dir, 'evidence.jsonl'), {at:new Date().toISOString(), condition:'incident:stuff', ...result}, {reserveBytes:0});
  recordIncident(box, 'stuff', state);
}
try {
  await round(false, 'incident');
  const snapshots = [snapshot()];
  const first = await new Outbox(dir, origin).flush();
  snapshots.push(snapshot());
  await round(true, 'ok');
  snapshots.push(snapshot());
  const second = await new Outbox(dir, origin).flush();
  snapshots.push(snapshot());
  const third = await new Outbox(dir, origin).flush();
  snapshots.push(snapshot());
  console.log(JSON.stringify({first,second,third,snapshots,attempts,writes:[...writes],writeCount}));
} finally {
  await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
}
"""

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
  let node_dir = root / "node"
  let actual_dir = root / "actual"
  node_dir.mkdir()
  actual_dir.mkdir()
  for dir in [node_dir, actual_dir] {
    outbox.transition(dir, "smolrunners", true, true, DATE, A)
    outbox.transition(dir, "smolrunners-worker", true, true, DATE, B)
  }
  let node = process.which("node")?
  let reference = process.capture(process.command_argv(node, [node, p"--input-type=module", p"-e", fp"{NODE}", node_dir], env: {PATH: e"PATH"}, env_clear: true, timeout: 15s))?
  assert reference.status.ok, reference.stderr as Str
  let expected = json.decode(reference.stdout as Str)?.require(Reference)?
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
