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
const ids = ['aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb','cccccccc-cccc-cccc-cccc-cccccccccccc'];
const seen = new Map();
const stable = id => { if (!seen.has(id)) seen.set(id, ids[seen.size]); return seen.get(id); };
for (const [name,failed] of events) {
  const box = new Outbox(dir, enabled);
  box.transition(name,failed);
  const fresh = new Outbox(dir, enabled);
  const rows = readFileSync(dir + '/alerts.jsonl','utf8').trim().split('\n').map(JSON.parse).map(x => x.id ? {...x,id:stable(x.id)} : x);
  out.push({open:[...fresh.open], pending:fresh.pending.map(x=>({id:stable(x.id),at:x.at,condition:x.condition,transition:x.transition})), rows});
}
console.log(JSON.stringify(out));
"""

type Event = {condition: Str, failed: Bool}
const CHILD = r"""
use outbox_state as outbox
cli main(dir: Path, condition: Str) {
  outbox.transition(dir, condition, true, true, "2024-01-01T00:00:00.123Z", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")?
}
"""

proc replay(ctx: TestContext, enabled: Bool) {
  let root = test.temp_dir(ctx, name: if enabled { "outbox-pending" } else { "outbox-local" })?
  let node_dir = root / "node"
  let xsh_dir = root / "xsh"
  node_dir.mkdir()
  xsh_dir.mkdir()
  let flag = if enabled { "true" } else { "false" }
  let node = process.which("node")?
  let xsh = process.which("xsh")?
  let scratch = path.absolute(p".work/tmp")?.display()
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch}
  let reference = process.capture(process.command_argv(node, [node, p"--input-type=module", p"-e", fp"{NODE}", node_dir, fp"{flag}"], env: clean_env, env_clear: true, timeout: 10s))?
  assert reference.status.ok, reference.stderr as Str
  let expected = json.decode(reference.stdout as Str)?.require(List[Any])?
  let events: List[Event] = [
    {condition: "health", failed: true}, {condition: "health", failed: true},
    {condition: "smolrunners", failed: true}, {condition: "smolrunners", failed: true},
    {condition: "smolrunners-worker", failed: true}, {condition: "health", failed: false},
    {condition: "smolrunners", failed: false}, {condition: "smolrunners", failed: false},
    {condition: "health", failed: true},
  ]
  let ids = [ID, ID, ID, ID, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", ID, "cccccccc-cccc-cccc-cccc-cccccccccccc", ID, ID]
  var actual: List[Any] = []
  for i in range(events.len()) {
    let event = events[i]
    outbox.transition(xsh_dir, event.condition, event.failed, enabled, DATE, ids[i])
    let readback = process.capture(process.command_argv(xsh, [xsh, p"deploy/observer/outbox.xsh", p"--", xsh_dir], env: clean_env, env_clear: true, timeout: 5s))?
    assert readback.status.ok
    let snapshot = json.decode(readback.stdout as Str)?.require(Snapshot)?
    let lines = (xsh_dir / "alerts.jsonl").read_text()?.split("\n")
    let rows: List[Any] = collect { for line in lines { yield json.decode(line)? unless line.is_empty() } }
    actual += [{open: snapshot.open, pending: snapshot.pending, rows}]
  }
  assert json.encode(actual)? == json.encode(expected)?
}

test transitions_match_node_and_restart [fs, process, env, net, time, error] { |ctx|
  replay(ctx, false)
  replay(ctx, true)
}

test transition_preserves_invalid_and_bounded_journals [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-transition-invalid")?
  let file = root / "alerts.jsonl"
  let missing = root / "missing"
  assert outbox.transition(missing, "health", true, false, DATE, null) is Err(_)
  assert !missing.exists()?
  let linked = root / "linked"
  linked.symlink(to: root)
  assert outbox.transition(linked, "health", true, false, DATE, null) is Err(_)
  assert !file.exists()?
  file.write("broken")
  assert outbox.transition(root, "health", true, false, DATE, null) is Err(_)
  assert file.read_text()? == "broken"
  file.write("")
  assert outbox.transition(root, "smolrunners", true, true, DATE, null) is Err(_)
  assert file.read_text()? == ""
  assert outbox.transition(root, "smolrunners", true, true, DATE, "invalid") is Err(_)
  assert file.read_text()? == ""
  assert outbox.transition(root, "health", true, false, "bad", null) is Err(_)
  assert file.read_text()? == ""
  let row = """{"condition":"health","transition":"open","delivery":"unconfigured"}\n"""
  file.write(row.repeat(10000)?)
  assert outbox.transition(root, "other", true, false, DATE, null) is Err(_)
  assert file.read_text()? == row.repeat(10000)?
}

test delivered_alerts_stay_cleared_after_new_transition [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-delivered")?
  outbox.transition(root, "smolrunners", true, true, DATE, ID)
  (root / "runner-delivered.jsonl").write(json.encode({id: ID, at: DATE})? + "\n")
  outbox.transition(root, "smolrunners", false, true, DATE, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")
  let snapshot = outbox.reconstruct(root)?
  assert snapshot.open.is_empty()
  assert snapshot.pending.len() == 1
  assert snapshot.pending[0].id == "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
}

test reused_pending_or_delivered_ids_never_append [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-duplicate-id")?
  let alerts = root / "alerts.jsonl"
  let receipts = root / "runner-delivered.jsonl"
  let receipt_only = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  outbox.transition(root, "smolrunners", true, true, DATE, ID)
  let original = alerts.read_text()?
  let original_state = outbox.reconstruct(root)?
  outbox.transition(root, "smolrunners", true, true, "invalid", ID)
  assert outbox.transition(root, "smolrunners-worker", true, true, DATE, ID) is Err(_)
  assert alerts.read_text()? == original and outbox.reconstruct(root)? == original_state
  let delivered = json.encode({id: ID, at: DATE})? + "\n" + json.encode({id: receipt_only, at: DATE})? + "\n"
  receipts.write(delivered)
  let delivered_state = outbox.reconstruct(root)?
  assert outbox.transition(root, "smolrunners-worker", true, true, DATE, ID) is Err(_)
  assert outbox.transition(root, "smolrunners-worker", true, true, DATE, receipt_only) is Err(_)
  assert alerts.read_text()? == original and receipts.read_text()? == delivered
  assert outbox.reconstruct(root)? == delivered_state
}

test simultaneous_reuse_appends_only_once [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-concurrent-id")?
  let script = root / "child.xsh"
  script.write(CHILD)
  let xsh = process.which("xsh")?
  let scratch = path.absolute(p".work/tmp")?.display()
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch}
  let first = process.spawn_duplex(process.command_argv(xsh, [xsh, script, p"--", root, p"smolrunners"], env: clean_env, env_clear: true), lifetime: 10s)?
  let second = process.spawn_duplex(process.command_argv(xsh, [xsh, script, p"--", root, p"smolrunners-worker"], env: clean_env, env_clear: true), lifetime: 10s)?
  let a = wait first?
  let b = wait second?
  assert a.ok != b.ok
  let result = outbox.reconstruct(root)?
  assert result.open.len() == 1 and result.pending.len() == 1
  assert result.pending[0].id == ID
}

test append_refuses_journal_links_and_preserves_targets [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-append-links")?
  let file = root / "alerts.jsonl"
  let target = root / "target"
  for present in [false, true] {
    if present { target.write("untouched") }
    file.symlink(to: target)
    assert outbox.transition(root, "health", true, false, DATE, null) is Err(_)
    assert file.readlink()? == target
    if present { assert target.read_text()? == "untouched"; target.remove() } else { assert !target.exists()? }
    file.remove()
  }
}

test append_keeps_prior_bytes_and_creation_mode [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-append-mode")?
  let file = root / "alerts.jsonl"
  outbox.transition(root, "health", true, false, DATE, null)
  assert file.metadata()?.mode.bit_and(0o777) == 0o600
  let initial = """{ "condition":"health", "transition":"open", "delivery":"unconfigured", "extra":"preserve" }\n"""
  file.write(initial, mode: 0o640)
  outbox.transition(root, "health", false, false, DATE, null)
  assert file.read_text()?.starts_with(initial)
  assert file.metadata()?.mode.bit_and(0o777) == 0o640
  assert outbox.reconstruct(root)?.open.is_empty()
}
