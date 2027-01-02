# Expected rotation files were recorded once from observer.mjs appendRotating
# under Node 26.13.1 at revision c7a90118 before the reference was deleted. No Node runs here.
# The module is copied byte-for-byte beside this script because the observer's
# root test discovery intentionally does not add a module search path.
const CHILD = r"""
use evidence
enum Operation: Str { Append = "append", Rotate = "rotate", Relative = "relative", Live = "live", Unordered = "unordered", FailedOpen = "failed_open", Reserve = "reserve" }
cli main(dir: Path, mode: Str, value: Int = 0) {
  let operation: Operation = mode.require()?
  let file = dir / "content.jsonl"
  if operation == .Append {
    evidence.append_durable(file, {index: value})?
  } else if operation == .Rotate {
    var pad = ""
    for _ in range(100) { pad += "p" }
    for index in range(24) {
      evidence.append_rotating_at(file, {index, pad}, 1704067200123, rotate_bytes: 300, rotated_limit: 3, reserve_bytes: 0)?
      var count = 0
      for entry in fs.children(dir)? { if entry.name.starts_with("content") { count += 1 } }
      assert count <= 4
    }
  } else if operation == .Relative {
    var pad = ""
    for _ in range(100) { pad += "p" }
    cd (dir) {
      for index in range(8) {
        evidence.append_rotating_at(p"content.jsonl", {index, pad}, 1704067200123, rotate_bytes: 300, rotated_limit: 2, reserve_bytes: 0)?
      }
    }?
  } else if operation == .Live {
    evidence.append_durable(file, {index: 0})?
    evidence.append_rotating(file, {index: 1}, rotate_bytes: 1, rotated_limit: 1, reserve_bytes: 0)?
  } else if operation == .Unordered {
    evidence.append_durable(file, {z: 1, a: 2})?
  } else if operation == .FailedOpen {
    let fd_dir = if p"/proc/self/fd".exists()? { p"/proc/self/fd" } else { p"/dev/fd" }
    var before = 0
    for _ in fs.children(fd_dir)? { before += 1 }
    for _ in range(40) {
      assert evidence.append_durable(dir / "missing" / "content.jsonl", {index: 1}) is Err(_)
    }
    var after = 0
    for _ in fs.children(fd_dir)? { after += 1 }
    assert before == after
  } else if operation == .Reserve {
    match evidence.append_rotating_at(file, {index: 1}, 1704067200123, rotated_limit: 0, reserve_bytes: 0) {
      Err(evidence.EvidenceError.InvalidLimit {..}) => {}
      else => fail "invalid retention limit accepted"
    }
    match evidence.append_rotating_at(file, {index: 1}, 1704067200123, reserve_bytes: 9007199254740991) {
      Err(evidence.EvidenceError.Exhausted {..}) => {}
      else => fail "disk reserve ignored"
    }
    assert !file.exists()?
    evidence.append_rotating_at(file, {index: 1}, 1704067200123, reserve_bytes: 0)?
    let before = file.read_text()?
    assert evidence.append_rotating_at(file, {index: 2}, 1704067200123, rotate_bytes: 1, reserve_bytes: 9007199254740991) is Err(_)
    assert file.read_text()? == before
  } else { fail "unknown test operation" }
}
"""
const UMASK_CHILD = r"""umask 0777; exec "$1" "$2" -- "$3" append --value 7"""
const CONCURRENT_CHILD = r"""
use evidence
cli main(dir: Path, worker: Str) {
  let file = dir / "content.jsonl"
  for index in range(30) {
    evidence.append_rotating(file, {w: worker, i: index, pad: "x".repeat(2000)?}, rotate_bytes: 20000, rotated_limit: 1000, reserve_bytes: 0)?
  }
}
"""

type Checkpoint = {rotatedTo: Str, bytes: Int, sha256: Str}
type Head = {at: Str, checkpoint: Checkpoint}
type LimitControl = {invalid: Bool, exhausted: Bool, blockSize: Int, available: Int}

proc child_setup(dir: Path) -> Result[Path, Error] {
  p"deploy/observer/evidence.xsh".copy(to: dir / "evidence.xsh")
  let child = dir / "child.xsh"
  child.write(CHILD)
  Ok(child)
}

