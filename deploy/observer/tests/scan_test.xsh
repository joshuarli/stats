use cycle
use incident
use outbox_state as outbox
use scan

const AT = 1704067200000
const INTERRUPTED = r"""
use deploy.observer.cycle
use deploy.observer.scan
cli main(dir: Path) {
  var state = scan.begin(dir, cycle.State(false), false, null, null, null, false, 60000, 1704067200000, reserve_bytes: 0)?
  state = scan.complete_check(dir, state, cycle.CheckResult(false, {ok: false}), 1704067200001, reserve_bytes: 0)?
  state = scan.complete_check(dir, state, cycle.CheckResult(true, {ok: true}), 1704067200002, reserve_bytes: 0)?
  print "sleeping"
  io.flush_stdout()
  scan.wait_interval(state)
}
"""

proc observed(ok: Bool) -> cycle.CheckResult {
  cycle.CheckResult(ok:, wire: {ok})
}

proc begin(dir: Path, runner = false) -> Result[scan.Scan, Error] {
  scan.begin(dir, cycle.State(false), false, "web=http://127.0.0.1:1234/a", "db=127.0.0.1:4321", "stuff,other", runner, 20, AT, reserve_bytes: 0)
}

proc step(dir: Path, state: scan.Scan, ok: Bool, at: Int) -> Result[scan.Scan, Error] {
  scan.complete_check(dir, state, observed(ok), at, reserve_bytes: 0)
}

proc row_conditions(dir: Path, name: Str) -> Result[List[Str], Error] {
  let file = dir / name
  return [] unless file.exists()
  let values: List[Str] = collect {
    for line in file.read_lines()? {
      yield json.decode(line)?.require(Map[Any])?.get("condition")?.require(Str)?
    }
  }
  Ok(values)
}

test ordered_incremental_commit_and_interval [fs, net, process, time, error] { |ctx|
  let _ = module.load(p"deploy/observer/evidence.xsh")?
  let _ = module.load(p"deploy/observer/outbox_state.xsh")?
  let _ = module.load(p"deploy/observer/targets.xsh")?
  let dir = test.temp_dir(ctx, name: "scan-order")?
  var state = begin(dir, true)?
  assert scan.next(state)?.kind == .Hosts
  assert scan.wait_interval(state) is Err(_)
  let nil = incident.interpret(null)?
  assert scan.complete_incident(dir, state, nil, AT, reserve_bytes: 0) is Err(_)
  assert row_conditions(dir, "evidence.jsonl")?.is_empty()
  state = step(dir, state, true, AT + 100)?
  assert scan.next(state)?.kind == .Health
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts"]
  state = step(dir, state, false, AT + 500)?
  assert scan.next(state)?.kind == .Runner
  state = scan.complete_check(dir, state, cycle.runner_failure(.Controller), AT + 700, reserve_bytes: 0)?
  guard let web = scan.next(state) else { fail "missing web check" }
  assert web.kind == .Http and web.condition == "web" and web.url == "http://127.0.0.1:1234/a"
  state = step(dir, state, true, AT + 900)?
  guard let db = scan.next(state) else { fail "missing tcp check" }
  assert db.kind == .Tcp and db.host == "127.0.0.1" and db.port == 4321
  state = step(dir, state, false, AT + 1000)?
  assert scan.next(state)?.service == "stuff"
  assert scan.complete_check(dir, state, observed(true), AT, reserve_bytes: 0) is Err(_)
  let value = json.decode(r"""{"payload":{"incident":{"state":"incident","secret":"do-not-record"}}}""")?
  state = scan.complete_incident(dir, state, incident.interpret(value.require()?)?, AT + 1100, reserve_bytes: 0)?
  assert scan.next(state)?.service == "other"
  state = scan.complete_incident(dir, state, nil, AT + 1200, reserve_bytes: 0)?
  assert scan.next(state) == null
  assert scan.complete_check(dir, state, observed(true), AT, reserve_bytes: 0) is Err(_)
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts", "health", "smolrunners", "web", "db", "incident:stuff", "incident:other"]
  let lines = (dir / "evidence.jsonl").read_lines()?
  assert json.decode(lines[0])?.require(Map[Any])?.get("at")?.require(Str)? == "2024-01-01T00:00:00.100Z"
  assert json.decode(lines[6])?.require(Map[Any])?.get("at")?.require(Str)? == "2024-01-01T00:00:01.200Z"
  assert row_conditions(dir, "alerts.jsonl")? == ["health", "smolrunners", "db", "incident:stuff"]
  assert "do-not-record" not in (dir / "evidence.jsonl").read_text()?
  let before = time.monotonic()?
  scan.wait_interval(state)
  let elapsed = time.monotonic()? - before
  assert elapsed >= 15000000 and elapsed < 2000000000
}

