##! Offline release evidence validation, decision and replay for verify release.
use display
use outcome
use paths
use remote

const MAX_EVIDENCE_BYTES = 1048576
const MAX_LEDGER_BYTES = 8388608
const MAX_U64 = "18446744073709551615"

type Evidence = {policy: Map[Any], baseline: Map[Any], candidate: Map[Any], workload: Map[Any], ledger: Map[Any], observations: Map[Any], recovery: Map[Any]?, decision: Map[Any]?, hashes: Map[Str]}
type ReceiptInput = {path: Str, sha256: Str, bytes: Int}

# Validation helpers. Every failure is a usage error at the CLI boundary.
pure object_of(value: Any, allowed: List[Str], path: Str) -> Result[Map[Any], Error] {
  guard let row = value.require(Map[Any]) else { fail f"{path} is invalid" }
  for {key, value: _} in row {
    if key not in allowed { fail f"{path} has unknown field {key}" }
  }
  Ok(row)
}

pure field(row: Map[Any], key: Str, path: Str) -> Result[Any, Error] {
  if key not in row { fail f"{path}.{key} is invalid" }
  Ok(row.get(key)?)
}

pure check_id(value: Any, path: Str) -> Result[Unit, Error] {
  guard let text = value.require(Str) ?? null else { fail f"{path} is invalid" }
  fail f"{path} is invalid" unless rx"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$".matches(text)
  Ok(())
}

pure check_hash(value: Any, path: Str) -> Result[Unit, Error] {
  guard let text = value.require(Str) ?? null else { fail f"{path} is invalid" }
  fail f"{path} is invalid" unless rx"^[a-f0-9]{64}$".matches(text)
  Ok(())
}

pure check_sha_digest(value: Any, path: Str) -> Result[Unit, Error] {
  guard let text = value.require(Str) ?? null else { fail f"{path} is invalid" }
  fail f"{path} is invalid" unless rx"^sha256:[a-f0-9]{64}$".matches(text)
  Ok(())
}

pure check_bool(value: Any, path: Str) -> Result[Unit, Error] {
  if value.require(Bool) is Err(_) { fail f"{path} is invalid" }
  Ok(())
}

pure integer_value(value: Any, path: Str) -> Result[Int, Error] {
  if let Ok(integer) = value.require(Int) {
    fail f"{path} is invalid" if integer < 0 or integer > 9007199254740991
    return Ok(integer)
  }
  guard let decimal = value.require(Float) else { fail f"{path} is invalid" }
  fail f"{path} is invalid" if decimal < 0.0 or decimal > 9007199254740991.0
  let result = decimal.floor()?
  fail f"{path} is invalid" if result.float() != decimal
  Ok(result)
}

pure check_count(value: Any, path: Str) -> Result[Int, Error] {
  integer_value(value, path)
}

pure check_nullable_count(value: Any, path: Str) -> Result[Unit, Error] {
  if value == null { return Ok(()) }
  let _ = integer_value(value, path)?
  Ok(())
}

pure check_num(value: Any, path: Str) -> Result[Float, Error] {
  if let Ok(integer) = value.require(Int) {
    fail f"{path} is invalid" if integer < 0
    return Ok(integer.float())
  }
  guard let decimal = value.require(Float) else { fail f"{path} is invalid" }
  fail f"{path} is invalid" if decimal < 0.0 or decimal - decimal != 0.0
  Ok(decimal)
}

pure check_nullable_num(value: Any, path: Str) -> Result[Unit, Error] {
  if value == null { return Ok(()) }
  let _ = check_num(value, path)?
  Ok(())
}

pure check_u64(value: Any, path: Str) -> Result[Unit, Error] {
  guard let text = value.require(Str) ?? null else { fail f"{path} is invalid" }
  if !rx"^(0|[1-9][0-9]*)$".matches(text) { fail f"{path} is invalid" }
  if text.byte_len() > 20 { fail f"{path} is invalid" }
  if text.byte_len() == 20 and text > MAX_U64 { fail f"{path} is invalid" }
  Ok(())
}

pure check_enum(value: Any, allowed: List[Any], path: Str) -> Result[Unit, Error] {
  for item in allowed {
    if item == null {
      if value == null { return Ok(()) }
    } else if let text = item.require(Str) ?? null {
      if let found = value.require(Str) ?? null { if found == text { return Ok(()) } }
    } else if let flag = item.require(Bool) ?? null {
      if let found = value.require(Bool) ?? null { if found == flag { return Ok(()) } }
    }
  }
  fail f"{path} is invalid"
}

pure array_of(value: Any, limit: Int, path: Str) -> Result[List[Any], Error] {
  guard let rows = value.require(List[Any]) ?? null else { fail f"{path} is invalid" }
  fail f"{path} is invalid" if rows.len() > limit
  Ok(rows)
}

pure map_pairs(value: Any, limit: Int, path: Str) -> Result[List[Any], Error] {
  guard let row = value.require(Map[Any]) ?? null else { fail f"{path} is invalid" }
  fail f"{path} is invalid" if row.len() > limit
  let keys: List[Any] = collect { for {key, value: _} in row { yield key } }
  Ok(keys)
}

pure validate_checkpoint(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["startedAtMs", "atMs", "accepted", "dropped", "queued"], path)?
  for key in ["startedAtMs", "atMs", "accepted", "dropped", "queued"] { let _ = check_count(field(row, key, path)?, f"{path}.{key}")? }
  Ok(())
}

pure validate_samples(value: Any, path: Str) -> Result[Unit, Error] {
  let rows = array_of(value, 4096, path)?
  for item in rows {
    let row = object_of(item, ["host", "boot", "sample"], path)?
    let _ = check_id(field(row, "host", path)?, f"{path}.host")?
    let _ = check_id(field(row, "boot", path)?, f"{path}.boot")?
    let sample = object_of(field(row, "sample", path)?, ["seq", "atMs", "monoMs", "cpuCount", "uptimeMs", "cpu"], f"{path}.sample")?
    for key in ["seq", "atMs", "monoMs", "uptimeMs"] { let _ = check_u64(field(sample, key, f"{path}.sample")?, f"{path}.sample.{key}")? }
    let _ = check_count(field(sample, "cpuCount", f"{path}.sample")?, f"{path}.sample.cpuCount")?
    let cpu = object_of(field(sample, "cpu", f"{path}.sample")?, ["user", "system", "idle", "total"], f"{path}.sample.cpu")?
    for key in ["user", "system", "idle", "total"] { let _ = check_u64(field(cpu, key, f"{path}.sample.cpu")?, f"{path}.sample.cpu.{key}")? }
  }
  Ok(())
}

pure validate_families(value: Any, path: Str) -> Result[Unit, Error] {
  guard let row = value.require(Map[Any]) ?? null else { fail f"{path} is invalid" }
  for {key, value: item} in row {
    let _ = check_id(key, path)?
    let entry = object_of(item, ["okSamples", "usable", "reason"], f"{path}.{key}")?
    let _ = check_count(field(entry, "okSamples", f"{path}.{key}")?, f"{path}.{key}.okSamples")?
    let _ = check_bool(field(entry, "usable", f"{path}.{key}")?, f"{path}.{key}.usable")?
    let _ = check_enum(field(entry, "reason", f"{path}.{key}")?, [null, "family-missing", "collector-restart", "stale", "window-open"], f"{path}.{key}.reason")?
  }
  Ok(())
}

