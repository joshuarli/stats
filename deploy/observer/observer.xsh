#!/usr/bin/env xsh
##! Independent observer: probes, evidence, alert outbox, runner scans and webhook delivery.

use evidence
use incident
use outbox_state as outbox
use runner-check as runner_check
use probes
use runners
use stats-check as stats_check
use targets

const RESERVE_BYTES = 536870912
const SCAN_WORKERS = 16
const SCAN_INTERVAL_MS = 40000
const SCAN_FRESH_MS = 55000
const MAX_HEALTH_CONNECTIONS = 64
const CONTENT_WORKERS = 4

enum WorkerKind { MainWorker, DeliveryWorker, ContentWorker, SamplerWorker, HealthWorker, ScanWorker }
type WorkerSpec = {kind: WorkerKind, index: Int}
enum CheckKind { HostsCheck, HealthCheck, RunnerCheck, HttpCheck, TcpCheck }
type CheckDef = {kind: CheckKind, condition: Str, url: Str?, host: Str?, port: Int?}
type CheckOutcome = {ok: Bool, fields: Map[Any]}
type ParsedArgs = {values: Map[Str], missing: Set[Str]}
type SamplerLane = {spec: runners.LaneSpec, next_ms: Int, has_result: Bool, jobs: List[Map[Any]]?, expires_ms: Int?}
type WorkerLane = {spec: runners.LaneSpec, next_ms: Int, running: Bool, has_result: Bool, jobs: List[Map[Any]]?, expires_ms: Int?}
type HealthConn = {connection: TcpConnection, buffer: Bytes, deadline_ns: Int}
type Config = {
  state: Path, candidate: Path, statsctl: Str?, hosts: Str, health: Str, interval_ms: Int,
  http_targets: List[targets.HttpTarget], tcp_targets: List[targets.TcpTarget],
  incident_services: List[Str], content_targets: List[targets.ContentTarget], content_interval_ms: Int,
  rotated_limit: Int, webhook: Str?, smolrunners: Str?, runner_apps: Path?, runner_health_port: Str?,
}

pure member(fields: Map[Any], key: Str) -> Any? {
  (fields.get(key) ?? null).require(Any?) ?? null
}

pure map_bool(fields: Map[Any], key: Str) -> Bool {
  let value = member(fields, key)
  guard value != null else { return false }
  value.require(Bool) is Ok(true)
}

pure below_reserve(blocks: Int, size: Int, reserve: Int) -> Bool {
  guard reserve > 0 else { return false }
  return true when blocks <= 0 or size <= 0
  blocks < reserve / size or (blocks == reserve / size and reserve % size != 0)
}

