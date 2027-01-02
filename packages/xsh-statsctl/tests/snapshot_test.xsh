use snapshot

# The reference only imports the incumbent snapshot format and receives
# synthetic inputs over stdin. Its environment is empty and tests run offline.
const NODE = r"""
import { readFileSync } from 'node:fs';
import { encodeSnapshot, parseSnapshot, serializeSnapshot } from '../../cloudflare/src/cli/snapshot-format.ts';
const request = JSON.parse(readFileSync(0, 'utf8'));
if (request.action === 'make') {
  const project = { id: 'stats', name: 'Café 🦀', worker: 'worker', workerBilling: 'requests-and-cpu', buckets: ['b'], durableObjectNamespaces: [], d1Databases: [], probes: [{ name: 'probe', url: 'http://127.0.0.1/' }], collector: { lastRunAtMs: null, lastSuccessAtMs: 42, lastError: null, stale: false } };
  if (request.variant === 'nested') project.extra = { z: [true, null, { escape: '\n\t"\\\u2028', a: -1 }], a: 'text' };
  if (request.variant === 'fraction') project.extra = { fraction: 1.25 };
  if (request.variant === 'numeric') project.extra = { '2': 'two' };
  if (request.variant === 'objects') project.extra = Array.from({ length: 257 }, () => ({}));
  const windows = { current: { fromMs: 10, toMs: 20 }, previous: { fromMs: 0, toMs: 10 }, monthToDate: false };
  const methods = request.methods ? { now: { fromMs: 0, toMs: 1, methods: [] }, before: null } : null;
  const input = { capturedAtMs: 20, project, windows, notes: [{ code: 'note', message: 'ok' }], requests: { shared: 2, project: 3 }, current: Uint8Array.from([1, 2, 3]), previous: request.previous ? Uint8Array.from([0, 255]) : null, methods };
  if (request.variant === 'collector-absent') delete project.collector.lastRunAtMs;
  if (request.variant === 'collector-null') project.collector.lastSuccessAtMs = null;
  if (request.variant === 'collector-shape') project.collector = [];
  if (request.variant === 'probe-shape') project.probes = [null];
  if (request.variant === 'bucket-limit') project.buckets = Array(256).fill('b');
  if (request.variant === 'bucket-bound') project.buckets = Array(257).fill('b');
  if (request.variant === 'notes-null') input.notes = null;
  if (request.variant === 'notes-absent') delete input.notes;
  if (request.variant === 'notes-bound') input.notes = Array(65).fill({ code: 'n', message: 'm' });
  if (request.variant === 'notes-limit') input.notes = Array(64).fill({ code: 'n', message: 'm' });
  if (request.variant === 'window-null') windows.current = null;
  if (request.variant === 'window-absent') delete windows.current.fromMs;
  if (request.variant === 'clock-negative') input.capturedAtMs = -1;
  if (request.variant === 'clock-max') input.capturedAtMs = Number.MAX_SAFE_INTEGER;
  if (request.variant === 'clock-overflow') input.capturedAtMs = Number.MAX_SAFE_INTEGER + 1;
  const snapshot = encodeSnapshot(input, 'fixture');
  if (request.variant === 'identity-null') snapshot.identities.buckets = null;
  if (request.variant === 'identity-absent') delete snapshot.identities.buckets;
  if (request.variant === 'identity-shape') snapshot.identities = [];
  if (request.variant === 'input-null') snapshot.inputs[0] = null;
  if (request.variant === 'inputs-shape') snapshot.inputs = {};
  if (request.variant === 'input-data-absent') delete snapshot.inputs[0].data;
  if (request.variant === 'current-absent') snapshot.inputs = snapshot.inputs.filter(item => item.name !== 'history.current');
  if (request.variant === 'current-json') snapshot.inputs[2] = { ...snapshot.inputs[1], name: 'history.current' };
  if (request.variant === 'project-frame') snapshot.inputs[1] = { ...snapshot.inputs[2], name: 'project' };
  if (request.variant === 'inputs-bound') snapshot.inputs = Array(17).fill(snapshot.inputs[0]);
  process.stdout.write(serializeSnapshot(snapshot));
} else {
  try {
    const value = parseSnapshot(request.source);
    console.log(JSON.stringify({ ok: true, capturedAtMs: value.capturedAtMs, project: value.project, windows: value.windows, notes: value.notes, requests: value.requests, current: Buffer.from(value.current).toString('hex'), previous: value.previous === null ? null : Buffer.from(value.previous).toString('hex') }));
  } catch (error) { console.log(JSON.stringify({ ok: false, code: error.code ?? 'error' })); }
}
"""

proc node(request: Any) -> Result[Str, Error] {
  let node_path = process.which("node")?
  let input = bytes.from_text(json.encode(request)?)
  let command = process.command_argv(node_path, [node_path, "--experimental-strip-types", "--input-type=module", "-e", NODE], env_clear: true, stdin: input, timeout: 10s)
  let result = process.capture(command, max_output: 8388608)?
  assert result.status.ok, result.stderr as Str
  Ok(result.stdout as Str)
}

