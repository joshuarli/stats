##! Validate the fixture corpus and cross-language constants.

use wire

type AckRejection = {seq: Str, code: wire.RejectionCode}
type AckCounts = {accepted: Int, duplicates: Int, rejected: List[AckRejection]}
type AckCase = {frame: Str? = null, ack: AckCounts? = null}

## Counts reported when every fixture check passes.
export type Summary = {
  batches: Int,
  malformed: Int,
  acknowledgments: Int,
  annotated: Int,
}

## Validation failures and the counts used by the success line.
export type Check = {
  failures: List[Str],
  summary: Summary,
}

error FixtureError = Declaration(message: Str)

const FRAME_CODES = ["invalid_frame", "unknown_version", "invalid_batch"]
const FS_TYPES_RE = rx"""(?s)export enum FilesystemType: Str \{([^}]+)\}"""
const AGENT_FS_TYPES_RE = rx"""(?s)pub const FILESYSTEM_TYPES: \[&str; [0-9]+\] = \[([^\]]+)\];"""
const BOUNDS_RE = rx"""let bounds = \[([^\]]+)\]"""
const BOUND_RE = rx"""#define BOUND[0-9]+ ([0-9]+)ULL"""
const QUOTED_RE = rx"""("[^"]+")"""
const SERVER_BUCKETS_RE = rx"""value\.buckets\.len\(\) != ([0-9]+)"""
const AGENT_BUCKETS_RE = rx"""pub const BLOCK_BUCKETS: usize = ([0-9]+);"""
const SERVER_CAP_RE = rx"""export const MAX_BODY = ([0-9]+)"""
const AGENT_CAP_RE = rx"""pub const MAX_BODY: usize = ([0-9_]+);"""
const SERVER_REQUEST_TYPE_RE = rx"""media != "(application/vnd\.stats\.ingest\.[^"]+)" *\{"""
const AGENT_REQUEST_TYPE_RE = rx"""REQUEST_MEDIA_TYPE: &str = "([^"]+)";"""
const SERVER_ACK_TYPE_RE = rx"""media: "(application/vnd\.stats\.ingest-ack\.[^"]+)"[,)]"""
const AGENT_ACK_TYPE_RE = rx"""ACK_MEDIA_TYPE: &str = "([^"]+)";"""
const SERVER_INGEST_PATH_RE = rx"""path == "(/ingest/v2/batches)" *\{"""
const AGENT_INGEST_PATH_RE = rx"""INGEST_PATH: &str = "([^"]+)";"""
const ABSOLUTE_FRAME_RE = rx"""\.stb2$"""

pure quoted_list(text: Str, pattern: Regex, label: Str) -> Result[List[Str], Error] {
  let captures = pattern.captures(text)
  if captures.len() < 2 {
    return Err(FixtureError.Declaration(f"{label}: declaration not found"))
  }
  var result: List[Str] = []
  for found in QUOTED_RE.find(captures[1]) {
    let raw = found.text
    result += [raw[1..raw.count_chars() - 1]]
  }
  Ok(result)
}

pure number_list(text: Str, pattern: Regex, label: Str) -> Result[List[Int], Error] {
  let captures = pattern.captures(text)
  if captures.len() < 2 {
    return Err(FixtureError.Declaration(f"{label}: declaration not found"))
  }
  var result: List[Int] = []
  for value in captures[1].split(",") {
    let parsed = value.trim().delete("_").parse_int()
    match parsed {
      Ok(number) => { result += [number] }
      Err(_) => { return Err(FixtureError.Declaration(f"{label}: declaration not found")) }
    }
  }
  Ok(result)
}

pure capture(text: Str, pattern: Regex, label: Str) -> Result[Str, Error] {
  let captures = pattern.captures(text)
  if captures.len() < 2 {
    return Err(FixtureError.Declaration(f"{label}: declaration not found"))
  }
  Ok(captures[1])
}

pure optional_capture(text: Str, pattern: Regex) -> Str? {
  let captures = pattern.captures(text)
  if captures.len() < 2 { return null }
  captures[1]
}

pure integer_text(value: Int?) -> Str {
  if let number = value { f"{number}" } else { "NaN" }
}

pure text_or_undefined(value: Str?) -> Str {
  value ?? "undefined"
}

pure list_text(values: List[Str]) -> Str {
  values.join(",")
}

