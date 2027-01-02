##! In-process statsctl host and service checks over the Stats origins.

const DEFAULT_ORIGIN = "https://stats.17166969.xyz"
const JSON_BODY_LIMIT = 1048576
const REQUEST_TIMEOUT_MS = 15000

type CheckHostsModule = module {
  export pure decode(data: Any) -> Result[Any, Error]
  export pure retired_page(data: Any) -> Result[Any, Error]
  export pure judge(name: Str, roster: Any, age: Int?, now: Int) -> Any
  export pure warnings(names: List[Str], roster: Any) -> Result[Any, Error]
  export pure state_text(value: Any) -> Str
}

type ServicesModule = module {
  export pure decode_one(value: Any) -> Result[Any, Error]
  export pure decode_history(value: Any, name: Str) -> Result[Any, Error]
}

type ServiceIncidentModule = module {
  export pure decode(value: Any) -> Result[Any, Error]
}

type ServiceCheckModule = module {
  export pure transitions(value: Any, name: Str) -> Result[Any, Error]
  export proc build(service: Any, history: Any, changes: Any?, incident: Any?) -> Result[Any, Error]
}

enum Fetch { Data(Any), Failure(Str, Str), Expired }
type Read = {path: Str, required: Bool, value: Fetch}
type Source = {path: Str, required: Bool}

## One host check observation and its captured statsctl/1 evidence.
export type HostsObservation = {ok: Bool, wire: Map[Any]}

proc module_root() -> Result[Path, Error] {
  let source = module.path() ?? process.script_path()?.resolve() ?? p"stats-check.xsh"
  let local = source.parent()
  if (local / "check_hosts.xsh").exists()? { return Ok(local) }
  let repo = local.parent().parent() / "packages/xsh-statsctl"
  if (repo / "check_hosts.xsh").exists()? { return Ok(repo) }
  fail "statsctl modules not found beside the observer"
}

proc check_hosts_modules() -> Result[CheckHostsModule, Error] {
  module.load(module_root()? / "check_hosts.xsh")?.require(CheckHostsModule)
}

proc services_module() -> Result[ServicesModule, Error] {
  module.load(module_root()? / "services.xsh")?.require(ServicesModule)
}

proc service_incident_module() -> Result[ServiceIncidentModule, Error] {
  module.load(module_root()? / "service_incident.xsh")?.require(ServiceIncidentModule)
}

proc service_check_module() -> Result[ServiceCheckModule, Error] {
  module.load(module_root()? / "service_check.xsh")?.require(ServiceCheckModule)
}

pure valid_origin(url: Map[Any]) -> Bool {
  let scheme = url.get("scheme")?.require(Str)? ?? ""
  let host = url.get("host")?.require(Str)? ?? ""
  if scheme == "https" { return true }
  if scheme != "http" { return false }
  let loopback = host == "127.0.0.1" or host == "localhost" or host == "[::1]"
  let tailnet = host.ends_with(".t" + "s.net") or (!("." in host) and !(":" in host) and !loopback)
  loopback or tailnet
}

proc resolve_origin() -> Result[Str, Error] {
  let raw = env.get("STATS_URL") ?? DEFAULT_ORIGIN
  let parsed = net.parse_url(raw) ?? { |_| fail f"origin is not a URL: {raw}" }
  let fields = parsed.require(Map[Any])?
  guard valid_origin(fields) else { fail "origin must be https, or http on loopback or the tailnet" }
  guard (fields.get("username")?.require(Str)? ?? "") == "" and (fields.get("password")?.require(Str)? ?? "") == "" else {
    fail "origin must be a bare scheme, host, and port"
  }
  guard (fields.get("path")?.require(Str)? ?? "") == "/" and fields.get("query")? == null and fields.get("fragment")? == null else {
    fail "origin must be a bare scheme, host, and port"
  }
  let origin = fields.get("origin")?.require(Str)? ?? ""
  guard origin != "" and origin != "null" else { fail "origin must be a bare scheme, host, and port" }
  Ok(origin)
}

pure envelope_base(origin: Str, command: Str, now_ms: Int) -> Map[Any] {
  {schema: "statsctl/1", command: command, generatedAtMs: now_ms, origin: origin, project: null, windows: [],
   pricingRevision: null, measurementRevision: null, coverage: null, units: null, priced: [], excluded: [], warnings: [],
   identities: {deploymentIds: [], versionIds: []}}
}