pure validate_counts(value: Any, path: Str) -> Result[Unit, Error] {
  let keys = map_pairs(value, 256, path)?
  let row = value.require(Map[Any])?
  for key in keys {
    let name = key.require(Str)?
    let _ = check_id(name, path)?
    let _ = check_count(field(row, name, path)?, f"{path}.{name}")?
  }
  Ok(())
}

pure validate_digests(value: Any, path: Str) -> Result[Unit, Error] {
  let keys = map_pairs(value, 256, path)?
  let row = value.require(Map[Any])?
  for key in keys {
    let name = key.require(Str)?
    let _ = check_id(name, path)?
    let _ = check_sha_digest(field(row, name, path)?, f"{path}.{name}")?
  }
  Ok(())
}

pure validate_buckets(value: Any, path: Str) -> Result[Unit, Error] {
  let rows = array_of(value, 4096, path)?
  for item in rows {
    let pair = array_of(item, 2, path)?
    if pair.len() != 2 { fail f"{path} is invalid" }
    let _ = check_count(pair[0], path)?
    let _ = check_count(pair[1], path)?
  }
  Ok(())
}

pure validate_manifest(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["releaseId", "artifactDigest", "components"], path)?
  let _ = check_id(field(row, "releaseId", path)?, f"{path}.releaseId")?
  let _ = check_sha_digest(field(row, "artifactDigest", path)?, f"{path}.artifactDigest")?
  let _ = validate_digests(field(row, "components", path)?, f"{path}.components")?
  Ok(())
}

pure validate_policy(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["schema", "id", "profile", "baselineRelease", "candidateRelease", "workloadId", "workloadSha256", "requiredSources", "windows", "minimums", "maxEvidenceAgeMs", "absolute", "regression", "histogramMaxRelativeError", "recovery", "improvement"], path)?
  let _ = check_enum(field(row, "schema", path)?, ["stats-release-policy/2"], f"{path}.schema")?
  let _ = check_id(field(row, "id", path)?, f"{path}.id")?
  let profile = object_of(field(row, "profile", path)?, ["name", "definitionSha256"], f"{path}.profile")?
  let _ = check_enum(field(profile, "name", f"{path}.profile")?, ["smoke", "promotion"], f"{path}.profile.name")?
  let _ = check_hash(field(profile, "definitionSha256", f"{path}.profile")?, f"{path}.profile.definitionSha256")?
  let _ = check_id(field(row, "baselineRelease", path)?, f"{path}.baselineRelease")?
  let _ = check_id(field(row, "candidateRelease", path)?, f"{path}.candidateRelease")?
  let _ = check_id(field(row, "workloadId", path)?, f"{path}.workloadId")?
  let _ = check_hash(field(row, "workloadSha256", path)?, f"{path}.workloadSha256")?
  for item in array_of(field(row, "requiredSources", path)?, 4096, f"{path}.requiredSources")? {
    let entry = object_of(item, ["source", "producer", "families"], f"{path}.requiredSources")?
    let _ = check_id(field(entry, "source", f"{path}.requiredSources")?, f"{path}.requiredSources.source")?
    let _ = check_id(field(entry, "producer", f"{path}.requiredSources")?, f"{path}.requiredSources.producer")?
    for family in array_of(field(entry, "families", f"{path}.requiredSources")?, 4096, f"{path}.requiredSources.families")? {
      let _ = check_id(family, f"{path}.requiredSources.families")?
    }
  }
  let windows = object_of(field(row, "windows", path)?, ["warmupMs", "measureMs", "startMs"], f"{path}.windows")?
  for key in ["warmupMs", "measureMs", "startMs"] { let _ = check_count(field(windows, key, f"{path}.windows")?, f"{path}.windows.{key}")? }
  let minimums = object_of(field(row, "minimums", path)?, ["measureMs", "requests"], f"{path}.minimums")?
  for key in ["measureMs", "requests"] { let _ = check_count(field(minimums, key, f"{path}.minimums")?, f"{path}.minimums.{key}")? }
  let _ = check_count(field(row, "maxEvidenceAgeMs", path)?, f"{path}.maxEvidenceAgeMs")?
  let absolute = object_of(field(row, "absolute", path)?, ["maxErrorShare", "p95Ms", "p99Ms", "maxLostWrites", "maxHistoryMismatches", "maxCpuSecondsPerKRequests", "maxMemoryPeakBytes", "maxRestarts"], f"{path}.absolute")?
  let _ = check_num(field(absolute, "maxErrorShare", f"{path}.absolute")?, f"{path}.absolute.maxErrorShare")?
  let _ = check_num(field(absolute, "p95Ms", f"{path}.absolute")?, f"{path}.absolute.p95Ms")?
  let _ = check_num(field(absolute, "p99Ms", f"{path}.absolute")?, f"{path}.absolute.p99Ms")?
  for key in ["maxLostWrites", "maxHistoryMismatches", "maxMemoryPeakBytes", "maxRestarts"] { let _ = check_count(field(absolute, key, f"{path}.absolute")?, f"{path}.absolute.{key}")? }
  let _ = check_num(field(absolute, "maxCpuSecondsPerKRequests", f"{path}.absolute")?, f"{path}.absolute.maxCpuSecondsPerKRequests")?
  let regression = object_of(field(row, "regression", path)?, ["latency", "maxCpuRelativeIncreasePercent", "maxMemoryRelativeIncreasePercent"], f"{path}.regression")?
  let latency = object_of(field(regression, "latency", f"{path}.regression")?, ["maxRelativeIncreasePercent", "absoluteFloorMs"], f"{path}.regression.latency")?
  let _ = check_num(field(latency, "maxRelativeIncreasePercent", f"{path}.regression.latency")?, f"{path}.regression.latency.maxRelativeIncreasePercent")?
  let _ = check_num(field(latency, "absoluteFloorMs", f"{path}.regression.latency")?, f"{path}.regression.latency.absoluteFloorMs")?
  let _ = check_num(field(regression, "maxCpuRelativeIncreasePercent", f"{path}.regression")?, f"{path}.regression.maxCpuRelativeIncreasePercent")?
  let _ = check_num(field(regression, "maxMemoryRelativeIncreasePercent", f"{path}.regression")?, f"{path}.regression.maxMemoryRelativeIncreasePercent")?
  let _ = check_num(field(row, "histogramMaxRelativeError", path)?, f"{path}.histogramMaxRelativeError")?
  let recovery = object_of(field(row, "recovery", path)?, ["required", "method"], f"{path}.recovery")?
  let _ = check_enum(field(recovery, "required", f"{path}.recovery")?, [true], f"{path}.recovery.required")?
  let _ = check_id(field(recovery, "method", f"{path}.recovery")?, f"{path}.recovery.method")?
  if "improvement" in row {
    let improvement = object_of(field(row, "improvement", path)?, ["metric", "direction", "minChangePercent"], f"{path}.improvement")?
    let _ = check_enum(field(improvement, "metric", f"{path}.improvement")?, ["p95Ms", "p99Ms", "cpuSeconds", "memoryPeakBytes", "errorShare"], f"{path}.improvement.metric")?
    let _ = check_enum(field(improvement, "direction", f"{path}.improvement")?, ["increase", "decrease"], f"{path}.improvement.direction")?
    let _ = check_num(field(improvement, "minChangePercent", f"{path}.improvement")?, f"{path}.improvement.minChangePercent")?
  }
  Ok(())
}