## Validate one repository tree without writing anything.
export proc check(root: Path) -> Result[Check, Error] {
  var failures: List[Str] = []
  let fixture_dir = root / "fixtures/v2"

  let server_filesystems = quoted_list((root / "packages/xsh-receiver/filesystem_metrics.xsh").read_text()?, FS_TYPES_RE, "FilesystemType")?
  let agent_filesystems = quoted_list((root / "agent/src/model.rs").read_text()?, AGENT_FS_TYPES_RE, "agent FILESYSTEM_TYPES")?
  let block_text = (root / "packages/xsh-receiver/block_metrics.xsh").read_text()?
  let server_bounds = number_list(block_text, BOUNDS_RE, "block bounds")?
  let http_text = (root / "packages/xsh-server/http.xsh").read_text()?
  let routes_text = (root / "packages/xsh-receiver/routes.xsh").read_text()?
  let model_text = (root / "agent/src/model.rs").read_text()?
  let wire_text = (root / "agent/src/wire.rs").read_text()?
  let transport_text = (root / "agent/src/transport.rs").read_text()?

  var probe_bounds: List[Int] = []
  for found in BOUND_RE.find((root / "agent/bpf/block_latency.bpf.c").read_text()?) {
    let parts = BOUND_RE.captures(found.text)
    if parts.len() >= 2 {
      match parts[1].parse_int() {
        Ok(number) => { probe_bounds += [number] }
        Err(_) => {}
      }
    }
  }
  let block_buckets: Int? = if let raw = optional_capture(block_text, SERVER_BUCKETS_RE) { raw.parse_int() ?? null } else { null }
  let agent_buckets: Int? = if let raw = optional_capture(model_text, AGENT_BUCKETS_RE) { raw.parse_int() ?? null } else { null }
  let server_cap: Int? = if let raw = optional_capture(http_text, SERVER_CAP_RE) { raw.parse_int() ?? null } else { null }
  let agent_cap: Int? = if let raw = optional_capture(wire_text, AGENT_CAP_RE) { raw.delete("_").parse_int() ?? null } else { null }

  let server_request = optional_capture(routes_text, SERVER_REQUEST_TYPE_RE)
  let agent_request = optional_capture(wire_text, AGENT_REQUEST_TYPE_RE)
  let server_ack = optional_capture(routes_text, SERVER_ACK_TYPE_RE)
  let agent_ack = optional_capture(wire_text, AGENT_ACK_TYPE_RE)
  let server_path = optional_capture(routes_text, SERVER_INGEST_PATH_RE)
  let agent_path = optional_capture(transport_text, AGENT_INGEST_PATH_RE)
  for item in [
    {label: "request media type", server: server_request, agent: agent_request},
    {label: "ack media type", server: server_ack, agent: agent_ack},
    {label: "ingest path", server: server_path, agent: agent_path},
  ] {
    if item.server == null or item.server != item.agent {
      failures += [f"{item.label} differs: server {text_or_undefined(item.server)}; agent {text_or_undefined(item.agent)}"]
    }
  }

  if server_filesystems != agent_filesystems {
    failures += [f"filesystem type list differs: server {list_text(server_filesystems)}; agent {list_text(agent_filesystems)}"]
  }
  if server_bounds != probe_bounds {
    failures += [f"block bucket bounds differ: server {[f"{value}" for value in server_bounds].join(",")}; probe {[f"{value}" for value in probe_bounds].join(",")}"]
  }
  if block_buckets == null or agent_buckets == null or block_buckets != server_bounds.len() + 1 or block_buckets != agent_buckets {
    failures += [f"block bucket count differs: limits {integer_text(block_buckets)}; bounds {server_bounds.len() + 1}; agent {integer_text(agent_buckets)}"]
  }
  if server_cap == null or agent_cap == null or server_cap != agent_cap {
    failures += [f"body cap differs: server {integer_text(server_cap)}; agent {integer_text(agent_cap)}"]
  }

  let manifest_value = json.read(fixture_dir / "manifest.json")?
  let manifest = manifest_value.require(Map[Any])?
  let batches_value = manifest.get("batches")?
  let batches = batches_value.require(List[Any])?
  var expected_frames: List[Str] = []

  for entry_value in batches {
    let entry = entry_value.require(Map[Any])?
    let name = entry.get("name")?.require(Str)?
    let source = entry.get("source")?.require(Str)?
    let frame = entry.get("frame")?.require(Str)?
    let batch_value = json.read(fixture_dir / source)?
    let batch = batch_value.require(Map[Any])?
    let samples_value = batch.get("samples") ?? null
    let sample_count = if samples_value is List[Any] { samples_value.require(List[Any])?.len() ?? -1 } else { -1 }
    if sample_count < 1 or sample_count > 16 {
      failures += [f"{name}: sample count"]
    }
    let outcomes_value = entry.get("samples") ?? null
    var outcomes_ok = false
    if outcomes_value is List[Any] {
      let outcomes = outcomes_value.require(List[Any])?
      if outcomes.len() == sample_count {
        outcomes_ok = true
        for outcome in outcomes {
          if outcome != "accept" and outcome != "invalid_sample" { outcomes_ok = false }
        }
      }
    }
    if !outcomes_ok {
      failures += [f"{name}: per-sample outcomes"]
    }
    let frames = [frame, ABSOLUTE_FRAME_RE.replace(frame, with: ".absolute.stb2")]
    for item in frames {
      expected_frames += [item[7..]]
      let size_result = (fixture_dir / item).metadata()
      match size_result {
        Ok(metadata) => {
          if let cap = server_cap {
            if metadata.size > cap {
              failures += [f"{item}: exceeds the body cap"]
            }
          }
        }
        Err(_) => {
          failures += [f"{item}: missing; run xsh tasks.xsh -- fixtures-write"]
        }
      }
    }
    if "budget" in entry {
      let budget_value = entry.get("budget")?
      if let budget = budget_value.require(Int) ?? null {
        if let metadata = (fixture_dir / frame).metadata() ?? null {
          if metadata.size > budget {
            failures += [f"{name}: {metadata.size} bytes exceeds its {budget} byte budget"]
          }
        }
      }
    }
  }

  for item in fs.children(fixture_dir / "frames")? {
    let name = item.name
    if name.ends_with(".stb2") and name not in expected_frames {
      failures += [f"frames/{name}: not listed in the manifest"]
    }
  }

  let acks_value = json.read(fixture_dir / "acks.json")?
  let acks_root = acks_value.require(Map[Any])?
  let acks = acks_root.get("cases")?.require(List[Any])?
  var ack_frames: List[Str] = []
  for case_value in acks {
    let item = case_value.require(Map[Any])?
    if "frame" in item {
      let frame = item.get("frame")?.require(Str)?
      ack_frames += [frame[12..]]
    }
  }
  for item in fs.children(fixture_dir / "frames/acks")? {
    if item.name not in ack_frames {
      failures += [f"frames/acks/{item.name}: not listed in acks.json"]
    }
  }

  let malformed_value = json.read(fixture_dir / "malformed.json")?
  let malformed_root = malformed_value.require(Map[Any])?
  let malformed = malformed_root.get("cases")?.require(List[Any])?
  for case_value in malformed {
    let item = case_value.require(Map[Any])?
    let name = item.get("name")?.require(Str)?
    let code = item.get("code")?.require(Str)?
    let hex_text = item.get("hex")?.require(Str)?
    if code not in FRAME_CODES {
      failures += [f"{name}: unknown expected code {code}"]
    }
    if let cap = server_cap {
      if hex_text.byte_len() / 2 > cap {
        failures += [f"{name}: larger than the body cap"]
      }
    }
  }

  let annotated_value = json.read(fixture_dir / "annotated.json")?
  let annotated_root = annotated_value.require(Map[Any])?
  let vectors = annotated_root.get("vectors")?.require(List[Any])?
  for vector_value in vectors {
    let vector = vector_value.require(Map[Any])?
    let name = vector.get("name")?.require(Str)?
    let batch = vector.get("batch")?.require(Str)?
    var found = false
    for entry_value in batches {
      let entry = entry_value.require(Map[Any])?
      if entry.get("name")?.require(Str)? == batch { found = true }
    }
    if !found {
      failures += [f"{name}: unknown batch {batch}"]
    }
  }

  Ok(Check(
    failures:,
    summary: Summary(batches: batches.len(), malformed: malformed.len(), acknowledgments: acks.len(), annotated: vectors.len()),
  ))
}