pure failure_envelope(origin: Str, command: Str, code: Str, message: Str, now_ms: Int) -> Map[Any] {
  envelope_base(origin, command, now_ms).set("error", {code: code, message: message})
}

proc encode_query(value: Str) -> Result[Str, Error] {
  var encoded = ""
  for char in value {
    if char in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._" {
      encoded += char
    } else if char == " " {
      encoded += "+"
    } else {
      let hex = bytes.from_text(char).hex().upper()
      for i in range(hex.byte_len() / 2) { encoded += "%" + hex[i * 2..i * 2 + 2] }
    }
  }
  Ok(encoded)
}

proc remaining_timeout(deadline_ns: Int) -> Result[Duration?, Error] {
  let left = deadline_ns - time.monotonic()?
  if left <= 0 { return Ok(null) }
  let ms = (left + 999999) / 1000000
  let capped = if ms > REQUEST_TIMEOUT_MS { REQUEST_TIMEOUT_MS } else { ms }
  Ok(time.millis(capped))
}

pure html_page(headers: List[Map[Any]], body: Bytes) -> Bool {
  for header in headers {
    if (header.get("name")?.require(Str)? ?? "").lower() == "content-type" and
       "text/html" in (header.get("value")?.require(Str)? ?? "").lower() {
      return true
    }
  }
  let start = body[..if body.len() > 256 { 256 } else { body.len() }].decode_lossy().trim().lower()
  start.starts_with("<!doctype html") or start.starts_with("<html")
}

proc fetch_json(origin: Str, path: Str, deadline_ns: Int) -> Result[Fetch, Error] {
  let url = origin + path
  for attempt in range(3) {
    let remaining = remaining_timeout(deadline_ns)?
    if remaining == null { return Ok(.Expired) }
    let timeout = remaining ?? 1ms
    let request = {url: url, method: "GET", headers: [{name: "Accept", value: "application/json"}], timeout: timeout,
      redirects: 0, redirect_limit: "return", max_body_bytes: JSON_BODY_LIMIT, truncate_body: true}
    let answered = net.request(request)
    if time.monotonic()? >= deadline_ns { return Ok(.Expired) }
    if answered is Err(_) {
      let failure = answered
      var retryable = false
      var code = "network"
      var message = "request failed before a response"
      match failure {
        Ok(_) => (),
        Err(NetError.Timeout {..}) => { code = "timeout"; message = f"request exceeded {REQUEST_TIMEOUT_MS} ms" },
        Err(_) => { retryable = true },
      }
      if attempt < 2 and retryable {
        let left = deadline_ns - time.monotonic()?
        if left <= 0 { return Ok(.Expired) }
        let multiplier = if attempt == 0 { 1 } else { 2 }
        let delay = (bytes.unpack_le(random.bytes(2)?, 2)? % (250 * multiplier + 1)) * 1000000
        if delay >= left { time.sleep(time.millis((left + 999999) / 1000000)) } else { time.sleep(time.millis(delay / 1000000)) }
        continue
      }
      return Ok(.Failure(code, message))
    }
    let response = answered?
    if response.status in [502, 503, 504] and attempt < 2 {
      let left = deadline_ns - time.monotonic()?
      if left <= 0 { return Ok(.Expired) }
      let multiplier = if attempt == 0 { 1 } else { 2 }
      let delay = (bytes.unpack_le(random.bytes(2)?, 2)? % (250 * multiplier + 1)) * 1000000
      if delay >= left { time.sleep(time.millis((left + 999999) / 1000000)) } else { time.sleep(time.millis(delay / 1000000)) }
      continue
    }
    if response.truncated { return Ok(.Failure("body_too_large", f"response is larger than {JSON_BODY_LIMIT} bytes")) }
    let status = response.status
    if status >= 300 and status < 400 {
      return Ok(.Failure("redirect", f"{path} answered {status}, a redirect that is not followed; the session is not signed in to {origin}"))
    }
    if status == 401 or status == 403 { return Ok(.Failure("unauthorized", f"{path} answered {status}")) }
    if status < 200 or status >= 300 {
      return Ok(.Failure(if status == 404 { "not_found" } else { f"http_{status}" }, f"{path} answered {status}"))
    }
    let headers = [header.require(Map[Any])? for header in response.headers]
    if html_page(headers, response.body) {
      return Ok(.Failure("login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}"))
    }
    let body = response.body.utf8() ?? null
    if body == null { return Ok(.Failure("malformed_json", f"{path} did not return valid JSON")) }
    let parsed = json.decode(body ?? "")
    if parsed is Err(_) { return Ok(.Failure("malformed_json", f"{path} did not return valid JSON")) }
    return Ok(.Data(parsed?))
  }
  Ok(.Failure("network", "request failed before a response"))
}