pure validate_workload(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["id", "corpusSha256", "seed", "requestMix", "concurrency", "payloadSizes"], path)?
  let _ = check_id(field(row, "id", path)?, f"{path}.id")?
  let _ = check_hash(field(row, "corpusSha256", path)?, f"{path}.corpusSha256")?
  let _ = check_count(field(row, "seed", path)?, f"{path}.seed")?
  let _ = validate_counts(field(row, "requestMix", path)?, f"{path}.requestMix")?
  let _ = check_count(field(row, "concurrency", path)?, f"{path}.concurrency")?
  for size in array_of(field(row, "payloadSizes", path)?, 4096, f"{path}.payloadSizes")? { let _ = check_count(size, f"{path}.payloadSizes")? }
  Ok(())
}

pure validate_cohort(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["releaseId", "workloadId", "attempted", "succeeded", "failures", "bodyMismatches", "acknowledgedWrites", "readbackVerified", "lostWrites", "duplicateMismatches", "history", "histogram", "windowStartMs", "windowEndMs", "truncated"], path)?
  let _ = check_id(field(row, "releaseId", path)?, f"{path}.releaseId")?
  let _ = check_id(field(row, "workloadId", path)?, f"{path}.workloadId")?
  for key in ["attempted", "succeeded", "bodyMismatches", "acknowledgedWrites", "readbackVerified", "lostWrites", "duplicateMismatches", "windowStartMs", "windowEndMs"] {
    let _ = check_count(field(row, key, path)?, f"{path}.{key}")?
  }
  let _ = validate_counts(field(row, "failures", path)?, f"{path}.failures")?
  let history = object_of(field(row, "history", path)?, ["samples", "phases"], f"{path}.history")?
  let _ = validate_samples(field(history, "samples", f"{path}.history")?, f"{path}.history.samples")?
  for item in array_of(field(history, "phases", f"{path}.history")?, 4096, f"{path}.history.phases")? {
    let phase = object_of(item, ["phase", "expected", "verified", "missing", "mismatched"], f"{path}.history.phases")?
    let _ = check_id(field(phase, "phase", f"{path}.history.phases")?, f"{path}.history.phases.phase")?
    for key in ["expected", "verified", "missing", "mismatched"] { let _ = check_count(field(phase, key, f"{path}.history.phases")?, f"{path}.history.phases.{key}")? }
  }
  let histogram = object_of(field(row, "histogram", path)?, ["relativeError", "buckets"], f"{path}.histogram")?
  let _ = check_num(field(histogram, "relativeError", f"{path}.histogram")?, f"{path}.histogram.relativeError")?
  let _ = validate_buckets(field(histogram, "buckets", f"{path}.histogram")?, f"{path}.histogram.buckets")?
  let _ = check_bool(field(row, "truncated", path)?, f"{path}.truncated")?
  Ok(())
}

pure validate_ledger(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["schema", "baseline", "candidate"], path)?
  let _ = check_enum(field(row, "schema", path)?, ["stats-release-evidence/1"], f"{path}.schema")?
  let _ = validate_cohort(field(row, "baseline", path)?, f"{path}.baseline")?
  let _ = validate_cohort(field(row, "candidate", path)?, f"{path}.candidate")?
  Ok(())
}

pure validate_source(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["source", "producer", "releaseId", "lastSeenMs", "sequenceStart", "sequenceEnd", "received", "families"], path)?
  let _ = check_id(field(row, "source", path)?, f"{path}.source")?
  let _ = check_id(field(row, "producer", path)?, f"{path}.producer")?
  let _ = check_id(field(row, "releaseId", path)?, f"{path}.releaseId")?
  let _ = check_count(field(row, "lastSeenMs", path)?, f"{path}.lastSeenMs")?
  let _ = validate_checkpoint(field(row, "sequenceStart", path)?, f"{path}.sequenceStart")?
  let _ = validate_checkpoint(field(row, "sequenceEnd", path)?, f"{path}.sequenceEnd")?
  let _ = check_count(field(row, "received", path)?, f"{path}.received")?
  if "families" in row { let _ = validate_families(field(row, "families", path)?, f"{path}.families")? }
  Ok(())
}

pure validate_observation(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["observer", "sources", "truncated", "hostConfounded", "resources"], path)?
  let observer = object_of(field(row, "observer", path)?, ["status", "checkedAtMs"], f"{path}.observer")?
  let _ = check_enum(field(observer, "status", f"{path}.observer")?, ["ok", "failed"], f"{path}.observer.status")?
  let _ = check_count(field(observer, "checkedAtMs", f"{path}.observer")?, f"{path}.observer.checkedAtMs")?
  for item in array_of(field(row, "sources", path)?, 4096, f"{path}.sources")? { let _ = validate_source(item, f"{path}.sources")? }
  let _ = check_bool(field(row, "truncated", path)?, f"{path}.truncated")?
  let _ = check_bool(field(row, "hostConfounded", path)?, f"{path}.hostConfounded")?
  let resources = object_of(field(row, "resources", path)?, ["cpuSeconds", "memoryPeakBytes", "restarts"], f"{path}.resources")?
  let _ = check_nullable_num(field(resources, "cpuSeconds", f"{path}.resources")?, f"{path}.resources.cpuSeconds")?
  let _ = check_nullable_count(field(resources, "memoryPeakBytes", f"{path}.resources")?, f"{path}.resources.memoryPeakBytes")?
  let _ = check_nullable_count(field(resources, "restarts", f"{path}.resources")?, f"{path}.resources.restarts")?
  Ok(())
}

pure validate_observations(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["schema", "baseline", "candidate"], path)?
  let _ = check_enum(field(row, "schema", path)?, ["stats-release-evidence/1"], f"{path}.schema")?
  let _ = validate_observation(field(row, "baseline", path)?, f"{path}.baseline")?
  let _ = validate_observation(field(row, "candidate", path)?, f"{path}.candidate")?
  Ok(())
}

pure validate_recovery(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["method", "verifiedAtMs", "previousRelease", "readbackVerified"], path)?
  let _ = check_id(field(row, "method", path)?, f"{path}.method")?
  let _ = check_count(field(row, "verifiedAtMs", path)?, f"{path}.verifiedAtMs")?
  let _ = check_id(field(row, "previousRelease", path)?, f"{path}.previousRelease")?
  let _ = check_bool(field(row, "readbackVerified", path)?, f"{path}.readbackVerified")?
  Ok(())
}

pure validate_decision(value: Any, path: Str) -> Result[Unit, Error] {
  let row = object_of(value, ["evaluatedAtMs", "verdict", "reasonCodes"], path)?
  let _ = check_count(field(row, "evaluatedAtMs", path)?, f"{path}.evaluatedAtMs")?
  let _ = check_enum(field(row, "verdict", path)?, ["pass", "reject", "pending", "inconclusive"], f"{path}.verdict")?
  for item in array_of(field(row, "reasonCodes", path)?, 4096, f"{path}.reasonCodes")? { let _ = check_id(item, f"{path}.reasonCodes")? }
  Ok(())
}