proc names(dir: Path) -> Result[List[Str], Error] {
  var result = [entry.name for entry in fs.children(dir)? if entry.name.starts_with("content")]
  Ok(result |> sort())
}

test durable_restart_and_umask { |ctx|
  let _ = module.load(p"deploy/observer/evidence.xsh")?
  let dir = test.temp_dir(ctx, name: "journal")?
  let child = child_setup(dir)?
  let journal = dir / "content.jsonl"
  for value in [1, 2, 3] {
    let out = run.capture --text --timeout=5s xsh $child -- $dir "append" --value $value
    assert out.status.ok, out.stderr
  }
  assert journal.read_text()? == "{\"index\":1}\n{\"index\":2}\n{\"index\":3}\n"
  assert fs.stat(journal)?.mode.clear_bits(0o170000) == 0o600
  let restricted = dir / "restricted"
  restricted.mkdir()
  let xsh = process.which("xsh")?
  let out = run.capture --text --timeout=5s sh -c $UMASK_CHILD sh $xsh $child $restricted
  assert out.status.ok, out.stderr
  let fixture = json.read(p"deploy/observer/tests/fixtures/evidence.json")?.require(Map[Any])?
  let expected_modes = fixture.get("umask")?.require(List[Int])?
  assert expected_modes == [0, 0]
  assert (fs.stat(restricted / "content.jsonl")?.mode.clear_bits(0o170000) ?? -1) == expected_modes[0]
  let existing = dir / "existing"
  existing.mkdir()
  (existing / "content.jsonl").write("old\n", mode: 0o640)
  let appended = run.capture --text --timeout=5s xsh $child -- $existing "append" --value "5"
  assert appended.status.ok, appended.stderr
  assert fs.stat(existing / "content.jsonl")?.mode.clear_bits(0o170000) == 0o640
  assert (existing / "content.jsonl").read_text()? == "old\n{\"index\":5}\n"
}

test rotation_matches_recorded_reference_and_checks_integrity { |ctx|
  let root = test.temp_dir(ctx, name: "rotation")?
  let child = child_setup(root)?
  let actual = root / "actual"
  actual.mkdir()
  let file = actual / "content.jsonl"
  let fixture = json.read(p"deploy/observer/tests/fixtures/evidence.json")?.require(Map[Any])?
  let expected = fixture.get("rotate")?.require(Map[Str])?
  let out = run.capture --text --timeout=15s xsh $child -- $actual "rotate"
  assert out.status.ok, out.stderr
  assert names(actual)? == ["content-20240101T000000123Z.jsonl", "content-20240101T000000123Z0.jsonl", "content-20240101T000000123Z00.jsonl", "content.jsonl"]
  for name in names(actual)? {
    assert (actual / name).read_text()? == (expected.get(name) ?? ""), name
  }
  let lines = file.read_lines()?
  let head = json.decode(lines[0])?.require(Head)?
  let archived = actual / head.checkpoint.rotatedTo
  assert head.checkpoint.bytes == fs.stat(archived)?.size
  assert head.checkpoint.sha256 == hash.sha256(archived)?.hex()
  archived.write("tampered\n")
  assert head.checkpoint.sha256 != hash.sha256(archived)?.hex()
  assert head.at == "2024-01-01T00:00:00.123Z"
}

test live_clock_rotation { |ctx|
  let dir = test.temp_dir(ctx, name: "live-clock")?
  let child = child_setup(dir)?
  let out = run.capture --text --timeout=5s xsh $child -- $dir "live"
  assert out.status.ok, out.stderr
  let rows = (dir / "content.jsonl").read_lines()?
  let head = json.decode(rows[0])?.require(Head)?
  let rotated = dir / head.checkpoint.rotatedTo
  assert head.at.ends_with("Z")
  assert head.checkpoint.sha256 == hash.sha256(rotated)?.hex()
  assert head.checkpoint.bytes == fs.stat(rotated)?.size
}