test bounds_and_fail_closed_before_writes [fs, net, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "scan-bounds")?
  for interval in [0, -1, 2147483648] {
    assert scan.begin(dir, cycle.State(false), true, null, null, null, false, interval, AT, reserve_bytes: 0) is Err(_)
  }
  assert scan.begin(dir, cycle.State(false), true, null, null, null, false, 1, AT, rotated_limit: 0, reserve_bytes: 0) is Err(_)
  assert scan.begin(dir, cycle.State(false), true, null, null, null, false, 1, AT, rotated_limit: 9007199254740992, reserve_bytes: 0) is Err(_)
  assert scan.begin(dir, cycle.State(false), true, "web=http://127.0.0.1:1", "web=127.0.0.1:2", null, false, 1, AT, reserve_bytes: 0) is Err(_)
  assert scan.begin(dir, cycle.State(false), true, null, null, "stuff,stuff", false, 1, AT, reserve_bytes: 0) is Err(_)
  assert scan.begin(dir, cycle.State(false), true, "x".repeat(65537)?, null, null, false, 1, AT, reserve_bytes: 0) is Err(_)
  let many = [f"n{i}=http://127.0.0.1:1" for i in range(255)].join(",")
  assert scan.begin(dir, cycle.State(false), true, many, null, null, false, 1, AT, reserve_bytes: 0) is Err(_)
  assert (fs.children(dir)? |> count()) == 0
  let excessive_services = [f"s{i}" for i in range(257)].join(",")
  assert scan.begin(dir, cycle.State(false), true, null, null, excessive_services, false, 1, AT, reserve_bytes: 0) is Err(_)
  assert (fs.children(dir)? |> count()) == 0
  let accepted = [f"n{i}=http://127.0.0.1:1" for i in range(254)].join(",")
  let state = scan.begin(dir, cycle.State(false), false, accepted, null, null, false, 2147483647, AT, reserve_bytes: 0)?
  assert state.requests.len() == 256
}

test failure_reopen_and_space_condition [fs, net, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "scan-reopen")?
  var state = scan.begin(dir, cycle.State(false), false, null, null, null, false, 1, AT, reserve_bytes: 0)?
  state = step(dir, state, true, AT + 1)?
  # Another serialized producer opens the space alert after the initial sample.
  outbox.transition(dir, "evidence-space", true, false, "2024-01-01T00:00:00.002Z", null)
  state = step(dir, state, false, AT + 3)?
  assert "evidence-space" in outbox.reconstruct(dir)?.open
  assert scan.next(state) == null
  # A new scan reconstructs state rather than silently repeating a stale cursor.
  state = scan.begin(dir, state.state, false, null, null, null, false, 1, AT + 4, reserve_bytes: 0)?
  assert "evidence-space" not in outbox.reconstruct(dir)?.open
  assert scan.next(state)?.kind == .Hosts
  # An evidence failure stops before the alert and before requesting health.
  let bad = test.temp_dir(ctx, name: "scan-write-error")?
  var failed = scan.begin(bad, cycle.State(false), false, null, null, null, false, 1, AT, reserve_bytes: 0)?
  (bad / "evidence.jsonl").mkdir()
  assert step(bad, failed, false, AT + 1) is Err(_)
  assert !(bad / "alerts.jsonl").exists()?
  (bad / "evidence.jsonl").remove()
  failed = scan.begin(bad, cycle.State(false), false, null, null, null, false, 1, AT + 2, reserve_bytes: 0)?
  failed = step(bad, failed, false, AT + 3)?
  assert scan.next(failed)?.kind == .Health
  assert row_conditions(bad, "evidence.jsonl")? == ["hosts"]
}