proc read_evidence_file(path: Path, name: Str, replay: Bool) -> Result[Any, Error] {
  let shown = f"{path}"
  let inspected = fs.stat(path, follow_symlinks: false)
  if inspected is Err(_) {
    var missing = false
    match inspected {
      Err(problem) => { missing = problem is NotFound }
      Ok(_) => {}
    }
    if missing and (name == "recovery.json" or (name == "decision.json" and !replay)) { return Ok({missing: true}) }
    return Err(remote.usage(f"cannot open {shown}"))
  }
  if inspected is Err(_) { return Err(remote.usage(f"cannot open {shown}")) }
  let info = inspected?
  if info.kind == "symlink" { return Err(remote.usage(f"cannot open {shown}")) }
  let limit = if name == "ledger.json" { MAX_LEDGER_BYTES } else { MAX_EVIDENCE_BYTES }
  if info.kind != "file" or info.size > limit {
    return Err(remote.usage(f"{shown} must be a regular file of at most {limit} bytes"))
  }
  let raw = match path.read_bytes() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(f"cannot open {shown}")) }
  }
  if raw.len() > limit { return Err(remote.usage(f"{shown} is too large")) }
  let digest = raw.sha256().hex()
  let text = match raw.utf8() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage(f"{shown} is not valid JSON")) }
  }
  let decoded = json.decode(text)
  if decoded is Err(_) { return Err(remote.usage(f"{shown} is not valid JSON")) }
  let value = decoded?
  let checked = match name {
    "policy.json" => validate_policy(value, name),
    "baseline.manifest.json" | "candidate.manifest.json" => validate_manifest(value, name),
    "workload.json" => validate_workload(value, name),
    "ledger.json" => validate_ledger(value, name),
    "observations.json" => validate_observations(value, name),
    "recovery.json" => validate_recovery(value, name),
    else => validate_decision(value, name),
  }
  match checked {
    Ok(_) => Ok({present: true, value: value, sha256: digest})
    Err(problem) => Err(remote.usage(problem.message))
  }
}

proc read_release_evidence(directory: Str, replay: Bool) -> Result[Evidence, Error] {
  let root = paths.resolve(directory)?
  let root_shown = root.display()
  let listing = fs.children(root)
  if listing is Err(_) { return Err(remote.usage(f"cannot read evidence directory {root_shown}")) }
  let entries = listing?
  let names = ["policy.json", "baseline.manifest.json", "candidate.manifest.json", "workload.json", "ledger.json", "observations.json", "recovery.json", "decision.json"]
  for entry in entries {
    if entry.kind != "file" or entry.name not in names { return Err(remote.usage(f"unexpected evidence file {entry.name}")) }
  }
  var hashes: Map[Str] = {}
  var values: Map[Any] = {}
  for name in names {
    let path = root / Path(name)
    let read = read_evidence_file(path, name, replay)?
    let row = read.require(Map[Any])?
    if "present" in row and (row.get("present")?.require(Bool)? ?? false) {
      hashes = hashes.set(name, row.get("sha256")?.require(Str)?)
      values = values.set(name, row.get("value")?)
    }
  }
  let recovery_value: Any = if "recovery.json" in values { values.get("recovery.json")? } else { null }
  let decision_value: Any = if "decision.json" in values { values.get("decision.json")? } else { null }
  let evidence = Evidence(
    policy: values.get("policy.json")?.require(Map[Any])?,
    baseline: values.get("baseline.manifest.json")?.require(Map[Any])?,
    candidate: values.get("candidate.manifest.json")?.require(Map[Any])?,
    workload: values.get("workload.json")?.require(Map[Any])?,
    ledger: values.get("ledger.json")?.require(Map[Any])?,
    observations: values.get("observations.json")?.require(Map[Any])?,
    recovery: if recovery_value == null { null } else { recovery_value.require(Map[Any])? },
    decision: if decision_value == null { null } else { decision_value.require(Map[Any])? },
    hashes: hashes,
  )
  Ok(evidence)
}

pure side_of(mapping: Map[Any], side: Str) -> Map[Any] {
  mapping.get(side)?.require(Map[Any])? ?? {}
}

pure number_of(value: Any) -> Float? {
  if value == null { return null }
  if let Ok(integer) = value.require(Int) { return integer.float() }
  if let Ok(decimal) = value.require(Float) { return decimal }
  null
}

pure reason_entry(gate: Str, status: Str, code: Str, message: Str) -> Map[Any] {
  {gate: gate, status: status, code: code, message: message}
}

pure status_rank(status: Str) -> Int {
  match status { "pass" => 0, "pending" => 1, "inconclusive" => 2, "reject" => 3, else => 0 }
}

pure compute_gates(reasons: List[Map[Any]]) -> Map[Any] {
  var gates: Map[Any] = {correctness: "pass", durability: "pass", identity: "pass", delivery: "pass", evidence: "pass", limits: "pass", recovery: "pass"}
  for reason in reasons {
    let gate = reason.get("gate")?.require(Str)? ?? ""
    let status = reason.get("status")?.require(Str)? ?? "pass"
    let current = gates.get(gate)?.require(Str)? ?? "pass"
    if status_rank(status) > status_rank(current) { gates = gates.set(gate, status) }
  }
  gates
}

pure verdict_of(gates: Map[Any]) -> Str {
  var verdict = "pass"
  for {key: _, value: gate_status} in gates {
    let status = gate_status.require(Str)? ?? "pass"
    if status_rank(status) > status_rank(verdict) { verdict = status }
  }
  verdict
}

proc percentile_of(ledger: Map[Any], policy: Map[Any], side: Str, fraction: Float) -> Result[Float, Error] {
  let l = side_of(ledger, side)
  let histogram = l.get("histogram")?.require(Map[Any])?
  let buckets = histogram.get("buckets")?.require(List[Any])?
  var total = 0
  var previous = -1
  for raw in buckets {
    let pair = raw.require(List[Any])?
    let bound = pair[0].require(Int)?
    let count = pair[1].require(Int)?
    if bound <= previous or count == 0 { return Ok(-1.0) }
    previous = bound
    total += count
  }
  if total > 9007199254740991 or total != (l.get("attempted")?.require(Int)? ?? -1) or total == 0 { return Ok(-1.0) }
  let relative = number_of(histogram.get("relativeError")?) ?? 0.0
  if relative > (number_of(policy.get("histogramMaxRelativeError")?) ?? 0.0) or relative >= 1.0 { return Ok(-1.0) }
  let target = (total.float() * fraction).ceil()?
  var seen = 0
  for raw in buckets {
    let pair = raw.require(List[Any])?
    let bound = pair[0].require(Int)?
    let count = pair[1].require(Int)?
    seen += count
    if seen >= target { return Ok(bound.float() / 1000.0) }
  }
  Ok(-1.0)
}

pure relative_exceeded(before: Float, after: Float, limit: Float) -> Bool {
  after > before and (before == 0.0 or (after - before) / before * 100.0 > limit)
}

proc coverage_for(observations: Map[Any], required_sources: List[Map[Any]], start: Int, end: Int, side: Str) -> Result[Map[Any], Error] {
  let sources_map = side_of(observations, side)
  let sources = sources_map.get("sources")?.require(List[Map[Any]])?
  let missing: List[Map[Any]] = collect {
    for required in required_sources {
      let source_name = required.get("source")?.require(Str)?
      let producer = required.get("producer")?.require(Str)?
      var found = false
      for source in sources {
        if (source.get("source") ?? null) == source_name and (source.get("producer") ?? null) == producer { found = true }
      }
      yield {source: source_name, producer: producer} when !found
    }
  }
  let state = if missing.is_empty() { "sufficient" } else { "insufficient" }
  Ok({state: state, expected: required_sources.len(), reported: required_sources.len() - missing.len(), missing: missing, fromMs: start, toMs: end})
}

