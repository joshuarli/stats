use outbox_state as outbox

type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type Snapshot = {open: List[Str], pending: List[Pending]}

const DATE = "2024-01-01T00:00:00.123Z"
const ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
# Expected transitions were recorded once from observer.mjs Outbox under Node
# 26.13.1 at revision c7a90118. No Node runs here.

type Event = {condition: Str, failed: Bool}
const CHILD = r"""
use outbox_state as outbox
cli main(dir: Path, condition: Str) {
  outbox.transition(dir, condition, true, true, "2024-01-01T00:00:00.123Z", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")?
}
"""
const READ_CHILD = r"""
use outbox_state as outbox
cli main(dir: Path) {
  print (json.encode(outbox.reconstruct(dir)?)?)
}
"""

proc replay(ctx: TestContext, enabled: Bool, expected: List[Any]) {
  let root = test.temp_dir(ctx, name: if enabled { "outbox-pending" } else { "outbox-local" })?
  let xsh_dir = root / "xsh"
  xsh_dir.mkdir()
  let xsh = process.which("xsh")?
  let scratch = path.absolute(p".work/tmp")?.display()
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch, XSH_MODULE_PATH: "deploy/observer"}
  let events: List[Event] = [
    {condition: "health", failed: true}, {condition: "health", failed: true},
    {condition: "smolrunners", failed: true}, {condition: "smolrunners", failed: true},
    {condition: "smolrunners-worker", failed: true}, {condition: "health", failed: false},
    {condition: "smolrunners", failed: false}, {condition: "smolrunners", failed: false},
    {condition: "health", failed: true},
  ]
  let ids = [ID, ID, ID, ID, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", ID, "cccccccc-cccc-cccc-cccc-cccccccccccc", ID, ID]
  var actual: List[Any] = []
  let reader = root / "readback.xsh"
  reader.write(READ_CHILD)
  for i in range(events.len()) {
    let event = events[i]
    outbox.transition(xsh_dir, event.condition, event.failed, enabled, DATE, ids[i])
    let readback = process.capture(process.command_argv(xsh, [xsh, reader, p"--", xsh_dir], env: clean_env, env_clear: true, timeout: 5s))?
    assert readback.status.ok
    let snapshot = json.decode(readback.stdout as Str)?.require(Snapshot)?
    let lines = (xsh_dir / "alerts.jsonl").read_text()?.split("\n")
    let rows: List[Any] = collect { for line in lines { yield json.decode(line)? unless line.is_empty() } }
    actual += [{open: snapshot.open, pending: snapshot.pending, rows}]
  }
  assert json.encode(actual)? == json.encode(expected)?
}

test transitions_match_reference_and_restart [fs, process, env, net, time, error] { |ctx|
  let fixture = json.read(p"deploy/observer/tests/fixtures/outbox_transition.json")?.require(Map[Any])?
  replay(ctx, false, fixture.get("local")?.require(List[Any])?)
  replay(ctx, true, fixture.get("enabled")?.require(List[Any])?)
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
  outbox.transition(root, "other", true, false, DATE, null)?
  let lines = file.read_text()?.split("\n")
  assert lines.len() == 10002 and lines[10000].starts_with("{\"at\":"), lines[10000]
  let snapshot = outbox.reconstruct(root)?
  assert "health" in snapshot.open and "other" in snapshot.open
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
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch, XSH_MODULE_PATH: "deploy/observer"}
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

test complete_records_one_receipt_for_the_first_pending_alert [fs, process, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-complete")?
  let B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
  outbox.transition(root, "smolrunners", true, true, DATE, ID)
  outbox.transition(root, "smolrunners-worker", true, true, DATE, B)
  let receipts = root / "runner-delivered.jsonl"
  assert !outbox.complete(root, false, DATE)?
  assert !receipts.exists()? and outbox.reconstruct(root)?.pending.len() == 2
  assert outbox.complete(root, true, DATE)?
  assert outbox.reconstruct(root)?.pending.len() == 1
  assert outbox.reconstruct(root)?.pending[0].id == B
  assert receipts.read_text()? == json.encode({id: ID, at: DATE})? + "\n"
  assert outbox.complete(root, true, "bad") is Err(_)
  assert outbox.reconstruct(root)?.pending.len() == 1
  assert receipts.read_text()? == json.encode({id: ID, at: DATE})? + "\n"
  assert outbox.complete(root, true, DATE)?
  assert outbox.reconstruct(root)?.pending.is_empty()
  assert outbox.complete(root, true, DATE)?
  assert receipts.read_lines()?.len() == 2
  let target = root / "target"
  target.write("")
  outbox.transition(root, "smolrunners-worker", false, false, DATE, null)?
  let third = "cccccccc-cccc-cccc-cccc-cccccccccccc"
  outbox.transition(root, "smolrunners-worker", true, true, DATE, third)?
  receipts.remove()
  let before_failure = outbox.reconstruct(root)?.pending.len()
  receipts.symlink(to: target)
  assert outbox.complete(root, true, DATE) is Err(_)
  assert target.read_text()? == ""
  receipts.remove()
  assert outbox.reconstruct(root)?.pending.len() == before_failure
}

const LOCK_READ_CHILD = r"""
use outbox_state as outbox
cli main(dir: Path, marker: Path) {
  marker.write("ready")
  print (json.encode(outbox.reconstruct(dir)?)?)
}
"""

test reconstruct_waits_for_writer_lock_on_partial_journal [fs, process, env, net, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "outbox-lock")?
  let alerts = root / "alerts.jsonl"
  let first = json.encode({condition: "health", transition: "open", delivery: "unconfigured"})? + "\n"
  let second = json.encode({condition: "health", transition: "resolve", delivery: "unconfigured"})? + "\n"
  let half = second[0..second.count_chars() / 2]
  alerts.write(first + half)
  let reader = root / "reader.xsh"
  reader.write(LOCK_READ_CHILD)
  let marker = root / "ready"
  let xsh = process.which("xsh")?
  let scratch = path.absolute(p".work/tmp")?.display()
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch, XSH_MODULE_PATH: "deploy/observer"}
  let lock = fs.lock(root)?
  let child = process.spawn_duplex(process.command_argv(xsh, [xsh, reader, p"--", root, marker], env: clean_env, env_clear: true), lifetime: 10s)?
  defer { let _ = child.cancel(signal: "KILL", kill_after: 1s) }
  let started = time.now()
  while !marker.exists()? and time.now() - started < 5000 { time.sleep(25ms) }
  assert marker.exists()?
  time.sleep(300ms)
  alerts.write(first + second)
  fs.unlock(lock)?
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  let snapshot = json.decode(output as Str)?.require(Map[Any])?
  assert snapshot.get("open")?.require(List[Str])?.is_empty()
  assert snapshot.get("pending")?.require(List[Any])?.is_empty()
}