proc retired_lookup(origin: Str, name: Str, deadline_ns: Int) -> Result[Any?, Error] {
  let query = encode_query(name)?
  let path = f"/api/v1/hosts/retired?name={query}&limit=1"
  let fetched = fetch_json(origin, path, deadline_ns)?
  let result: Any? = match fetched {
    Data(value) => value.require(Any?) ?? null,
    Failure(code, message) => failure_envelope(origin, "check hosts", code, message, time.now()),
    Expired => null,
  }
  Ok(result)
}

## Run the incumbent check hosts read in-process against STATS_URL or the default origin.
export proc check_hosts(hosts: Str, timeout = 60s) -> Result[HostsObservation, Error] {
  let deadline_ns = time.monotonic()? + timeout / 1ms * 1000000
  let origin = match resolve_origin() {
    Ok(value) => value,
    Err(problem) => {
      let envelope = failure_envelope(DEFAULT_ORIGIN, "check hosts", "usage", problem.message, time.now())
      return Ok(HostsObservation(ok: false, wire: {ok: false, result: envelope}))
    },
  }
  let names = [item.trim() for item in hosts.split(",")]
  var seen: Set[Str] = set.empty()
  var valid_names = !names.is_empty()
  for name in names {
    if name == "" or name in seen { valid_names = false }
    seen = seen.add(name)
  }
  if !valid_names {
    let envelope = failure_envelope(origin, "check hosts", "usage", "--hosts must list distinct, nonempty names", time.now())
    return Ok(HostsObservation(ok: false, wire: {ok: false, result: envelope}))
  }
  let fetched = fetch_json(origin, "/api/v1/hosts", deadline_ns)?
  let data: Any = match fetched {
    Data(value) => value,
    Failure(code, message) => {
      let envelope = failure_envelope(origin, "check hosts", code, message, time.now())
      return Ok(HostsObservation(ok: false, wire: {ok: false, result: envelope}))
    },
    Expired => { return Ok(HostsObservation(ok: false, wire: {ok: false})) },
  }
  let module = check_hosts_modules()?
  let roster: Any = match module.decode(data) {
    Ok(value) => value,
    Err(problem) => {
      let envelope = failure_envelope(origin, "check hosts", "contract", f"/api/v1/hosts did not match the telemetry contract: {problem.message}", time.now())
      return Ok(HostsObservation(ok: false, wire: {ok: false, result: envelope}))
    },
  }
  let now = time.now()
  var entries: List[Map[Any]] = []
  var all_reporting = true
  let retired_count = roster.require(Map[Any])?.get("retired")?.require(Int?)? ?? 0
  for name in names {
    let report = module.judge(name, roster, null, now).require(Map[Any])?
    var state = module.state_text(report.get("state")?)
    var last = report.get("last")?
    let max_age = report.get("max_age")?
    if state == "missing" and retired_count > 0 {
      let retired = retired_lookup(origin, name, deadline_ns)?
      if retired == null { return Ok(HostsObservation(ok: false, wire: {ok: false})) }
      let page = retired ?? {}
      if let Ok(fields) = page.require(Map[Any]) {
        if "error" in fields {
          return Ok(HostsObservation(ok: false, wire: {ok: false, result: fields}))
        }
      }
      let items = match module.retired_page(page) {
        Ok(value) => value.require(List[Int?])?,
        Err(problem) => {
          let path = f"/api/v1/hosts/retired?name={encode_query(name)?}&limit=1"
          let envelope = failure_envelope(origin, "check hosts", "contract", f"{path} did not match the telemetry contract: {problem.message}", time.now())
          return Ok(HostsObservation(ok: false, wire: {ok: false, result: envelope}))
        },
      }
      if !items.is_empty() {
        state = "retired"
        last = items[0]
      }
    }
    if state != "reporting" { all_reporting = false }
    var row: Map[Any] = {name: name, state: state, lastReceivedAtMs: last}
    if max_age != null { row = row.set("maxAgeMs", max_age) }
    entries += [row]
  }
  let raw_warnings = module.warnings(names, roster) ?? { |_| Ok([]) }
  var warnings: List[Map[Any]] = []
  if let Ok(rows) = raw_warnings.require(List[Map[Any]]) {
    for warning in rows {
      warnings += [{code: "cadence_mismatch", message: warning.get("message")?.require(Str)?}]
    }
  }
  var envelope = envelope_base(origin, "check hosts", time.now()).set("payload", {maxAgeMs: 120000, hosts: entries})
  if !warnings.is_empty() { envelope = envelope.set("warnings", warnings) }
  Ok(HostsObservation(ok: all_reporting, wire: {ok: all_reporting, result: envelope}))
}