proc decide_release(evidence: Evidence, now_ms: Int) -> Result[Map[Any], Error] {
  let policy = evidence.policy
  let ledger = evidence.ledger
  let observations = evidence.observations
  var reasons: List[Map[Any]] = []
  let windows = policy.get("windows")?.require(Map[Any])?
  let start_ms = windows.get("startMs")?.require(Int)?
  let warmup_ms = windows.get("warmupMs")?.require(Int)?
  let measure_ms = windows.get("measureMs")?.require(Int)?
  let start = start_ms + warmup_ms
  let end = start + measure_ms
  let minimums = policy.get("minimums")?.require(Map[Any])?
  let absolute = policy.get("absolute")?.require(Map[Any])?
  let required_sources = policy.get("requiredSources")?.require(List[Map[Any]])?
  if end < 0 or end > 9007199254740991 or measure_ms == 0 or (minimums.get("requests")?.require(Int)? ?? 0) == 0 or (minimums.get("measureMs")?.require(Int)? ?? 0) == 0 or required_sources.is_empty() or (number_of(absolute.get("maxErrorShare")?) ?? 0.0) > 1.0 or (number_of(policy.get("histogramMaxRelativeError")?) ?? 0.0) >= 1.0 {
    reasons += [reason_entry("evidence", "inconclusive", "invalid-policy", "policy requires a bounded measurement window, requests and sources")]
  }
  if now_ms < end { reasons += [reason_entry("evidence", "pending", "window-open", "measurement window has not ended")] }
  let baseline_release = policy.get("baselineRelease")?.require(Str)?
  let candidate_release = policy.get("candidateRelease")?.require(Str)?
  let workload_id = policy.get("workloadId")?.require(Str)?
  let workload_sha = policy.get("workloadSha256")?.require(Str)?
  let baseline_manifest = evidence.baseline
  let candidate_manifest = evidence.candidate
  let workload = evidence.workload
  let workload_hash = evidence.hashes.get("workload.json") ?? ""
  if baseline_release != baseline_manifest.get("releaseId")?.require(Str)? or candidate_release != candidate_manifest.get("releaseId")?.require(Str)? or baseline_release == candidate_release or workload_id != workload.get("id")?.require(Str)? or workload_sha != workload_hash {
    reasons += [reason_entry("identity", "inconclusive", "policy-identity", "policy and bundle identities do not agree")]
  }
  let policy_sufficient = reasons.is_empty()
  var sufficient: Map[Any] = {baseline: policy_sufficient, candidate: policy_sufficient}
  var metrics: Map[Any] = {baseline: {}, candidate: {}}
  for side in ["baseline", "candidate"] {
    let reason_start = reasons.len()
    let l = side_of(ledger, side)
    let o = side_of(observations, side)
    let manifest = if side == "candidate" { evidence.candidate } else { evidence.baseline }
    let manifest_id = manifest.get("releaseId")?.require(Str)?
    let defect = if side == "candidate" { "reject" } else { "inconclusive" }
    let sources = o.get("sources")?.require(List[Map[Any]])?
    var mismatch = (l.get("releaseId") ?? null) != manifest_id or (l.get("workloadId") ?? null) != workload_id
    for source in sources { if (source.get("releaseId") ?? null) != manifest_id { mismatch = true } }
    if mismatch { reasons += [reason_entry("identity", defect, "mixed-release", f"{side} contains a mismatched release or workload")] }
    let window_start = l.get("windowStartMs")?.require(Int)?
    let window_end = l.get("windowEndMs")?.require(Int)?
    if window_start != start or window_end != end {
      reasons += [reason_entry("identity", "inconclusive", "window-mismatch", f"{side} ledger does not match the policy window")]
    }
    let attempted = l.get("attempted")?.require(Int)?
    if attempted < (minimums.get("requests")?.require(Int)? ?? 0) {
      let status = if now_ms < end { "pending" } else { "inconclusive" }
      reasons += [reason_entry("evidence", status, "requests-insufficient", f"{side} has too few requests")]
    }
    if window_end - window_start < (minimums.get("measureMs")?.require(Int)? ?? 0) {
      let status = if now_ms < end { "pending" } else { "inconclusive" }
      reasons += [reason_entry("evidence", status, "duration-insufficient", f"{side} measurement is too short")]
    }
    let resources = o.get("resources")?.require(Map[Any])?
    let cpu_seconds = number_of(resources.get("cpuSeconds")?)
    let memory_peak = number_of(resources.get("memoryPeakBytes")?)
    let restarts = number_of(resources.get("restarts")?)
    if cpu_seconds == null or memory_peak == null or restarts == null {
      reasons += [reason_entry("evidence", "inconclusive", "resources-missing", f"{side} resources are unavailable")]
    }
    let history = l.get("history")?.require(Map[Any])?
    let samples = history.get("samples")?.require(List[Map[Any]])?
    let phases = history.get("phases")?.require(List[Map[Any]])?
    var has_before = false
    var has_after = false
    var bad_expected = false
    for phase in phases {
      if (phase.get("phase") ?? null) == "before" { has_before = true }
      if (phase.get("phase") ?? null) == "after" { has_after = true }
      if (phase.get("expected")?.require(Int)? ?? -1) != samples.len() { bad_expected = true }
    }
    if !has_before or !has_after or bad_expected or samples.is_empty() {
      reasons += [reason_entry("evidence", "inconclusive", "history-incomplete", f"{side} history phases are incomplete")]
    }
    var identities: List[Str] = []
    var duplicate_identity = false
    for sample in samples {
      let host = sample.get("host")?.require(Str)?
      let sample_row = sample.get("sample")?.require(Map[Any])?
      let at = sample_row.get("atMs")?.require(Str)?
      let key = host + "|" + at
      if key in identities { duplicate_identity = true }
      identities += [key]
    }
    if duplicate_identity {
      reasons += [reason_entry("evidence", "inconclusive", "history-incomplete", f"{side} history identities are duplicated")]
    }
    for phase in phases {
      let phase_expected = phase.get("expected")?.require(Int)?
      let verified = phase.get("verified")?.require(Int)?
      let missing = phase.get("missing")?.require(Int)?
      let mismatched = phase.get("mismatched")?.require(Int)?
      if phase_expected != verified + missing + mismatched {
        reasons += [reason_entry("evidence", "inconclusive", "history-incomplete", f"{side} history counts are inconsistent")]
      }
      if missing + mismatched > 0 {
        let phase_name = phase.get("phase")?.require(Str)?
        reasons += [reason_entry("durability", "reject", "history-mismatch", f"{side} {phase_name} history differs")]
      }
    }
    if (l.get("truncated")?.require(Bool)? or (o.get("truncated")?.require(Bool)?)) {
      reasons += [reason_entry("evidence", "inconclusive", "truncated", f"{side} evidence is truncated")]
    }
    let observer = o.get("observer")?.require(Map[Any])?
    if (observer.get("status") ?? null) != "ok" {
      reasons += [reason_entry("evidence", "inconclusive", "observer-failed", f"{side} observer failed")]
    }
    if o.get("hostConfounded")?.require(Bool)? {
      reasons += [reason_entry("evidence", "inconclusive", "host-confounded", f"{side} host load is confounded")]
    }
    let checked_at = observer.get("checkedAtMs")?.require(Int)?
    let max_age = policy.get("maxEvidenceAgeMs")?.require(Int)?
    if checked_at > now_ms or now_ms - checked_at > max_age {
      reasons += [reason_entry("evidence", "inconclusive", "stale-evidence", f"{side} observer evidence is stale or in the future")]
    }
    let failures_map = l.get("failures")?.require(Map[Any])?
    var failures = 0
    for {key: _, value: count} in failures_map { failures += count.require(Int)? }
    let succeeded = l.get("succeeded")?.require(Int)?
    let body_mismatches = l.get("bodyMismatches")?.require(Int)?
    let acknowledged = l.get("acknowledgedWrites")?.require(Int)?
    let readback = l.get("readbackVerified")?.require(Int)?
    let lost = l.get("lostWrites")?.require(Int)?
    if failures > 9007199254740991 or succeeded + failures != attempted or body_mismatches > succeeded or readback > acknowledged or lost > acknowledged {
      reasons += [reason_entry("correctness", "inconclusive", "ledger-inconsistent", f"{side} ledger counts are inconsistent")]
    }
    if body_mismatches > 0 {
      reasons += [reason_entry("correctness", defect, "body-mismatch", f"{side} returned incorrect response bodies")]
    }
    if readback + lost != acknowledged {
      reasons += [reason_entry("durability", "inconclusive", "readback-incomplete", f"{side} acknowledged writes lack readback")]
    }
    let lost_limit = if side == "candidate" { absolute.get("maxLostWrites")?.require(Int)? ?? 0 } else { 0 }
    if lost > lost_limit {
      reasons += [reason_entry("durability", defect, "lost-writes", f"{side} lost acknowledged writes")]
    }
    if (l.get("duplicateMismatches")?.require(Int)? ?? 0) > 0 {
      reasons += [reason_entry("durability", defect, "duplicate-mismatch", f"{side} duplicate writes differed")]
    }
    var seen_sources: List[Str] = []
    for source in sources {
      let source_name = source.get("source")?.require(Str)?
      let producer = source.get("producer")?.require(Str)?
      let key = source_name + "|" + producer
      if key in seen_sources {
        reasons += [reason_entry("delivery", "inconclusive", "duplicate-source", f"{side} has duplicate source records")]
      }
      seen_sources += [key]
      let last_seen = source.get("lastSeenMs")?.require(Int)?
      if last_seen > now_ms or now_ms - last_seen > max_age {
        reasons += [reason_entry("evidence", "inconclusive", "stale-evidence", f"{side} source {source_name}/{producer} is stale or in the future")]
      }
      let first = source.get("sequenceStart")?.require(Map[Any])?
      let last = source.get("sequenceEnd")?.require(Map[Any])?
      let first_started = first.get("startedAtMs")?.require(Int)?
      let last_started = last.get("startedAtMs")?.require(Int)?
      let first_at = first.get("atMs")?.require(Int)?
      let last_at = last.get("atMs")?.require(Int)?
      let first_accepted = first.get("accepted")?.require(Int)?
      let last_accepted = last.get("accepted")?.require(Int)?
      let first_dropped = first.get("dropped")?.require(Int)?
      let last_dropped = last.get("dropped")?.require(Int)?
      let first_queued = first.get("queued")?.require(Int)?
      let last_queued = last.get("queued")?.require(Int)?
      let received = source.get("received")?.require(Int)?
      if first_started != last_started or first_at > start or last_at < first_at or last_at > last_seen or last_seen > checked_at or last_accepted < first_accepted or received != last_accepted - first_accepted or last_dropped != first_dropped or first_queued != 0 or last_queued != 0 {
        reasons += [reason_entry("delivery", "inconclusive", "delivery-incomplete", f"{side} source {source_name}/{producer} does not prove complete delivery")]
      }
      if last_at < end {
        let status = if now_ms < end { "pending" } else { "inconclusive" }
        reasons += [reason_entry("delivery", status, "delivery-window", f"{side} source {source_name}/{producer} has not covered the window")]
      }
    }
    for required in required_sources {
      let required_source = required.get("source")?.require(Str)?
      let required_producer = required.get("producer")?.require(Str)?
      var found: Map[Any]? = null
      for source in sources {
        if (source.get("source") ?? null) == required_source and (source.get("producer") ?? null) == required_producer { found = source }
      }
      if found == null {
        let status = if now_ms < end { "pending" } else { "inconclusive" }
        reasons += [reason_entry("delivery", status, "source-missing", f"{side} source {required_source}/{required_producer} did not report")]
      } else {
        let selected = found ?? {}
        var families: Map[Any] = {}
        if "families" in selected { families = selected.get("families")?.require(Map[Any])? }
        for family_name in required.get("families")?.require(List[Str])? {
          let raw_family = families.get(family_name) ?? null
          var usable = false
          var ok_samples = 0
          var reason: Str? = null
          var present = false
          if raw_family != null {
            let family = raw_family.require(Map[Any])?
            present = true
            usable = family.get("usable")?.require(Bool)?
            ok_samples = family.get("okSamples")?.require(Int)?
            let raw_reason = family.get("reason")?
            if raw_reason != null { reason = raw_reason.require(Str)? }
          }
          if !present or !usable or ok_samples == 0 or reason != null {
            let status = if now_ms < end and (!present or reason == "window-open") { "pending" } else { "inconclusive" }
            let code = reason ?? "family-missing"
            reasons += [reason_entry("delivery", status, code, f"{side} source {required_source} family {family_name} is unusable")]
          }
        }
      }
    }
    let p95_value = percentile_of(ledger, policy, side, 0.95)?
    let p99_value = percentile_of(ledger, policy, side, 0.99)?
    let p95: Float? = if p95_value < 0.0 { null } else { p95_value }
    let p99: Float? = if p99_value < 0.0 { null } else { p99_value }
    if p95 == null or p99 == null {
      let status = if now_ms < end and attempted < (minimums.get("requests")?.require(Int)? ?? 0) { "pending" } else { "inconclusive" }
      reasons += [reason_entry("limits", status, "histogram-unusable", f"{side} histogram is incomplete or too coarse")]
    }
    let error_share: Float? = if attempted == 0 { null } else { (failures + body_mismatches).float() / attempted.float() }
    let cpu_per_k: Float? = if cpu_seconds == null or attempted == 0 { null } else { (cpu_seconds ?? 0.0) * 1000.0 / attempted.float() }
    let side_metrics: Map[Any] = {p95Ms: p95, p99Ms: p99, cpuSeconds: cpu_seconds, cpuPerK: cpu_per_k, memoryPeakBytes: memory_peak, errorShare: error_share}
    metrics = metrics.set(side, side_metrics)
    sufficient = sufficient.set(side, policy_sufficient and reasons.len() == reason_start)
    if side == "candidate" {
      if error_share != null and (error_share ?? 0.0) > (number_of(absolute.get("maxErrorShare")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "error-share", "candidate error share exceeded its limit")]
      }
      if p95 != null and (p95 ?? 0.0) > (number_of(absolute.get("p95Ms")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "latency-p95", "candidate p95 exceeded its absolute limit")]
      }
      if p99 != null and (p99 ?? 0.0) > (number_of(absolute.get("p99Ms")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "latency-p99", "candidate p99 exceeded its absolute limit")]
      }
      if cpu_per_k != null and (cpu_per_k ?? 0.0) > (number_of(absolute.get("maxCpuSecondsPerKRequests")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "cpu-limit", "candidate CPU exceeded its absolute limit")]
      }
      if memory_peak != null and (memory_peak ?? 0.0) > (number_of(absolute.get("maxMemoryPeakBytes")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "memory-limit", "candidate memory exceeded its absolute limit")]
      }
      if restarts != null and (restarts ?? 0.0) > (number_of(absolute.get("maxRestarts")?) ?? 0.0) {
        reasons += [reason_entry("limits", "reject", "restarts", "candidate restarts exceeded the limit")]
      }
    }
  }
  let regression = policy.get("regression")?.require(Map[Any])?
  let baseline_metrics = metrics.get("baseline")?.require(Map[Any])?
  let candidate_metrics = metrics.get("candidate")?.require(Map[Any])?
  let both_sufficient = (sufficient.get("baseline")?.require(Bool)? ?? false) and (sufficient.get("candidate")?.require(Bool)? ?? false)
  for name in ["p95Ms", "p99Ms"] {
    let before = number_of(baseline_metrics.get(name)?)
    let after = number_of(candidate_metrics.get(name)?)
    let latency = regression.get("latency")?.require(Map[Any])?
    let limit = number_of(latency.get("maxRelativeIncreasePercent")?) ?? 0.0
    let floor = number_of(latency.get("absoluteFloorMs")?) ?? 0.0
    if both_sufficient and before != null and after != null and relative_exceeded(before ?? 0.0, after ?? 0.0, limit) and (after ?? 0.0) - (before ?? 0.0) > floor {
      let code = "latency-" + name[..3]
      reasons += [reason_entry("limits", "reject", code, f"candidate {name} exceeded the latency limit")]
    }
  }
  for item in [["cpuPerK", "maxCpuRelativeIncreasePercent", "cpu-regression"], ["memoryPeakBytes", "maxMemoryRelativeIncreasePercent", "memory-regression"]] {
    let name = item[0].require(Str)?
    let before = number_of(baseline_metrics.get(name)?)
    let after = number_of(candidate_metrics.get(name)?)
    let limit_key = item[1].require(Str)?
    let limit = number_of(regression.get(limit_key)?) ?? 0.0
    if both_sufficient and before != null and after != null and relative_exceeded(before ?? 0.0, after ?? 0.0, limit) {
      let code = item[2].require(Str)?
      reasons += [reason_entry("limits", "reject", code, f"candidate {name} exceeded the relative limit")]
    }
  }
  let recovery = evidence.recovery
  var recovery_ok = false
  if let recovery_value = recovery {
    let method = recovery_value.get("method")?.require(Str)?
    let policy_recovery = policy.get("recovery")?.require(Map[Any])?
    let verified_at = recovery_value.get("verifiedAtMs")?.require(Int)?
    let previous = recovery_value.get("previousRelease")?.require(Str)?
    let readback = recovery_value.get("readbackVerified")?.require(Bool)?
    let max_age = policy.get("maxEvidenceAgeMs")?.require(Int)?
    recovery_ok = readback and method == policy_recovery.get("method")?.require(Str)? and previous == baseline_release and verified_at <= now_ms and now_ms - verified_at <= max_age
  }
  if !recovery_ok {
    reasons += [reason_entry("recovery", "inconclusive", "recovery-unverified", "recovery of the previous release is not verified with fresh evidence")]
  }
  let current_gates = compute_gates(reasons)
  var improvement = "not-claimed"
  if "improvement" in policy {
    let raw_improvement = policy.get("improvement")?
    let spec = raw_improvement.require(Map[Any])?
    let metric_name = spec.get("metric")?.require(Str)?
    let before = number_of(baseline_metrics.get(metric_name)?)
    let after = number_of(candidate_metrics.get(metric_name)?)
    let evidence_gate = current_gates.get("evidence")?.require(Str)?
    let delivery_gate = current_gates.get("delivery")?.require(Str)?
    let identity_gate = current_gates.get("identity")?.require(Str)?
    let limits_gate = current_gates.get("limits")?.require(Str)?
    if before == null or after == null or (before ?? 0.0) == 0.0 or evidence_gate != "pass" or delivery_gate != "pass" or identity_gate != "pass" or limits_gate == "inconclusive" {
      improvement = "insufficient-data"
    } else {
      let direction = spec.get("direction")?.require(Str)?
      let sign = if direction == "increase" { 1.0 } else { -1.0 }
      let change = ((after ?? 0.0) - (before ?? 0.0)) / (before ?? 1.0) * 100.0 * sign
      let minimum = number_of(spec.get("minChangePercent")?) ?? 0.0
      if change.abs() < minimum { improvement = "unchanged" } else if change > 0.0 { improvement = "improved" } else { improvement = "regressed" }
    }
  }
  let verdict = verdict_of(current_gates)
  let baseline_coverage = coverage_for(observations, required_sources, start, end, "baseline")?
  let candidate_coverage = coverage_for(observations, required_sources, start, end, "candidate")?
  Ok({
    producerCoverage: {baseline: baseline_coverage, candidate: candidate_coverage},
    kind: "release-verdict",
    policy: policy.get("id")?.require(Str)?,
    baselineRelease: baseline_release,
    candidateRelease: candidate_release,
    workloadSha256: workload_sha,
    verdict: verdict,
    gates: current_gates,
    reasons: reasons,
    improvement: improvement,
    evaluatedAtMs: now_ms,
    hashes: evidence.hashes,
  })
}

