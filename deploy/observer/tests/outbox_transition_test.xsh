use outbox_state as outbox

type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type Snapshot = {open: List[Str], pending: List[Pending]}

const DATE = "2024-01-01T00:00:00.123Z"
const ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const NODE = r"""
import {readFileSync} from 'node:fs';
const dir = process.argv[1], enabled = process.argv[2] === 'true';
process.argv[1] = './deploy/observer/runner-health.xsh';
const {Outbox} = await import('./deploy/observer/observer.mjs');
const RealDate = Date;
globalThis.Date = class extends RealDate { constructor(...args) { super(...(args.length ? args : ['2024-01-01T00:00:00.123Z'])); } };
const events = [['health',true],['health',true],['smolrunners',true],['smolrunners',true],['smolrunners-worker',true],['health',false],['smolrunners',false],['smolrunners',false],['health',true]];
const out = [];
for (const [name,failed] of events) {
  const box = new Outbox(dir, enabled);
  box.transition(name,failed);
  const fresh = new Outbox(dir, enabled);
  const rows = readFileSync(dir + '/alerts.jsonl','utf8').trim().split('\n').map(JSON.parse).map(x => x.id ? {...x,id:'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'} : x);
  out.push({open:[...fresh.open], pending:fresh.pending.map(x=>({id:'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',at:x.at,condition:x.condition,transition:x.transition})), rows});
}
console.log(JSON.stringify(out));
"""

type Event = {condition: Str, failed: Bool}

proc replay(ctx: TestContext, enabled: Bool) {
  let root = test.temp_dir(ctx, name: if enabled { "outbox-pending" } else { "outbox-local" })?
  let node_dir = root / "node"
  let xsh_dir = root / "xsh"
  node_dir.mkdir()?
  xsh_dir.mkdir()?
  let flag = if enabled { "true" } else { "false" }
  let reference = run.capture --text --timeout=10s node --input-type=module -e $NODE $node_dir $flag
  assert reference.status.ok, reference.stderr
  let expected = json.decode(reference.stdout)?.require(List[Any])?
  let events: List[Event] = [
    {condition: "health", failed: true}, {condition: "health", failed: true},
    {condition: "smolrunners", failed: true}, {condition: "smolrunners", failed: true},
    {condition: "smolrunners-worker", failed: true}, {condition: "health", failed: false},
    {condition: "smolrunners", failed: false}, {condition: "smolrunners", failed: false},
    {condition: "health", failed: true},
  ]
  var actual: List[Any] = []
  for event in events {
    outbox.transition(xsh_dir, event.condition, event.failed, enabled, DATE, ID)?
    let readback = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $xsh_dir
    assert readback.status.ok
    let snapshot = json.decode(readback.stdout)?.require(Snapshot)?
    let lines = (xsh_dir / "alerts.jsonl").read_text()?.split("\n")
    let rows: List[Any] = collect { for line in lines { if !line.is_empty() { yield json.decode(line)? } } }
    actual += [{open: snapshot.open, pending: snapshot.pending, rows}]
  }
  assert json.encode(actual)? == json.encode(expected)?
}

test transitions_match_node_and_restart [fs, process, net, time, error] { |ctx|
  replay(ctx, false)?
  replay(ctx, true)?
}

test transition_preserves_invalid_and_bounded_journals [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-transition-invalid")?
  let file = root / "alerts.jsonl"
  let missing = root / "missing"
  assert outbox.transition(missing, "health", true, false, DATE, null) is Err(_)
  assert !missing.exists()?
  file.write("broken")?
  assert outbox.transition(root, "health", true, false, DATE, null) is Err(_)
  assert file.read_text()? == "broken"
  file.write("")?
  assert outbox.transition(root, "smolrunners", true, true, DATE, null) is Err(_)
  assert file.read_text()? == ""
  assert outbox.transition(root, "smolrunners", true, true, DATE, "invalid") is Err(_)
  assert file.read_text()? == ""
  assert outbox.transition(root, "health", true, false, "bad", null) is Err(_)
  assert file.read_text()? == ""
  let row = """{"condition":"health","transition":"open","delivery":"unconfigured"}\n"""
  file.write(row.repeat(10000)?)?
  assert outbox.transition(root, "other", true, false, DATE, null) is Err(_)
  assert file.read_text()? == row.repeat(10000)?
}

test delivered_alerts_stay_cleared_after_new_transition [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-delivered")?
  outbox.transition(root, "smolrunners", true, true, DATE, ID)?
  (root / "runner-delivered.jsonl").write(json.encode({id: ID, at: DATE})? + "\n")?
  outbox.transition(root, "smolrunners", false, true, DATE, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")?
  let snapshot = outbox.reconstruct(root)?
  assert snapshot.open.is_empty()
  assert snapshot.pending.len() == 1
  assert snapshot.pending[0].id == "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
}
