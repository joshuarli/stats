const ORACLE = r"""
const file = process.argv[1];
process.argv[1] = './deploy/observer/runners.mjs';
const {appendRotating} = await import('./deploy/observer/observer.mjs');
const RealDate = Date;
globalThis.Date = class extends RealDate { constructor(...a) { super(...(a.length ? a : [1704067200123])); } static now() { return 1704067200123; } };
for (let index = 0; index < 24; index++) appendRotating(file, {index, pad:'p'.repeat(100)}, {rotateBytes:300, rotatedLimit:3, reserveBytes:0});
"""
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
    var before = 0
    for _ in fs.children(p"/proc/self/fd")? { before += 1 }
    for _ in range(40) {
      assert evidence.append_durable(dir / "missing" / "content.jsonl", {index: 1}) is Err(_)
    }
    var after = 0
    for _ in fs.children(p"/proc/self/fd")? { after += 1 }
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
const RELATIVE_ORACLE = r"""
const dir = process.argv[1];
process.argv[1] = './deploy/observer/runners.mjs';
const {appendRotating} = await import('./deploy/observer/observer.mjs');
const RealDate = Date;
globalThis.Date = class extends RealDate { constructor(...a) { super(...(a.length ? a : [1704067200123])); } static now() { return 1704067200123; } };
process.chdir(dir);
for (let index = 0; index < 8; index++) appendRotating('content.jsonl', {index, pad:'p'.repeat(100)}, {rotateBytes:300, rotatedLimit:2, reserveBytes:0});
"""
const LIMIT_ORACLE = r"""
import {statfsSync} from 'node:fs';
const dir = process.argv[1];
process.argv[1] = './deploy/observer/runners.mjs';
const {appendRotating, EvidenceExhausted} = await import('./deploy/observer/observer.mjs');
let invalid = false, exhausted = false;
try { appendRotating(dir + '/invalid.jsonl', {}, {rotatedLimit:0, reserveBytes:0}); } catch (e) { invalid = e.message === 'rotated limit must be positive'; }
try { appendRotating(dir + '/full.jsonl', {}, {reserveBytes:Number.MAX_SAFE_INTEGER}); } catch (e) { exhausted = e instanceof EvidenceExhausted; }
appendRotating(dir + '/control.jsonl', {index:1}, {reserveBytes:0});
const fs = statfsSync(dir);
console.log(JSON.stringify({invalid, exhausted, blockSize:fs.bsize, available:fs.bavail}));
"""
const UMASK_CHILD = r"""
import {spawnSync} from 'node:child_process';
import {statSync, openSync, writeSync, fsyncSync, closeSync} from 'node:fs';
process.umask(Number(process.argv[3]));
const r = spawnSync('xsh', [process.argv[1], '--', process.argv[2], 'append', '--value', '7'], {encoding:'utf8'});
if (r.status !== 0) { console.error(r.stderr); process.exit(1); }
const fd = openSync(process.argv[2] + '/node.jsonl', 'a', 0o600);
writeSync(fd, '{"index":7}\n'); fsyncSync(fd); closeSync(fd);
console.log(JSON.stringify([statSync(process.argv[2] + '/content.jsonl').mode & 0o777, statSync(process.argv[2] + '/node.jsonl').mode & 0o777]));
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
  let out = run.capture --text --timeout=5s node --input-type=module -e $UMASK_CHILD $child $restricted "511"
  assert out.status.ok, out.stderr
  assert json.decode(out.stdout)?.require(List[Int])? == [0, 0], out.stdout
  let existing = dir / "existing"
  existing.mkdir()
  (existing / "content.jsonl").write("old\n", mode: 0o640)
  let appended = run.capture --text --timeout=5s xsh $child -- $existing "append" --value "5"
  assert appended.status.ok, appended.stderr
  assert fs.stat(existing / "content.jsonl")?.mode.clear_bits(0o170000) == 0o640
  assert (existing / "content.jsonl").read_text()? == "old\n{\"index\":5}\n"
}

test rotation_matches_node_and_checks_integrity { |ctx|
  let root = test.temp_dir(ctx, name: "rotation")?
  let child = child_setup(root)?
  let actual = root / "actual"
  let expected = root / "expected"
  actual.mkdir()
  expected.mkdir()
  let file = actual / "content.jsonl"
  let oracle = run.capture --text --timeout=10s node --input-type=module -e $ORACLE (expected / "content.jsonl")
  assert oracle.status.ok, oracle.stderr
  let out = run.capture --text --timeout=15s xsh $child -- $actual "rotate"
  assert out.status.ok, out.stderr
  assert names(actual)? == names(expected)?
  assert names(actual)? == ["content-20240101T000000123Z.jsonl", "content-20240101T000000123Z0.jsonl", "content-20240101T000000123Z00.jsonl", "content.jsonl"]
  for name in names(actual)? {
    assert (actual / name).read_bytes()? == (expected / name).read_bytes()?, name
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
  let script = "process.stdout.write(JSON.stringify({z:1,a:2})+'\\n')"
  let oracle = run.capture --text --timeout=5s node --input-type=module -e $script
  assert oracle.status.ok, oracle.stderr
  let actual = (dir / "content.jsonl").read_text()?
  assert actual != oracle.stdout
  assert json.decode(actual)? == json.decode(oracle.stdout)?
}

test relative_basename_matches_node { |ctx|
  let root = test.temp_dir(ctx, name: "relative")?
  let child = child_setup(root)?
  let actual = root / "actual"
  let expected = root / "expected"
  actual.mkdir()
  expected.mkdir()
  let oracle = run.capture --text --timeout=10s node --input-type=module -e $RELATIVE_ORACLE $expected
  assert oracle.status.ok, oracle.stderr
  let out = run.capture --text --timeout=10s xsh $child -- $actual "relative"
  assert out.status.ok, out.stderr
  assert names(actual)? == names(expected)?
  for name in names(actual)? { assert (actual / name).read_bytes()? == (expected / name).read_bytes()?, name }
}

test reserve_and_limit_reject_before_mutation { |ctx|
  let dir = test.temp_dir(ctx, name: "reserve")?
  let child = child_setup(dir)?
  let node = run.capture --text --timeout=5s node --input-type=module -e $LIMIT_ORACLE $dir
  assert node.status.ok, node.stderr
  let reference = json.decode(node.stdout)?.require(LimitControl)?
  let stats = fs.statvfs(dir)?
  assert reference.invalid and reference.exhausted
  assert reference.blockSize == stats.block_size
  assert reference.available > 0 and stats.blocks_available > 0
  let out = run.capture --text --timeout=10s xsh $child -- $dir "reserve"
  assert out.status.ok, out.stderr
  assert names(dir)? == ["content.jsonl"]
  assert !(dir / "invalid.jsonl").exists()? and !(dir / "full.jsonl").exists()?
  assert (dir / "content.jsonl").read_bytes()? == (dir / "control.jsonl").read_bytes()?
}

test failed_open_releases_descriptors { |ctx|
  if system.uname()?.sysname != "Linux" { test.skip("descriptor counting requires Linux procfs") }
  let dir = test.temp_dir(ctx, name: "failed-open")?
  let child = child_setup(dir)?
  let failed = run.capture --text --timeout=10s xsh $child -- $dir "failed_open"
  assert failed.status.ok, failed.stderr
}