const EVIDENCE_FILES = ["policy.json", "baseline.manifest.json", "candidate.manifest.json", "workload.json", "ledger.json", "observations.json", "recovery.json", "decision.json"]

proc bundle_digest() -> Result[Str, Error] {
  let script = process.script_path()?
  let resolved = script.resolve()?
  let directory = resolved.parent()
  let names = collect {
    for entry in fs.children(directory)? {
      if entry.kind == "file" and entry.name.ends_with(".xsh") { yield entry.name }
    }
  } |> sort()
  var listing = ""
  for name in names {
    guard name != "" else { fail "empty bundle file name" }
    let bytes_value = (directory / Path(name)).read_bytes()?
    listing += bytes_value.sha256().hex() + "  " + name + "\n"
  }
  Ok(bytes.from_text(listing).sha256().hex())
}

proc write_receipt(directory: Str, destination: Str, evidence: Evidence, recorded: Map[Any], recorded_decision: Map[Any], created_at: Int) -> Result[Unit, Error] {
  let root = paths.resolve(directory)?
  let real_root = root.resolve()?
  let entries = collect { for entry in fs.children(real_root)? { yield entry } }
  if entries.len() != EVIDENCE_FILES.len() {
    return Err(remote.usage("evidence directory has missing or unexpected files"))
  }
  for entry in entries {
    if entry.kind != "file" or entry.name not in EVIDENCE_FILES {
      return Err(remote.usage("evidence directory has missing or unexpected files"))
    }
  }
  var inputs: List[ReceiptInput] = []
  for entry in entries {
    let bytes_value = (real_root / Path(entry.name)).read_bytes()?
    let digest = bytes_value.sha256().hex()
    if (evidence.hashes.get(entry.name) ?? "") != digest {
      return Err(remote.usage("evidence changed during evaluation"))
    }
    inputs += [{path: entry.name, sha256: digest, bytes: bytes_value.len()}]
  }
  inputs = inputs |> sort-by .path |> collect()
  let requested = paths.resolve(destination)?
  let parent = match requested.parent().resolve() {
    Ok(value) => value
    Err(_) => { return Err(remote.usage("--receipt-out parent directory is unavailable")) }
  }
  let requested_name = requested.name()
  let output = parent / Path(requested_name)
  if output == real_root or output.starts_with(real_root) {
    return Err(remote.usage("--receipt-out must be outside the evidence directory"))
  }
  let digest = bundle_digest()?
  let version = "xsh"
  let observations_rows: List[Map[Any]] = collect {
    for side in ["baseline", "candidate"] {
      let seen = evidence.observations.get(side)?.require(Map[Any])?
      let ledger = evidence.ledger.get(side)?.require(Map[Any])?
      let start = ledger.get("windowStartMs")?.require(Int)?
      let end = ledger.get("windowEndMs")?.require(Int)?
      for source in seen.get("sources")?.require(List[Map[Any]])? {
        yield {
          source: source.get("source")?.require(Str)?,
          producer: source.get("producer")?.require(Str)?,
          releaseId: source.get("releaseId")?.require(Str)?,
          windowStartMs: start,
          windowEndMs: end,
        }
      }
    }
  }
  let receipt: Map[Any] = {
    schema: "stats-qualification-receipt/1",
    profile: evidence.policy.get("profile")?,
    baseline: evidence.baseline,
    candidate: evidence.candidate,
    policy: {id: evidence.policy.get("id")?.require(Str)?, sha256: evidence.hashes.get("policy.json") ?? ""},
    workload: {id: evidence.workload.get("id")?.require(Str)?, sha256: evidence.hashes.get("workload.json") ?? ""},
    evaluator: {name: "statsctl verify release", version: version, sha256: digest},
    observations: observations_rows,
    inputs: inputs,
    decision: {
      verdict: recorded.get("verdict")?.require(Str)?,
      reasonCodes: [reason.get("code")?.require(Str)? for reason in recorded.get("reasons")?.require(List[Map[Any]])?],
      evaluatedAtMs: recorded_decision.get("evaluatedAtMs")?.require(Int)?,
    },
    createdAtMs: created_at,
  }
  let text = json.encode(receipt, pretty: true)? + "\n"
  if requested_name == "" or requested_name == "/" or requested_name == "." or requested_name == ".." {
    return Err(remote.usage("cannot create --receipt-out; destination must not exist"))
  }
  let temporary = parent / Path("." + requested_name + "." + random.bytes(12)?.hex() + ".tmp")
  if temporary.name() == "" or !temporary.starts_with(parent) or temporary.parent() != parent {
    return Err(remote.usage("cannot create --receipt-out; destination must not exist"))
  }
  var created = false
  defer {
    if created and (temporary.exists() ?? false) and temporary.name() != "" and temporary.parent() == parent and temporary.starts_with(parent) {
      let _ = temporary.remove()
    }
  }
  match temporary.write_new(text) {
    Ok(_) => { created = true }
    Err(_) => { return Err(remote.usage("cannot create --receipt-out; destination must not exist")) }
  }
  if temporary.chmod(0o444) is Err(_) { return Err(remote.usage("cannot create --receipt-out; destination must not exist")) }
  if fs.fsync(temporary) is Err(_) { return Err(remote.usage("cannot create --receipt-out; destination must not exist")) }
  if temporary.hardlink(at: output) is Err(_) { return Err(remote.usage("cannot create --receipt-out; destination must not exist")) }
  Ok(())
}

