use outbox_state as outbox

const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
const DATE = "2024-01-01T00:00:00.123Z"
# Expected flush result and receipt were recorded once from observer.mjs
# Outbox under Node 26.13.1 before the Node implementation was deleted.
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

test receipt_restart_and_recorded_parity [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "delivery")?
  let local = root / "local"
  local.mkdir()
  outbox.transition(local, "smolrunners", true, true, DATE, A)
  outbox.transition(local, "smolrunners-worker", true, true, DATE, B)
  let fixture = json.read(p"deploy/observer/tests/fixtures/outbox_delivery.json")?.require(Map[Any])?
  let reference = ResultSnapshot(ok: fixture.get("ok")?.require(Bool)?, open: fixture.get("open")?.require(List[Str])?, pending: fixture.get("pending")?.require(List[Pending])?)
  let receipt = fixture.get("receipt")?.require(Receipt)?
  let ok = outbox.flush(local, [.Success, .Failure], receipt.at)?
  let snapshot = outbox.reconstruct(local)?
  assert ok == reference.ok and snapshot.open == reference.open
  assert json.encode(snapshot.pending)? == json.encode(reference.pending)?
  assert json.decode((local / "runner-delivered.jsonl").read_text()?)? == json.decode(json.encode(receipt)?)?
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
  let attempt = process.capture(process.command_argv(command[0], command, env: {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch, XSH_MODULE_PATH: "deploy/observer"}, env_clear: true, timeout: 10s))?
  assert attempt.status.ok, attempt.stderr as Str
  assert receipts.read_text()? == "" and outbox.reconstruct(root)?.pending[0].id == A
  receipts.remove()
  let row = json.encode({id: B, at: DATE})? + "\n"
  receipts.write(row.repeat(10000)?)
  assert outbox.flush(root, [.Success], DATE)?
  let lines = receipts.read_text()?.split("\n")
  assert lines.len() == 10002 and lines[10000].starts_with("{\"at\":"), lines[10000]
  assert outbox.reconstruct(root)?.pending.is_empty()
}
