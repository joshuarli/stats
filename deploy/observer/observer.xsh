#!/usr/bin/env xsh
##! Independent observer: probes, evidence, alert outbox, runner scans and webhook delivery.

use cycle
use evidence
use incident
use outbox_state as outbox
use runner-check as runner_check
use probes
use runners
use stats-check as stats_check
use targets

const RESERVE_BYTES = 536870912

enum WorkerKind { MainWorker, DeliveryWorker, ContentWorker, RunnerWorker }
enum CheckKind { HostsCheck, HealthCheck, RunnerCheck, HttpCheck, TcpCheck }
type CheckDef = {kind: CheckKind, condition: Str, url: Str?, host: Str?, port: Int?}
type CheckOutcome = {ok: Bool, fields: Map[Any]}
type Checked = {target: targets.ContentTarget, result: Map[Any]}
type Config = {
  state: Path, candidate: Path, statsctl: Str?, hosts: Str, health: Str, interval_ms: Int,
  http_targets: List[targets.HttpTarget], tcp_targets: List[targets.TcpTarget],
  incident_services: List[Str], content_targets: List[targets.ContentTarget], content_interval_ms: Int,
  rotated_limit: Int, webhook: Str?, smolrunners: Str?, runner_apps: Path?, runner_health_port: Str?,
}

var actions_file: Path = p"/dev/null"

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

proc parse_pairs(args: List[Str]) -> Result[Map[Str], Error] {
  var config: Map[Str] = {}
  var index = 0
  while index < args.len() {
    let raw = args[index]
    let key = if raw.starts_with("--") { raw[2..] } else { raw }
    let value = if index + 1 < args.len() { args[index + 1] } else { "" }
    config = config.set(key, value)
    index += 2
  }
  Ok(config)
}