## Run verify release against an evidence directory.
export proc execute(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let replay = outcome.flag(context, "replay")
  let evidence_dir = outcome.option(context, "evidence") ?? ""
  let evidence = read_release_evidence(evidence_dir, replay)?
  let raw_now = outcome.option(context, "now")
  var selected_now = context.now
  if let value = raw_now {
    if !rx"^(0|[1-9][0-9]*)$".matches(value) {
      return Err(remote.usage("--now must be a nonnegative integer Unix time in milliseconds"))
    }
    let parsed = value.parse_int()
    if parsed is Err(_) or (parsed ?? -1) < 0 or (parsed ?? -1) > 9007199254740991 {
      return Err(remote.usage("--now must be a nonnegative integer Unix time in milliseconds"))
    }
    selected_now = parsed ?? context.now
  }
  let decision = evidence.decision
  var evaluated = if raw_now != null { selected_now } else { context.now }
  if replay {
    if let decision_value = decision {
      evaluated = decision_value.get("evaluatedAtMs")?.require(Int)?
    }
  }
  let payload = decide_release(evidence, evaluated)?
  if replay {
    let verdict = payload.get("verdict")?.require(Str)?
    let payload_codes = [item.get("code")?.require(Str)? for item in payload.get("reasons")?.require(List[Map[Any]])?] |> sort()
    var recorded_verdict = ""
    var recorded_codes: List[Str] = []
    if let decision_value = decision {
      recorded_verdict = decision_value.get("verdict")?.require(Str)?
      recorded_codes = decision_value.get("reasonCodes")?.require(List[Str])? |> sort()
    }
    if recorded_verdict != verdict or recorded_codes != payload_codes {
      return Err(remote.transport("contract", "release decision replay does not match recorded verdict and reason codes"))
    }
  }
  let receipt = outcome.option(context, "receipt-out")
  if let destination = receipt {
    guard let recorded_decision = decision else { return Err(remote.usage("--receipt-out requires decision.json")) }
    let recorded = decide_release(evidence, recorded_decision.get("evaluatedAtMs")?.require(Int)?)?
    let payload_codes = [item.get("code")?.require(Str)? for item in payload.get("reasons")?.require(List[Map[Any]])?] |> sort()
    let recorded_codes = [item.get("code")?.require(Str)? for item in recorded.get("reasons")?.require(List[Map[Any]])?] |> sort()
    let decision_codes = recorded_decision.get("reasonCodes")?.require(List[Str])? |> sort()
    let payload_verdict = payload.get("verdict")?.require(Str)?
    let recorded_verdict = recorded_decision.get("verdict")?.require(Str)?
    let replay_verdict = recorded.get("verdict")?.require(Str)?
    if recorded_verdict != payload_verdict or recorded_verdict != replay_verdict or decision_codes != payload_codes or recorded_codes != payload_codes {
      return Err(remote.usage("--receipt-out requires a replayable decision.json matching the current verdict"))
    }
    write_receipt(evidence_dir, destination, evidence, recorded, recorded_decision, context.now)?
  }
  let verdict = payload.get("verdict")?.require(Str)?
  let exit_code = match verdict { "pass" => 0, "reject" => 7, "inconclusive" => 6, else => 5 }
  let policy_id = payload.get("policy")?.require(Str)?
  var lines: List[Str] = [f"release verdict {verdict} for policy {policy_id}"]
  for reason in payload.get("reasons")?.require(List[Map[Any]])? {
    let code = reason.get("code")?.require(Str)?
    let message = reason.get("message")?.require(Str)?
    lines += [f"{code}: {message}"]
  }
  Ok(outcome.result(payload, lines, {}, exit_code))
}