proc iso_now() -> Result[Str, Error] {
  time.format_ms(time.now(), "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)
}

proc parse_pairs(args: List[Str]) -> Result[ParsedArgs, Error] {
  var values: Map[Str] = {}
  var missing: Set[Str] = set.empty()
  var index = 0
  while index < args.len() {
    let raw = args[index]
    let key = if raw.starts_with("--") { raw[2..] } else { raw }
    if index + 1 < args.len() {
      values = values.set(key, args[index + 1])
    } else {
      missing = missing.add(key)
    }
    index += 2
  }
  Ok(ParsedArgs(values: values, missing: missing))
}

pure has_option(parsed: ParsedArgs, key: Str) -> Bool {
  key in parsed.values or key in parsed.missing
}

proc option_value(parsed: ParsedArgs, key: Str) -> Str? {
  if key in parsed.values { return parsed.values.get(key) ?? null }
  null
}

proc parse_positive_seconds(text: Str, name: Str) -> Result[Int, Error] {
  let trimmed = text.trim()
  let value = match trimmed.parse_float() {
    Ok(number) => number,
    Err(_) => { fail f"{name} must be positive" },
  }
  if !(value > 0.0) or value > 9007199254740.991 { fail f"{name} must be positive" }
  let ms_float = (value * 1000.0).round()?
  let ms = if ms_float < 1 { 1 } else { ms_float }
  Ok(ms)
}

proc outside_candidate(state: Str, candidate: Str) -> Result[Path, Error] {
  let state_path = fp"{state}".resolve()?
  var candidate_path = fp"{candidate}"
  let resolved = try { fp"{candidate}".resolve()? }
  match resolved {
    Ok(value) => candidate_path = value,
    Err(problem) => {
      if problem.errno != 13 { return Err(problem) }
      candidate_path = path.absolute(fp"{candidate}")?
    },
  }
  let state_text = state_path.display()
  let candidate_text = candidate_path.display()
  if state_text == candidate_text or state_text.starts_with(candidate_text + "/") {
    fail "state directory must be outside candidate stack"
  }
  Ok(state_path)
}

proc map_str(parsed: ParsedArgs, key: Str) -> Str {
  parsed.values.get(key) ?? ""
}

proc load_config(args: List[Str]) -> Result[Config, Error] {
  let parsed = parse_pairs(args)?
  let state = map_str(parsed, "state-dir")
  let candidate = map_str(parsed, "candidate-dir")
  let hosts = map_str(parsed, "hosts")
  let health = map_str(parsed, "health")
  let interval_text = map_str(parsed, "interval-s")
  if state == "" or candidate == "" or hosts == "" or health == "" or interval_text == "" {
    fail "all paths and options are required"
  }
  let interval_value = match interval_text.trim().parse_float() {
    Ok(number) => number,
    Err(_) => { fail "all paths and options are required" },
  }
  if !(interval_value > 0.0) or interval_value > 9007199254740.991 { fail "all paths and options are required" }
  let interval_float = (interval_value * 1000.0).round()?
  let interval_ms = if interval_float < 1 { 1 } else { interval_float }
  var http_value: Str? = null
  if "http" in parsed.values { http_value = parsed.values.get("http") ?? null }
  var tcp_value: Str? = null
  if "tcp" in parsed.values { tcp_value = parsed.values.get("tcp") ?? null }
  let http_targets = targets.parse_http(http_value)?
  let tcp_targets = targets.parse_tcp(tcp_value)?
  var names: Set[Str] = set.empty()
  var distinct = true
  for item in http_targets {
    if item.name in names { distinct = false }
    names = names.add(item.name)
  }
  for item in tcp_targets {
    if item.name in names { distinct = false }
    names = names.add(item.name)
  }
  if !distinct { fail "--http and --tcp check names must be distinct" }
  var services_text: Str? = null
  if "incident-services" in parsed.values { services_text = parsed.values.get("incident-services") ?? null }
  let incident_services = incident.parse_services(services_text)?
  var content_targets: List[targets.ContentTarget] = []
  if "content-file" in parsed.values {
    let content_text = parsed.values.get("content-file") ?? ""
    if content_text == "" { fail "content file is unreadable" }
    let path = fp"{content_text}"
    content_targets = targets.parse_content(path.read_text()?)?
  }
  var content_interval_text = "10"
  if "content-interval-s" in parsed.values { content_interval_text = map_str(parsed, "content-interval-s") }
  let content_interval_ms = parse_positive_seconds(content_interval_text, "--content-interval-s")?
  var retained_text = "12"
  if "retained-count" in parsed.values { retained_text = map_str(parsed, "retained-count") }
  let retained_float = match retained_text.trim().parse_float() {
    Ok(number) => number,
    Err(_) => { fail "--retained-count must be a positive integer" },
  }
  if !(retained_float >= 1.0) or retained_float > 9007199254740991.0 { fail "--retained-count must be a positive integer" }
  let retained_floor = retained_float.floor()?
  if retained_floor.float() != retained_float { fail "--retained-count must be a positive integer" }
  let rotated_limit = retained_floor
  let state_path = fp"{state}"
  if !(state_path.exists()?) {
    state_path.mkdir()?
    state_path.chmod(0o700)?
  }
  let resolved_state = outside_candidate(state, candidate)?
  var webhook: Str? = null
  if has_option(parsed, "runner-webhook-file") {
    let webhook_raw = option_value(parsed, "runner-webhook-file")
    guard let webhook_text = webhook_raw else { fail "invalid runner webhook file" }
    webhook = runners.webhook_url(fp"{webhook_text}")?
  }
  let _ = outbox.reconstruct(resolved_state)?
  let smolrunners_raw = map_str(parsed, "smolrunners")
  let smolrunners = if smolrunners_raw == "" { null } else { smolrunners_raw }
  let runner_apps_raw = map_str(parsed, "runner-apps")
  let runner_apps: Path? = if runner_apps_raw == "" { null } else { fp"{runner_apps_raw}" }
  if runner_apps != null and smolrunners == null { fail "--runner-apps requires --smolrunners" }
  let port_raw = map_str(parsed, "runner-health-port")
  let runner_health_port: Str? = if port_raw == "" { null } else { port_raw }
  let statsctl_raw = map_str(parsed, "statsctl")
  let statsctl: Str? = if statsctl_raw == "" { null } else { statsctl_raw }
  Ok(Config(state: resolved_state, candidate: fp"{candidate}", statsctl: statsctl, hosts: hosts, health: health,
    interval_ms: interval_ms, http_targets: http_targets, tcp_targets: tcp_targets, incident_services: incident_services,
    content_targets: content_targets, content_interval_ms: content_interval_ms, rotated_limit: rotated_limit,
    webhook: webhook, smolrunners: smolrunners, runner_apps: runner_apps, runner_health_port: runner_health_port))
}

proc record_evidence(state: Path, fields: Map[Any], exhausted: Bool, rotated_limit: Int) -> Result[Bool, Error] {
  let at = iso_now()?
  var row = fields
  row["at"] = at
  match evidence.append_rotating(state / "evidence.jsonl", row, rotated_limit: rotated_limit) {
    Ok(_) => Ok(false),
    Err(problem) => {
      if problem is evidence.EvidenceError.Exhausted {
        if !exhausted {
          evidence.append_durable(state / "exhaustion.jsonl", {at: at, condition: "evidence", ok: false, exhausted: problem.message})?
        }
        Ok(true)
      } else {
        Err(problem)
      }
    },
  }
}

proc observe_incident(service: Str) -> Result[incident.Observation, Error] {
  let envelope = match stats_check.service_envelope(service, 60s) {
    Ok(value) => value,
    Err(_) => null,
  }
  if envelope == null { return incident.interpret(null) }
  match incident.interpret(envelope) {
    Ok(value) => Ok(value),
    Err(_) => incident.interpret(null),
  }
}

proc evaluate_check(def: CheckDef, cfg: Config) -> Result[CheckOutcome, Error] {
  if def.kind == .HostsCheck {
    let observed = stats_check.check_hosts(cfg.hosts)?
    var fields = observed.wire
    fields["condition"] = def.condition
    return Ok(CheckOutcome(ok: observed.ok, fields: fields))
  }
  if def.kind == .HealthCheck {
    let observed = probes.health_check(cfg.health)?
    return Ok(CheckOutcome(ok: observed.ok, fields: {condition: def.condition, ok: observed.ok}))
  }
  if def.kind == .RunnerCheck {
    let observed = runner_check.check(def.url ?? "")?
    var fields = observed.wire
    fields["condition"] = def.condition
    return Ok(CheckOutcome(ok: observed.ok, fields: fields))
  }
  if def.kind == .HttpCheck {
    let observed = probes.http_check(def.url ?? "")?
    return Ok(CheckOutcome(ok: observed.ok, fields: {condition: def.condition, ok: observed.ok}))
  }
  let observed = probes.tcp_check(def.host ?? "", def.port ?? 0)?
  Ok(CheckOutcome(ok: observed.ok, fields: {condition: def.condition, ok: observed.ok}))
}

proc observe_loop(cfg: Config) -> Result[Unit, Error] {
  var defs: List[CheckDef] = [
    {kind: .HostsCheck, condition: "hosts", url: null, host: null, port: null},
    {kind: .HealthCheck, condition: "health", url: null, host: null, port: null},
  ]
  if cfg.smolrunners != null and cfg.runner_apps == null {
    defs += [{kind: .RunnerCheck, condition: "smolrunners", url: cfg.smolrunners, host: null, port: null}]
  }
  for item in cfg.http_targets {
    defs += [{kind: .HttpCheck, condition: item.name, url: item.url, host: null, port: null}]
  }
  for item in cfg.tcp_targets {
    defs += [{kind: .TcpCheck, condition: item.name, url: null, host: item.host, port: item.port}]
  }
  var exhausted = false
  loop {
    let stats = fs.statvfs(cfg.state)?
    let low = below_reserve(stats.blocks_available, stats.block_size, RESERVE_BYTES * 2)
    runners.transition(cfg.state, "evidence-space", low, cfg.webhook)?
    for def in defs {
      let outcome = evaluate_check(def, cfg)?
      exhausted = record_evidence(cfg.state, outcome.fields, exhausted, cfg.rotated_limit)?
      runners.transition(cfg.state, def.condition, !outcome.ok, cfg.webhook)?
    }
    for service in cfg.incident_services {
      let observed = observe_incident(service)?
      var fields = observed.wire
      fields["condition"] = f"incident:{service}"
      exhausted = record_evidence(cfg.state, fields, exhausted, cfg.rotated_limit)?
      for change in incident.transitions(service, observed.state) {
        runners.transition(cfg.state, change.condition, change.failed, cfg.webhook)?
      }
    }
    time.sleep(time.millis(cfg.interval_ms))
  }
  Ok(())
}

proc content_loop(cfg: Config, worker_index: Int, worker_count: Int) -> Result[Unit, Error] {
  var exhausted = false
  var next_check: Map[Int] = {}
  var large: Set[Str] = set.empty()
  var owned: List[targets.ContentTarget] = []
  for index in range(cfg.content_targets.len()) {
    if index % worker_count == worker_index { owned += [cfg.content_targets[index]] }
  }
  loop {
    let round = iso_now()?
    let now_wall = time.now()
    var due: List[targets.ContentTarget] = []
    for target in owned {
      if (next_check.get(target.name) ?? 0) <= now_wall { due += [target] }
    }
    if due.is_empty() {
      let now_after = time.now()
      var earliest = 9223372036854775807
      for target in owned {
        let due_at = next_check.get(target.name) ?? now_after
        if due_at < earliest { earliest = due_at }
      }
      var delay = earliest - now_after
      if delay > cfg.content_interval_ms { delay = cfg.content_interval_ms }
      if delay < 1 { delay = 1 }
      time.sleep(time.millis(delay))
      continue
    }
    for target in due {
      let result = match probes.content_check(target) {
        Ok(value) => value,
        Err(_) => {
          let row: Map[Any] = {path: "direct", ms: 0, ok: false, error: "EIO"}
          row
        },
      }
      let finished = time.now()
      let name = target.name
      let ok = map_bool(result, "ok")
      var row = result
      row["at"] = iso_now()?
      row["round"] = round
      row["condition"] = name
      match evidence.append_rotating(cfg.state / "content.jsonl", row, rotated_limit: cfg.rotated_limit) {
        Ok(_) => { exhausted = false },
        Err(problem) => {
          if problem is evidence.EvidenceError.Exhausted {
            if !exhausted {
              evidence.append_durable(cfg.state / "evidence.jsonl", {at: iso_now()?, condition: "content-evidence", ok: false, exhausted: "evidence volume below its reserve"})?
            }
            exhausted = true
          } else {
            return Err(problem)
          }
        },
      }
      runners.transition(cfg.state, f"content:{name}", !ok, cfg.webhook)?
      if "bytes" in result {
        let bytes = match member(result, "bytes") {
          value => { if value == null { 0 } else { value.require(Int)? } },
        }
        if bytes > 262144 {
          large = large.add(name)
        } else if map_bool(result, "ok") {
          large = large.remove(name)
        }
      }
      let next_delay = if let interval = target.intervalS {
        let rounded = (interval * 1000.0).round()?
        if rounded < 1 { 1 } else { rounded }
      } else if name in large {
        300000
      } else {
        cfg.content_interval_ms
      }
      next_check[name] = finished + next_delay
    }
  }
  Ok(())
}

proc private_write(path: Path, text: Str) -> Result[Unit, Error] {
  if !(path.exists()?) { path.write("", mode: 0o600)? }
  path.write_atomic(text)?
  Ok(())
}

proc load_apps(path: Path) -> Result[Any, Error] {
  let text = match path.read_text() {
    Ok(value) => value,
    Err(_) => { fail "runner observation failed" },
  }
  match json.decode(text) {
    Ok(value) => Ok(value),
    Err(_) => { fail "runner observation failed" },
  }
}

pure opt_int(value: Any?) -> Int? {
  guard value != null else { return null }
  match value.require(Int) {
    Ok(number) => number,
    Err(_) => null,
  }
}

pure opt_str(value: Any?) -> Str? {
  guard value != null else { return null }
  match value.require(Str) {
    Ok(text) => text,
    Err(_) => null,
  }
}

pure opt_bool(value: Any?) -> Bool {
  guard value != null else { return false }
  value.require(Bool) is Ok(true)
}

proc scan_file(runtime: Path, key: Str) -> Result[Path, Error] {
  let digest = bytes.from_text(key).sha256().hex()
  Ok(runtime / f"scan-{digest}.json")
}

proc publish_scan(runtime: Path, key: Str, lane_name: Str, running: Bool, next_ms: Int, has_result: Bool, jobs: List[Map[Any]]?, expires_ms: Int?) -> Result[Unit, Error] {
  let file = scan_file(runtime, key)?
  var record: Map[Any] = {key: key, lane_name: lane_name, running: running, next_ms: next_ms, has_result: has_result}
  record["jobs"] = jobs
  record["expires_ms"] = expires_ms
  private_write(file, json.encode(record)?)
}

proc load_lanes(runtime: Path) -> Result[List[runners.LaneSpec], Error] {
  let file = runtime / "lanes.json"
  if !(file.exists()?) { return Ok([]) }
  let text = match file.read_text() {
    Ok(value) => value,
    Err(_) => { return Ok([]) },
  }
  let decoded = match json.decode(text) {
    Ok(value) => value,
    Err(_) => { return Ok([]) },
  }
  match runners.policy_lanes(decoded.require(Any?) ?? null) {
    Ok(value) => Ok(value),
    Err(_) => Ok([]),
  }
}

proc read_scan(runtime: Path, key: Str) -> Result[runners.ScanStatus?, Error] {
  let file = scan_file(runtime, key)?
  if !(file.exists()?) { return Ok(null) }
  let text = match file.read_text() {
    Ok(value) => value,
    Err(_) => { return Ok(null) },
  }
  let decoded = match json.decode(text) {
    Ok(value) => value,
    Err(_) => { return Ok(null) },
  }
  let fields = match decoded.require(Map[Any]) {
    Ok(value) => value,
    Err(_) => { return Ok(null) },
  }
  let lane_name = opt_str(member(fields, "lane_name"))
  let next_ms = opt_int(member(fields, "next_ms"))
  let expires_ms = opt_int(member(fields, "expires_ms"))
  guard lane_name != null and next_ms != null else { return Ok(null) }
  let has_result = opt_bool(member(fields, "has_result"))
  var jobs: List[Map[Any]]? = null
  let jobs_raw = member(fields, "jobs")
  if jobs_raw != null {
    match jobs_raw.require(List[Map[Any]]) {
      Ok(value) => jobs = value,
      Err(_) => { return Ok(null) },
    }
  }
  let status = runners.ScanStatus(key: key, lane_name: lane_name ?? "", next_ms: next_ms ?? 0, has_result: has_result, jobs: jobs, expires_ms: expires_ms)
  Ok(status)
}

proc read_sample(path: Path) -> Map[Any]? {
  if !(path.exists()?) { return null }
  let text = match path.read_text() {
    Ok(value) => value,
    Err(_) => { return null },
  }
  let decoded = match json.decode(text) {
    Ok(value) => value,
    Err(_) => { return null },
  }
  match decoded.require(Map[Any]) {
    Ok(value) => value,
    Err(_) => null,
  }
}

pure reconcile_sampler(lanes: List[SamplerLane], specs: List[runners.LaneSpec], now_ms: Int) -> List[SamplerLane] {
  var result: List[SamplerLane] = []
  for spec in specs {
    var found: SamplerLane? = null
    for existing in lanes {
      if existing.spec.key == spec.key { found = existing; break }
    }
    let base = found ?? SamplerLane(spec: spec, next_ms: now_ms + SCAN_INTERVAL_MS, has_result: false, jobs: null, expires_ms: null)
    result += [SamplerLane(spec: spec, next_ms: base.next_ms, has_result: base.has_result, jobs: base.jobs, expires_ms: base.expires_ms)]
  }
  result
}

proc reply_health(connection: TcpConnection, sample_path: Path, deadline_ns: Int, method: Str, target: Str) -> Result[Unit, Error] {
  let send_left = deadline_ns - time.monotonic()?
  if send_left <= 0 { return Ok(()) }
  let send_timeout = time.millis((send_left + 999999) / 1000000)
  if method != "GET" or target != "/health" {
    let _ = connection.send(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", timeout: send_timeout)
    return Ok(())
  }
  var sample: Map[Any]? = read_sample(sample_path)
  var lane_order: List[Str] = []
  if sample != null {
    let lanes_raw = member(sample ?? {}, "lanes")
    if lanes_raw != null {
      match lanes_raw.require(List[Str]) {
        Ok(value) => lane_order = value,
        Err(_) => (),
      }
    }
  }
  let now_ms = time.monotonic()? / 1000000
  let reply = runners.health_response(now_ms, sample, lane_order)?
  let body = json.encode(reply.body)?
  let reason = if reply.status == 200 { "OK" } else { "Service Unavailable" }
  let head_text = f"HTTP/1.1 {reply.status} {reason}\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: send_timeout)
  Ok(())
}

proc health_worker(runtime: Path, listener: TcpListener) -> Result[Unit, Error] {
  let sample_path = runtime / "sample.json"
  var active: List[HealthConn] = []
  loop {
    loop {
      match listener.accept(timeout: 0s) {
        Ok(connection) => {
          let deadline = time.monotonic()? + 5000000000
          active += [HealthConn(connection: connection, buffer: b"", deadline_ns: deadline)]
        },
        Err(NetError.Timeout) => { break },
        Err(problem) => { return Err(problem) },
      }
    }
    while active.len() > MAX_HEALTH_CONNECTIONS {
      let oldest = active[0]
      let _ = oldest.connection.close()
      active = active[1..]
    }
    var pending: List[HealthConn] = []
    for entry in active {
      let now = time.monotonic()?
      let head = match net.parse_request_head(entry.buffer) {
        Ok(value) => value,
        Err(_) => null,
      }
      if let parsed = head {
        let _ = reply_health(entry.connection, sample_path, entry.deadline_ns, parsed.method, parsed.target)
        let _ = entry.connection.close()
      } else if now >= entry.deadline_ns or entry.buffer.len() > 16384 {
        let _ = entry.connection.close()
      } else {
        pending += [entry]
      }
    }
    if pending.is_empty() {
      let _ = net.wait_ready(readable: [], listeners: [listener], timeout: 20ms)
      active = []
      continue
    }
    let connections = [entry.connection for entry in pending]
    let waited = net.wait_ready(readable: connections, listeners: [listener], timeout: 20ms)
    let ready = match waited {
      Ok(value) => value,
      Err(_) => {
        for entry in pending { let _ = entry.connection.close() }
        active = []
        continue
      },
    }
    var ready_indexes: Set[Int] = set.empty()
    for position in ready.readable { ready_indexes = ready_indexes.add(position) }
    var remaining: List[HealthConn] = []
    for index in range(pending.len()) {
      let entry = pending[index]
      if index in ready_indexes {
        match entry.connection.recv(4096, timeout: 1ms) {
          Ok(part) => {
            if part.is_empty() {
              let _ = entry.connection.close()
            } else {
              remaining += [HealthConn(connection: entry.connection, buffer: bytes.concat([entry.buffer, part]), deadline_ns: entry.deadline_ns)]
            }
          },
          Err(NetError.Timeout) => { remaining += [entry] },
          Err(_) => { let _ = entry.connection.close() },
        }
      } else {
        remaining += [entry]
      }
    }
    active = remaining
  }
  Ok(())
}

proc runner_sampler(cfg: Config, runtime: Path) -> Result[Unit, Error] {
  let url = cfg.smolrunners ?? ""
  var lane_states: List[SamplerLane] = []
  var waiting: Map[Int] = {}
  loop {
    let probed = runner_check.probe_observed(url)?
    let now_ms = time.monotonic()? / 1000000
    var policy_present = false
    if probed.policy != null {
      let specs = runners.policy_lanes(probed.policy)?
      policy_present = true
      private_write(runtime / "lanes.json", json.encode(probed.policy)?)?
      lane_states = reconcile_sampler(lane_states, specs, now_ms)
    }
    var refreshed: List[SamplerLane] = []
    for ls in lane_states {
      let maybe = read_scan(runtime, ls.spec.key)?
      if let status = maybe {
        refreshed += [SamplerLane(spec: ls.spec, next_ms: status.next_ms, has_result: status.has_result, jobs: status.jobs, expires_ms: status.expires_ms)]
      } else {
        refreshed += [ls]
      }
    }
    lane_states = refreshed
    let lane_list = [ls.spec for ls in lane_states]
    let scan_states = [runners.ScanStatus(key: ls.spec.key, lane_name: ls.spec.name, next_ms: ls.next_ms, has_result: ls.has_result, jobs: ls.jobs, expires_ms: ls.expires_ms) for ls in lane_states]
    var callback_status = probed.check.wire
    if probed.assigned != null { callback_status = callback_status.set("assigned", probed.assigned) }
    let outcome = runners.queue_snapshot(policy_present, callback_status, now_ms, lane_list, scan_states, waiting)?
    waiting = outcome.waiting
    let demand = outcome.sample
    var wire = probed.check.wire
    for {key: key, value: value} in demand { wire = wire.set(key, value) }
    let stalled_value = demand.get("stalled") ?? null
    var stalled_empty = false
    if stalled_value != null {
      let rows = match stalled_value.require(List[Any]) {
        Ok(value) => value,
        Err(_) => [],
      }
      stalled_empty = rows.is_empty()
    }
    let is_controller = probed.check.reason != null and probed.check.reason == .Controller
    if !is_controller {
      let status_ok = map_bool(probed.check.wire, "ok")
      let demand_warming = map_bool(demand, "warming")
      let demand_queued = demand.get("queued") ?? null
      let warming = status_ok and demand_warming and stalled_empty
      let ok = status_ok and demand_queued != null and stalled_empty
      wire = wire.set("warming", warming).set("ok", ok)
    }
    let ok = map_bool(wire, "ok")
    let published_now = time.monotonic()? / 1000000
    var sample: Map[Any] = {at: published_now, lanes: outcome.lane_order, result: wire}
    private_write(runtime / "sample.json", json.encode(sample)?)?
    if !map_bool(wire, "warming") {
      runners.transition(cfg.state, "smolrunners", !ok, cfg.webhook)?
    }
    var row = wire
    row["at"] = iso_now()?
    row["condition"] = "smolrunners"
    match evidence.append_rotating(cfg.state / "evidence.jsonl", row, rotated_limit: cfg.rotated_limit) {
      Ok(_) => (),
      Err(problem) => {
        if problem is evidence.EvidenceError.Exhausted {
          runners.transition(cfg.state, "evidence-space", true, cfg.webhook)?
        } else {
          return Err(problem)
        }
      },
    }
    time.sleep(10s)
  }
  Ok(())
}

proc runner_scan_worker(runtime: Path, apps_config: Any, worker_index: Int, worker_count: Int) -> Result[Unit, Error] {
  var action_state = runners.actions_new(apps_config)
  var states: List[WorkerLane] = []
  loop {
    let specs = load_lanes(runtime)?
    var assigned: List[runners.LaneSpec] = []
    for index in range(specs.len()) {
      if index % worker_count == worker_index { assigned += [specs[index]] }
    }
    var next_states: List[WorkerLane] = []
    for spec in assigned {
      var found: WorkerLane? = null
      for existing in states {
        if existing.spec.key == spec.key { found = existing; break }
      }
      let base = found ?? WorkerLane(spec: spec, next_ms: 0, running: false, has_result: false, jobs: null, expires_ms: null)
      next_states += [WorkerLane(spec: spec, next_ms: base.next_ms, running: base.running, has_result: base.has_result, jobs: base.jobs, expires_ms: base.expires_ms)]
    }
    states = next_states
    let now_ms = time.monotonic()? / 1000000
    for index in range(states.len()) {
      let state = states[index]
      if state.running or now_ms < state.next_ms { continue }
      let start_ms = now_ms
      let scan_next = start_ms + SCAN_INTERVAL_MS
      let spec = state.spec
      states[index] = WorkerLane(spec: spec, next_ms: scan_next, running: true, has_result: state.has_result, jobs: state.jobs, expires_ms: state.expires_ms)
      publish_scan(runtime, spec.key, spec.name, true, scan_next, state.has_result, state.jobs, state.expires_ms)?
      var jobs: List[Map[Any]]? = null
      var expires: Int? = null
      match runners.queued_jobs(spec.lane, spec.labels, action_state, runners.actions_read) {
        Ok(value) => {
          action_state = value.state
          if let found = value.jobs {
            jobs = found
            expires = start_ms + SCAN_FRESH_MS
          } else {
            jobs = null
            expires = null
          }
        },
        Err(_) => {
          jobs = null
          expires = null
        },
      }
      states[index] = WorkerLane(spec: spec, next_ms: scan_next, running: false, has_result: true, jobs: jobs, expires_ms: expires)
      publish_scan(runtime, spec.key, spec.name, false, scan_next, true, jobs, expires)?
    }
    time.sleep(50ms)
  }
  Ok(())
}

proc run_main_worker(cfg: Config) {
  match observe_loop(cfg) {
    Ok(_) => (),
    Err(problem) => { let _ = runners.warn(problem.message); exit 1 },
  }
}

proc run_content_worker(cfg: Config, index: Int) {
  let count = if cfg.content_targets.len() < CONTENT_WORKERS { cfg.content_targets.len() } else { CONTENT_WORKERS }
  match content_loop(cfg, index, count) {
    Ok(_) => (),
    Err(problem) => { let _ = runners.warn(f"content loop failed: {problem.message}"); exit 1 },
  }
}

proc run_sampler_worker(cfg: Config, runtime: Path) {
  match runner_sampler(cfg, runtime) {
    Ok(_) => (),
    Err(_) => { let _ = runners.warn("runner observation failed"); exit 1 },
  }
}

proc run_health_worker(runtime: Path, listener: TcpListener?) {
  if let socket = listener {
    match health_worker(runtime, socket) {
      Ok(_) => (),
      Err(_) => { let _ = runners.warn("runner observation failed"); exit 1 },
    }
  }
}

proc run_scan_worker(runtime: Path, apps_config: Any, index: Int) {
  match runner_scan_worker(runtime, apps_config, index, SCAN_WORKERS) {
    Ok(_) => (),
    Err(_) => { let _ = runners.warn("runner observation failed"); exit 1 },
  }
}

proc run_delivery_worker(cfg: Config) {
  match runners.delivery_loop(cfg.state, cfg.webhook ?? "") {
    Ok(_) => (),
    Err(_) => { let _ = runners.warn("runner receipt write failed"); exit 1 },
  }
}

proc run_entry(args: List[Str]) -> Result[Unit, Error] {
  let cfg = load_config(args)?
  var apps_config: Any = null
  if let apps_path = cfg.runner_apps {
    apps_config = load_apps(apps_path)?
  }
  var health_listener: TcpListener? = null
  if cfg.runner_apps != null {
    if let port_raw = cfg.runner_health_port {
      let port = match port_raw.parse_int() {
        Ok(value) => value,
        Err(_) => { fail "invalid health port" },
      }
      if port < 0 or port > 65535 { fail "invalid health port" }
      health_listener = net.listen("127.0.0.1", port)?
    }
  }
  let runtime_root = fs.tempdir()?
  let runtime = runtime_root.host_path()?
  var workers: List[WorkerSpec] = [{kind: .MainWorker, index: 0}]
  if cfg.webhook != null { workers += [{kind: .DeliveryWorker, index: 0}] }
  if !cfg.content_targets.is_empty() {
    let count = if cfg.content_targets.len() < CONTENT_WORKERS { cfg.content_targets.len() } else { CONTENT_WORKERS }
    for index in range(count) { workers += [{kind: .ContentWorker, index: index}] }
  }
  if cfg.runner_apps != null {
    workers += [{kind: .SamplerWorker, index: 0}]
    if health_listener != null { workers += [{kind: .HealthWorker, index: 0}] }
    for index in range(SCAN_WORKERS) { workers += [{kind: .ScanWorker, index: index}] }
  }
  let _ = workers |> par-map(jobs: workers.len()) { |spec|
    match spec.kind {
      MainWorker => run_main_worker(cfg),
      DeliveryWorker => run_delivery_worker(cfg),
      ContentWorker => run_content_worker(cfg, spec.index),
      SamplerWorker => run_sampler_worker(cfg, runtime),
      HealthWorker => run_health_worker(runtime, health_listener),
      ScanWorker => run_scan_worker(runtime, apps_config, spec.index),
    }
    spec.kind
  }
  Ok(())
}

let self_path = module.path()
var entry_path: Path? = null
match process.script_path() {
  Ok(value) => {
    match value.resolve() {
      Ok(resolved) => entry_path = resolved,
      Err(_) => (),
    }
  },
  Err(_) => (),
}
if self_path != null and entry_path != null and self_path.display() == (entry_path ?? p"").display() {
  match run_entry(args) {
    Ok(_) => (),
    Err(problem) => { eprint $problem.message; exit 1 },
  }
}