proc service_reads(origin: Str, name: Str, deadline_ns: Int) -> Result[List[Read], Error] {
  let base = f"/api/v1/services/{name}"
  let requested: List[Source] = [
    {path: base, required: true},
    {path: f"{base}/deployments", required: true},
    {path: f"{base}/health/transitions", required: false},
    {path: f"/api/observe/{name}/external/incident", required: false},
  ]
  let values = try {
    requested |> par-map(jobs: 4) { |item| fetch_json(origin, item.path, deadline_ns)? } |> collect()
  }
  let responses = match values {
    Ok(list) => list,
    Err(problem) => { return Err(problem) },
  }
  var reads: List[Read] = []
  for index in range(requested.len()) {
    reads += [Read(path: requested[index].path, required: requested[index].required, value: responses[index])]
  }
  Ok(reads)
}

## Run the incumbent service check reads in-process and return its statsctl/1
## envelope. Null means the bounded invocation expired before producing evidence.
export proc service_envelope(service: Str, timeout = 60s) -> Result[Map[Any]?, Error] {
  let deadline_ns = time.monotonic()? + timeout / 1ms * 1000000
  let origin = match resolve_origin() {
    Ok(value) => value,
    Err(problem) => { return Ok(failure_envelope(DEFAULT_ORIGIN, "service check", "usage", problem.message, time.now())) },
  }
  let reads = service_reads(origin, service, deadline_ns)?
  for read in reads {
    if read.required {
      if read.value is Expired { return Ok(null) }
      if let Failure(code, message) = read.value {
        return Ok(failure_envelope(origin, "service check", code, message, time.now()))
      }
    }
  }
  let config_data = match reads[0].value {
    Data(value) => value,
    else => { return Ok(null) },
  }
  let history_data = match reads[1].value {
    Data(value) => value,
    else => { return Ok(null) },
  }
  let services = services_module()?
  let base = f"/api/v1/services/{service}"
  let config_value: Any = match services.decode_one(config_data) {
    Ok(value) => value,
    Err(problem) => { return Ok(failure_envelope(origin, "service check", "contract", f"{base} did not match the telemetry contract: {problem.message}", time.now())) },
  }
  let described = config_data.require(Map[Any])?.get("name")?.require(Str)? ?? ""
  if described != service {
    return Ok(failure_envelope(origin, "service check", "contract", f"{base} described service {described}", time.now()))
  }
  let history_path = f"{base}/deployments"
  let history: Any = match services.decode_history(history_data, service) {
    Ok(value) => value,
    Err(problem) => { return Ok(failure_envelope(origin, "service check", "contract", f"{history_path} did not match the telemetry contract: {problem.message}", time.now())) },
  }
  let checker = service_check_module()?
  var changes: Any? = null
  if let Data(changes_data) = reads[2].value {
    if let Ok(value) = checker.transitions(changes_data, service) {
      changes = value.require()?
    }
  }
  var incident: Any? = null
  if let Data(incident_data) = reads[3].value {
    let incidents = service_incident_module()?
    if let Ok(value) = incidents.decode(incident_data) {
      incident = value.require()?
    }
  }
  let built: Any = match checker.build(config_value, history, changes, incident) {
    Ok(value) => value,
    Err(problem) => { return Ok(failure_envelope(origin, "service check", "contract", problem.message, time.now())) },
  }
  let rendered = built.require(Map[Any])?
  let payload = rendered.get("payload")?.require(Map[Any])?
  Ok(envelope_base(origin, "service check", time.now()).set("payload", payload))
}