proc generated(previous = false, methods = false, variant = "") -> Result[Str, Error] {
  node({action: "make", previous, methods, variant})
}

proc node_result(source: Str) -> Result[Map[Any], Error] {
  json.decode(node({action: "parse", source})?)?.require()
}

proc assert_rejected(source: Str) {
  assert node_result(source)?.get("ok")?.require(Bool)? == false
  assert snapshot.parse(source) is Err(_)
}

test encoded_snapshots_roundtrip_against_node {
  for previous in [false, true] {
    let source = generated(previous:)?
    let reference = node_result(source)?
    assert reference.get("ok")?.require(Bool)?
    let parsed = snapshot.parse(source)?
    let current = parsed.current.hex()
    let older = if parsed.previous == null { null } else { parsed.previous.hex() }
    let actual = {ok: true, capturedAtMs: parsed.capturedAtMs, project: parsed.project, windows: parsed.windows, notes: parsed.notes, requests: parsed.requests, current, previous: older}
    assert json.encode(actual)? == json.encode(reference)?
  }
}

test invalid_snapshots_are_rejected_by_both_readers {
  let source = generated(previous: true)?
  for bad in [
    "{",
    source.replace("statsctl-snapshot/1", with: "statsctl-snapshot/2"),
    source.replace("2026-11-05", with: "other"),
    source.replace("\"measurementRevision\":\"1\"", with: "\"measurementRevision\":\"2\""),
    source.replace("\"worker\":\"worker\",\"buckets\"", with: "\"worker\":\"different\",\"buckets\""),
    source.replace("\"data\":\"AQID\"", with: "\"data\":\"AQIE\""),
    source.replace("Café", with: "Coffee"),
    source.replace("\"data\":\"AQID\"", with: "\"data\":\"AQID=\""),
    source.replace("\"name\":\"history.current\"", with: "\"name\":\"history.missing\""),
    source.replace("\"name\":\"history.previous\"", with: "\"name\":\"history.current\""),
    source.replace("\"encoding\":\"base64\"", with: "\"encoding\":\"unknown\""),
    source.replace("\"sha256\":\"", with: "\"sha256\":\"0"),
  ] { assert_rejected(bad) }
}

test json_digest_keeps_nested_source_order {
  let source = generated(variant: "nested")?
  assert node_result(source)?.get("ok")?.require(Bool)?
  let parsed = snapshot.parse(source)?
  assert parsed.project.name == "Café 🦀"
  let tampered = source.replace("Café", with: "Coffee")
  assert node_result(tampered)?.get("code")?.require(Str)? == "snapshot_hash_mismatch"
  assert snapshot.parse(tampered) is Err(snapshot.SnapshotError.HashMismatch {..})
}

test malformed_snapshot_boundaries_match_node {
  for variant in [
    "collector-absent", "collector-shape", "probe-shape", "bucket-bound",
    "notes-null", "notes-absent", "notes-bound", "window-null", "window-absent",
    "clock-negative", "clock-overflow", "identity-null", "identity-absent",
    "identity-shape", "input-null", "inputs-shape", "input-data-absent", "current-absent",
    "current-json", "project-frame", "inputs-bound",
  ] {
    let source = generated(variant:)?
    assert_rejected(source)
  }
  for variant in ["collector-null", "clock-max", "bucket-limit", "notes-limit"] {
    let source = generated(variant:)?
    assert node_result(source)?.get("ok")?.require(Bool)?
    assert snapshot.parse(source) is Ok(_)
  }
}

test unsupported_observed_methods_are_not_silently_dropped {
  let source = generated(methods: true)?
  assert node_result(source)?.get("ok")?.require(Bool)?
  assert snapshot.parse(source) is Err(snapshot.SnapshotError.Unsupported {..})
  for variant in ["fraction", "numeric", "objects"] {
    let candidate = generated(variant:)?
    assert node_result(candidate)?.get("ok")?.require(Bool)?
    assert snapshot.parse(candidate) is Err(snapshot.SnapshotError.Unsupported {..})
  }
}

test bounded_rooted_read_and_sanitized_errors {
  let root = fs.tempdir()?
  let source = generated()?
  root.write(p"snapshot.json", source)
  let parsed = snapshot.read(root, p"snapshot.json")?
  assert parsed.current == b"\x01\x02\x03"
  assert snapshot.read(root, p"missing") is Err(snapshot.SnapshotError.Unreadable {..})
  var block = "x"
  for _ in range(23) { block += block }
  assert snapshot.parse(block) is Err(snapshot.SnapshotError.TooLarge {..})
  root.write(p"too-large", block)
  assert snapshot.read(root, p"too-large") is Err(_)
}