test outbox_failure_keeps_evidence_and_stops_scan [fs, net, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "scan-partial")?
  let entry = "{\"condition\":\"unused\",\"transition\":\"open\",\"delivery\":\"unconfigured\"}\n"
  let alerts = dir / "alerts.jsonl"
  alerts.write(entry, mode: 0o400)
  (dir / "evidence.jsonl").write("")
  let state = scan.begin(dir, cycle.State(false), false, null, null, null, false, 1, AT, reserve_bytes: 0)?
  assert step(dir, state, false, AT + 1) is Err(_)
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts"]
  assert alerts.read_text()? == entry
  assert "hosts" not in outbox.reconstruct(dir)?.open
  alerts.chmod(0o644)?
  # Simulate an operator repairing this synthetic journal, then restart.
  alerts.write(entry.repeat(9999)?)
  var restarted = scan.begin(dir, cycle.State(false), false, null, null, null, false, 1, AT + 2, reserve_bytes: 0)?
  restarted = step(dir, restarted, false, AT + 3)?
  assert scan.next(restarted)?.kind == .Health
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts", "hosts"]
  assert "hosts" in outbox.reconstruct(dir)?.open
}

test interruption_during_delay_preserves_journals [fs, net, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "scan-interrupt")?
  let script = dir / "interrupt.xsh"
  script.write(INTERRUPTED)
  let runtime = process.which("xsh")?
  let scratch = f"{fs.cwd()?}/.work/tmp"
  let child = process.spawn_duplex(process.command_argv(runtime, [runtime, script, "--", dir], env: {XSH_MODULE_PATH: ".", HOME: scratch, XDG_CACHE_HOME: scratch}, env_clear: true), lifetime: 10s)?
  let line = child.read_stdout_line(128, timeout: 5s)?
  assert line == b"sleeping"
  child.cancel(signal: "TERM", kill_after: 1s)
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts", "health"]
  assert row_conditions(dir, "alerts.jsonl")? == ["hosts"]
  assert "hosts" in outbox.reconstruct(dir)?.open
  let state = scan.begin(dir, cycle.State(false), false, null, null, null, false, 1, AT + 3, reserve_bytes: 0)?
  assert scan.next(state)?.kind == .Hosts
  assert row_conditions(dir, "evidence.jsonl")? == ["hosts", "health"]
}

test exhaustion_carries_across_steps [fs, net, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "scan-exhaustion")?
  var state = scan.begin(dir, cycle.State(false), true, null, null, null, false, 1, AT, reserve_bytes: 0)?
  state = scan.complete_check(dir, state, observed(false), AT + 1, reserve_bytes: 9007199254740991)?
  state = scan.complete_check(dir, state, observed(false), AT + 2, reserve_bytes: 9007199254740991)?
  assert state.state.exhausted
  assert row_conditions(dir, "exhaustion.jsonl")? == ["evidence"]
  assert row_conditions(dir, "alerts.jsonl")? == ["evidence-space", "hosts", "health"]
  state = scan.begin(dir, state.state, false, null, null, null, false, 1, AT + 3, reserve_bytes: 0)?
  state = step(dir, state, true, AT + 4)?
  assert !state.state.exhausted
}