# XSH's JSON encoder sorts object keys; Node preserves insertion order.
# Both records decode alike, but exact record bytes and subsequent digests differ.
test object_key_order_difference_is_explicit { |ctx|
  let dir = test.temp_dir(ctx, name: "ordering")?
  let child = child_setup(dir)?
  let out = run.capture --text --timeout=5s xsh $child -- $dir "unordered"
  assert out.status.ok, out.stderr
  let fixture = json.read(p"deploy/observer/tests/fixtures/evidence.json")?.require(Map[Any])?
  let oracle_text = fixture.get("unordered_reference")?.require(Str)?
  let actual = (dir / "content.jsonl").read_text()?
  assert actual != oracle_text
  assert json.decode(actual)? == json.decode(oracle_text)?
}

test relative_basename_matches_reference { |ctx|
  let root = test.temp_dir(ctx, name: "relative")?
  let child = child_setup(root)?
  let actual = root / "actual"
  actual.mkdir()
  let fixture = json.read(p"deploy/observer/tests/fixtures/evidence.json")?.require(Map[Any])?
  let expected = fixture.get("relative")?.require(Map[Str])?
  let out = run.capture --text --timeout=10s xsh $child -- $actual "relative"
  assert out.status.ok, out.stderr
  let expected_names = [name for name in expected.keys()]
  assert names(actual)? == (expected_names |> sort())
  for name in names(actual)? { assert (actual / name).read_text()? == (expected.get(name) ?? ""), name }
}

test reserve_and_limit_reject_before_mutation { |ctx|
  let dir = test.temp_dir(ctx, name: "reserve")?
  let child = child_setup(dir)?
  let stats = fs.statvfs(dir)?
  assert stats.block_size > 0
  assert stats.blocks_available > 0
  let out = run.capture --text --timeout=10s xsh $child -- $dir "reserve"
  assert out.status.ok, out.stderr
  assert names(dir)? == ["content.jsonl"]
  assert !(dir / "invalid.jsonl").exists()? and !(dir / "full.jsonl").exists()?
  assert (dir / "content.jsonl").read_text()? == "{\"index\":1}\n"
}

test failed_open_releases_descriptors { |ctx|
  let dir = test.temp_dir(ctx, name: "failed-open")?
  let child = child_setup(dir)?
  let failed = run.capture --text --timeout=10s xsh $child -- $dir "failed_open"
  assert failed.status.ok, failed.stderr
}

test concurrent_rotation_keeps_every_record_and_checkpoint { |ctx|
  let dir = test.temp_dir(ctx, name: "concurrent-rotation")?
  let script = dir / "rotate.xsh"
  script.write(CONCURRENT_CHILD)
  let xsh = process.which("xsh")?
  let scratch = path.absolute(p".work/tmp")?.display()
  let clean_env = {PATH: e"PATH", HOME: scratch, XDG_CACHE_HOME: scratch, XSH_MODULE_PATH: "deploy/observer"}
  let first = process.spawn_duplex(process.command_argv(xsh, [xsh, script, p"--", dir, p"a"], env: clean_env, env_clear: true), lifetime: 40s)?
  let second = process.spawn_duplex(process.command_argv(xsh, [xsh, script, p"--", dir, p"b"], env: clean_env, env_clear: true), lifetime: 40s)?
  let a = wait first?
  let b = wait second?
  assert a.ok and b.ok
  var seen: Set[Str] = set.empty()
  var checkpoints = 0
  for entry in fs.children(dir)? {
    if entry.kind != "file" or !entry.name.starts_with("content") { continue }
    for line in entry.path.read_lines()? {
      let row = json.decode(line)?.require(Map[Any])?
      if "checkpoint" in row {
        let checkpoint = row.get("checkpoint")?.require(Map[Any])?
        let rotated = dir / (checkpoint.get("rotatedTo")?.require(Str)?)
        assert checkpoint.get("bytes")?.require(Int)? == fs.stat(rotated)?.size
        let digest = checkpoint.get("sha256")?.require(Str)?
        assert digest.byte_len() == 64
        checkpoints += 1
      } else {
        let worker = row.get("w")?.require(Str)?
        let index = row.get("i")?.require(Int)?
        let key = f"{worker}:{index}"
        seen = seen.add(key)
      }
    }
  }
  assert seen.len() == 60, f"kept {seen.len()} records"
}