## Run the check and write the reference output. Returns the process status.
export proc check_and_report(root: Path) -> Result[Int, Error] {
  match check(root) {
    Ok(result) => {
      if !result.failures.is_empty() {
        for failure in result.failures {
          eprint $failure
        }
        return Ok(1)
      }
      print f"fixtures: {result.summary.batches} batches, {result.summary.malformed} malformed frames, {result.summary.acknowledgments} acknowledgments, {result.summary.annotated} annotated vectors checked"
      Ok(0)
    }
    Err(FixtureError.Declaration {message}) => {
      eprint $message
      Ok(1)
    }
    Err(error) => Err(error)
  }
}

## Encode every golden acknowledgment from its semantic source with the receiver's encoder.
export proc write_acknowledgments(root: Path) -> Result[Unit, Error] {
  let corpus = json.read(root / "fixtures/v2/acks.json")?.require(Map[Any])?
  for case in corpus.get("cases")?.require(List[AckCase])? {
    guard let counts = case.ack else { continue }
    guard let frame = case.frame else { continue }
    let rejected = [wire.Rejection(seq: item.seq, code: item.code) for item in counts.rejected]
    (root / "fixtures/v2" / frame).write(wire.ack(counts.accepted, counts.duplicates, rejected)?)?
  }
}