proc parse_positive_seconds(text: Str, name: Str) -> Result[Int, Error] {
  let value = match text.parse_float() {
    Ok(number) => number,
    Err(_) => { fail f"{name} must be positive" },
  }
  if value <= 0.0 or value > 9007199254740.991 { fail f"{name} must be positive" }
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

proc map_str(config: Map[Str], key: Str) -> Str {
  config.get(key) ?? ""
}

proc load_config(args: List[Str]) -> Result[Config, Error] {
  let config = parse_pairs(args)?
  let state = map_str(config, "state-dir")
  let candidate = map_str(config, "candidate-dir")
  let hosts = map_str(config, "hosts")
  let health = map_str(config, "health")
  let interval_text = map_str(config, "interval-s")
  if state == "" or candidate == "" or hosts == "" or health == "" or interval_text == "" {
    fail "all paths and options are required"
  }
  let interval_value = match interval_text.parse_float() {
    Ok(number) => number,
    Err(_) => { fail "all paths and options are required" },
  }
  if !(interval_value > 0.0) or interval_value > 9007199254740.991 { fail "all paths and options are required" }
  let interval_float = (interval_value * 1000.0).round()?
  let interval_ms = if interval_float < 1 { 1 } else { interval_float }
  let http_targets = targets.parse_http(if (config.get("http") ?? "") == "" { null } else { config.get("http") ?? null })?
  let tcp_targets = targets.parse_tcp(if (config.get("tcp") ?? "") == "" { null } else { config.get("tcp") ?? null })?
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
  let services_text = if "incident-services" in config { config.get("incident-services") ?? null } else { null }
  let incident_services = incident.parse_services(services_text)?
  var content_targets: List[targets.ContentTarget] = []
  if "content-file" in config {
    let path = fp"{config.get("content-file") ?? ""}"
    content_targets = targets.parse_content(path.read_text()?)?
  }
  let content_interval_text = if "content-interval-s" in config { map_str(config, "content-interval-s") } else { "10" }
  let content_interval_ms = parse_positive_seconds(content_interval_text, "--content-interval-s")?
  let retained_text = if "retained-count" in config { map_str(config, "retained-count") } else { "12" }
  let retained_float = match retained_text.parse_float() {
    Ok(number) => number,
    Err(_) => { fail "--retained-count must be a positive integer" },
  }
  let retained_floor = retained_float.floor()?
  if retained_float < 1.0 or retained_float > 9007199254740991.0 or retained_floor.float() != retained_float {
    fail "--retained-count must be a positive integer"
  }
  let rotated_limit = retained_floor
  let state_path = fp"{state}"
  if !(state_path.exists()?) {
    state_path.mkdir()?
    state_path.chmod(0o700)?
  }
  let resolved_state = outside_candidate(state, candidate)?
  var webhook: Str? = null
  if "runner-webhook-file" in config {
    webhook = runners.webhook_url(fp"{map_str(config, "runner-webhook-file")}")?
  }
  let _ = outbox.reconstruct(resolved_state)?
  let smolrunners_raw = map_str(config, "smolrunners")
  let smolrunners = if smolrunners_raw == "" { null } else { smolrunners_raw }
  let runner_apps_raw = map_str(config, "runner-apps")
  let runner_apps: Path? = if runner_apps_raw == "" { null } else { fp"{runner_apps_raw}" }
  if runner_apps != null and smolrunners == null { fail "--runner-apps requires --smolrunners" }
  let port_raw = map_str(config, "runner-health-port")
  let runner_health_port: Str? = if port_raw == "" { null } else { port_raw }
  let statsctl_raw = map_str(config, "statsctl")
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
  incident.interpret(envelope)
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

proc content_loop(cfg: Config) -> Result[Unit, Error] {
  var exhausted = false
  var next_check: Map[Int] = {}
  var large: Set[Str] = set.empty()
  loop {
    let round = iso_now()?
    let now_wall = time.now()
    let due: List[targets.ContentTarget] = [
      target for target in cfg.content_targets if (next_check.get(target.name) ?? 0) <= now_wall
    ]
    let checked: List[Checked] = try {
      due |> par-map(jobs: 4) { |target| Checked(target: target, result: probes.content_check(target)?) } |> collect()
    }?
    for item in checked {
      let name = item.target.name
      let result = item.result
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
      let next_delay = if let interval = item.target.intervalS {
        let rounded = (interval * 1000.0).round()?
        if rounded < 1 { 1 } else { rounded }
      } else if name in large {
        300000
      } else {
        cfg.content_interval_ms
      }
      next_check[name] = time.now() + next_delay
      let ok = map_bool(result, "ok")
      var row = result
      row["at"] = iso_now()?
      row["round"] = round
      row["condition"] = name
      match evidence.append_rotating(cfg.state / "content.jsonl", row, rotated_limit: cfg.rotated_limit) {
        Ok(_) => exhausted = false,
        Err(problem) => {
          if problem is evidence.EvidenceError.Exhausted {
            if !exhausted {
              evidence.append_durable(cfg.state / "evidence.jsonl", {at: iso_now()?, condition: "content-evidence", ok: false, exhausted: problem.message})?
            }
            exhausted = true
          } else {
            return Err(problem)
          }
        },
      }
      runners.transition(cfg.state, f"content:{name}", !ok, cfg.webhook)?
    }
    let now_after = time.now()
    var earliest = 9223372036854775807
    for target in cfg.content_targets {
      let due_at = next_check.get(target.name) ?? now_after
      if due_at < earliest { earliest = due_at }
    }
    var delay = earliest - now_after
    if delay > cfg.content_interval_ms { delay = cfg.content_interval_ms }
    if delay < 1 { delay = 1 }
    time.sleep(time.millis(delay))
  }
  Ok(())
}

proc read_github(repo: Str, path: Str, timeout: Duration) [fs, net, process, time, error] -> Result[Any, Error] {
  let state = if actions_file.exists()? { runners.actions_decode(actions_file.read_text()?)? } else { runners.actions_new({}) }
  let outcome = runners.actions_read(state, repo, path, timeout)?
  actions_file.write_atomic(runners.actions_encode(outcome.state)?)?
  Ok(outcome.value)
}

proc handle_health(connection: TcpConnection, latest: Map[Any]?, lane_order: List[Str]) -> Result[Unit, Error] {
  var buffer = b""
  var head = match net.parse_request_head(buffer) {
    Ok(value) => value,
    Err(_) => { return Ok(()) },
  }
  while head == null and buffer.len() <= 16384 {
    let part = match connection.recv(4096, timeout: 1s) {
      Ok(value) => value,
      Err(_) => b"",
    }
    if part.is_empty() { break }
    buffer = bytes.concat([buffer, part])
    head = match net.parse_request_head(buffer) {
      Ok(value) => value,
      Err(_) => null,
    }
  }
  let parsed = head
  if parsed == null { return Ok(()) }
  let method = parsed.method
  let target = parsed.target
  if method != "GET" or target != "/health" {
    let _ = connection.send(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", timeout: 1s)
    return Ok(())
  }
  let now_ms = time.monotonic()? / 1000000
  let reply = runners.health_response(now_ms, latest, lane_order)?
  let body = json.encode(reply.body)?
  let reason = if reply.status == 200 { "OK" } else { "Service Unavailable" }
  let head_text = f"HTTP/1.1 {reply.status} {reason}\r\nContent-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  let _ = connection.send(bytes.concat([bytes.from_text(head_text), bytes.from_text(body)]), timeout: 1s)
  Ok(())
}

proc watch_runners(cfg: Config) -> Result[Unit, Error] {
  let url = cfg.smolrunners ?? ""
  let apps_path = cfg.runner_apps ?? p""
  let apps = match json.decode(apps_path.read_text()?) {
    Ok(value) => value,
    Err(_) => { fail "invalid apps file" },
  }
  actions_file.write_atomic(runners.actions_encode(runners.actions_new(apps))?)?
  var queue_state = runners.queue_reset()
  var listener: TcpListener? = null
  if let port_raw = cfg.runner_health_port {
    let port = match port_raw.parse_int() {
      Ok(value) => value,
      Err(_) => { fail "invalid health port" },
    }
    if port < 0 or port > 65535 { fail "invalid health port" }
    listener = net.listen("127.0.0.1", port)?
  }
  var latest: Map[Any]? = null
  loop {
    let probed = runner_check.probe_observed(url)?
    var wire = probed.check.wire
    let status_ok = map_bool(wire, "ok")
    var ok = probed.check.ok
    let now_ms = time.monotonic()? / 1000000
    if probed.check.reason != null and probed.check.reason == .Controller {
      let outcome = runners.queue_observe(queue_state, null, wire, now_ms, read_github)?
      queue_state = outcome.state
      for {key: key, value: value} in outcome.sample { wire = wire.set(key, value) }
      ok = false
    } else {
      var callback_status = wire
      if probed.assigned != null { callback_status = callback_status.set("assigned", probed.assigned) }
      let outcome = runners.queue_observe(queue_state, probed.policy, callback_status, now_ms, read_github)?
      queue_state = outcome.state
      let demand = outcome.sample
      var merged = wire
      for {key: key, value: value} in demand { merged = merged.set(key, value) }
      let stalled_value = demand.get("stalled") ?? null
      var stalled_empty = false
      if stalled_value != null {
        let rows = stalled_value.require(List[Any]) ?? { |_| [] }
        stalled_empty = rows.is_empty()
      }
      let demand_warming = map_bool(demand, "warming")
      let demand_queued = demand.get("queued") ?? null
      let warming = status_ok and demand_warming and stalled_empty
      ok = status_ok and demand_queued != null and stalled_empty
      wire = merged.set("warming", warming).set("ok", ok)
    }
    var sample: Map[Any] = {at: now_ms, result: wire}
    latest = sample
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
    if listener == null {
      time.sleep(10s)
    } else {
      let socket = listener ?? net.listen("127.0.0.1", 0)?
      let deadline = time.monotonic()? + 10000000000
      loop {
        let left = deadline - time.monotonic()?
        if left <= 0 { break }
        let pause = time.millis((left + 999999) / 1000000)
        match socket.accept(timeout: pause) {
          Ok(connection) => {
            let _ = handle_health(connection, latest, runners.queue_lanes(queue_state))
            let _ = connection.close()
          },
          Err(NetError.Timeout) => break,
          Err(problem) => return Err(problem),
        }
      }
    }
  }
  Ok(())
}

proc run_main_worker(cfg: Config) {
  match observe_loop(cfg) {
    Ok(_) => (),
    Err(problem) => { eprint $problem.message; exit 1 },
  }
}

proc run_content_worker(cfg: Config) {
  match content_loop(cfg) {
    Ok(_) => (),
    Err(problem) => { eprint f"content loop failed: {problem.message}"; exit 1 },
  }
}

proc run_runner_worker(cfg: Config) {
  match watch_runners(cfg) {
    Ok(_) => (),
    Err(_) => { eprint "runner observation failed"; exit 1 },
  }
}

proc run_delivery_worker(cfg: Config) {
  match runners.delivery_loop(cfg.state, cfg.webhook ?? "") {
    Ok(_) => (),
    Err(_) => { eprint "runner receipt write failed"; exit 1 },
  }
}

proc run_entry(args: List[Str]) -> Result[Unit, Error] {
  let cfg = load_config(args)?
  var scratch_holder: FsRoot? = null
  if cfg.runner_apps != null {
    let scratch = fs.tempdir()?
    scratch_holder = scratch
    actions_file = scratch.host_path()? / "actions.json"
  }
  var workers: List[WorkerKind] = [.MainWorker]
  if cfg.webhook != null { workers += [.DeliveryWorker] }
  if !cfg.content_targets.is_empty() { workers += [.ContentWorker] }
  if cfg.runner_apps != null { workers += [.RunnerWorker] }
  let _ = workers |> par-map(jobs: workers.len()) { |kind|
    match kind {
      MainWorker => run_main_worker(cfg),
      DeliveryWorker => run_delivery_worker(cfg),
      ContentWorker => run_content_worker(cfg),
      RunnerWorker => run_runner_worker(cfg),
    }
    kind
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
