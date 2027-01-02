use outbox_state as outbox

const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
const DATE = "2024-01-01T00:00:00.123Z"
const NODE = r"""
import { Outbox } from './deploy/observer/observer.mjs';
const dir = process.argv[1];
const results = [true, false];
const original = globalThis.fetch;
let unexpected = false;
globalThis.fetch = async url => {
  if (url !== 'http://127.0.0.1:1') { unexpected = true; throw new Error('unexpected fixture destination'); }
  return {ok:results.shift(), body:null};
};
try {
const box = new Outbox(dir, 'http://127.0.0.1:1');
const ok = await box.flush();
if (unexpected) throw new Error('unexpected fixture destination');
const fresh = new Outbox(dir);
console.log(JSON.stringify({ok,open:[...fresh.open],pending:fresh.pending.map(({id,at,condition,transition})=>({id,at,condition,transition}))}));
} finally { globalThis.fetch = original; }
"""
type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type ResultSnapshot = {ok: Bool, open: List[Str], pending: List[Pending]}
type Receipt = {id: Str, at: Str}
const FAILED_APPEND = r"""
use outbox_state as outbox
cli main(dir: Path) {
  let result = outbox.flush(dir, [.Success], "2024-01-01T00:00:00.123Z")
  if let Err(problem) = result { assert problem.errno == 13 } else { fail "append succeeded" }
}
"""

test receipt_restart_and_node_parity [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "delivery")?
  let node_dir = root / "node"
  let local = root / "local"
  node_dir.mkdir()
  local.mkdir()
  for dir in [node_dir, local] {
    outbox.transition(dir, "smolrunners", true, true, DATE, A)
    outbox.transition(dir, "smolrunners-worker", true, true, DATE, B)
  }
  let node = process.which("node")?
  let expected = process.capture(process.command_argv(node, [node, p"--input-type=module", p"-e", fp"{NODE}", node_dir], env: {PATH: e"PATH"}, env_clear: true, timeout: 10s))?
  assert expected.status.ok
  let reference = json.decode(expected.stdout as Str)?.require(ResultSnapshot)?
  let receipt = json.decode((node_dir / "runner-delivered.jsonl").read_text()?)?.require_exact(Receipt)?
  let ok = outbox.flush(local, [.Success, .Failure], receipt.at)?
  let snapshot = outbox.reconstruct(local)?
  assert ok == reference.ok and snapshot.open == reference.open
  assert json.encode(snapshot.pending)? == json.encode(reference.pending)?
  assert json.decode((local / "runner-delivered.jsonl").read_text()?)? == json.decode((node_dir / "runner-delivered.jsonl").read_text()?)?
  assert outbox.flush(local, [.Success], DATE)?
  assert outbox.reconstruct(local)?.pending.is_empty()
  let prior = (local / "runner-delivered.jsonl").read_text()?
  assert outbox.flush(local, [], DATE)?
  assert (local / "runner-delivered.jsonl").read_text()? == prior
}

test failed_receipt_preserves_pending [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "delivery-failure")?
  outbox.transition(root, "smolrunners", true, true, DATE, A)
  let target = root / "target"
  target.write("")
  (root / "runner-delivered.jsonl").symlink(to: target)
  assert outbox.flush(root, [.Success], DATE) is Err(_)
  assert target.read_text()? == ""
  (root / "runner-delivered.jsonl").remove()
  assert outbox.reconstruct(root)?.pending[0].id == A
  assert !outbox.flush(root, [.Failure], DATE)?
  assert outbox.reconstruct(root)?.pending[0].id == A
  assert outbox.flush(root, [], DATE) is Err(_)
  assert outbox.flush(root, [.Success], "bad") is Err(_)
  assert outbox.reconstruct(root)?.pending[0].id == A
  let receipts = root / "runner-delivered.jsonl"
  receipts.write("", mode: 0o400)
  let script = root / "failed-append.xsh"
  script.write(FAILED_APPEND)
  let xsh = process.which("xsh")?
  let command = if applet.current_euid() == 0 and system.uname()?.sysname == "Linux" {
    let setpriv = process.which("setpriv")?
    [setpriv, p"--bounding-set=-dac_override,-dac_read_search", xsh, script, p"--", root]
  } else {
    [xsh, script, p"--", root]
  }
  let scratch = path.absolute(p".work/tmp")?.display()
  let attempt = process.capture(process.command_argv(command[0], command, env: {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch}, env_clear: true, timeout: 10s))?
  assert attempt.status.ok, attempt.stderr as Str
  assert receipts.read_text()? == "" and outbox.reconstruct(root)?.pending[0].id == A
  receipts.remove()
  let row = json.encode({id: B, at: DATE})? + "\n"
  receipts.write(row.repeat(10000)?)
  assert outbox.flush(root, [.Success], DATE) is Err(_)
  assert receipts.read_text()? == row.repeat(10000)?
  assert outbox.reconstruct(root)?.pending[0].id == A
}
