##! Read project discovery through an authenticated loopback proxy.
type Probe = {name: Str, url: Str}
type Collector = {lastRunAtMs: Int?, lastSuccessAtMs: Int?, lastError: Str?, stale: Bool}
type Project = {
  id: Str, name: Str, worker: Str, workerBilling: Str, buckets: List[Str],
  durableObjectNamespaces: List[Str], d1Databases: List[Str], probes: List[Probe], collector: Collector,
}

const PATH = "/api/v1/projects"

# The reference decoder limits strings in UTF-16 code units.
pure width(text: Str) -> Int {
  var units = 0
  for char in text {
    units = units + (if char.byte_len() == 4 { 2 } else { 1 })
  }
  units
}

pure valid(items: List[Project]) -> Bool {
  if items.len() > 256 { return false }
  var seen: List[Str] = []
  for item in items {
    if item.id in seen or width(item.id) > 32 or width(item.name) > 128 or width(item.worker) > 63 { return false }
    seen = seen.push(item.id)
    if !(item.workerBilling in ["requests-and-cpu", "cpu-only"]) or item.probes.len() > 64 { return false }
    for probe in item.probes {
      if width(probe.name) > 128 or width(probe.url) > 2048 { return false }
    }
    for group in [item.buckets, item.durableObjectNamespaces, item.d1Databases] {
      if group.len() > 256 { return false }
      for value in group {
        if width(value) > 256 { return false }
      }
    }
    let state = item.collector
    if width(state.lastError ?? "") > 1024 { return false }
    for stamp in [state.lastRunAtMs, state.lastSuccessAtMs] {
      if let ms = stamp {
        if ms < 0 or ms > 9007199254740991 { return false }
      }
    }
  }
  true
}

proc table(items: List[Project]) -> Result[Unit, Error] {
  if items.is_empty() {
    print "no projects configured"
    return Ok()
  }
  var projects = 7
  var workers = 6
  for item in items {
    if width(item.id) > projects { projects = width(item.id) }
    if width(item.worker) > workers { workers = width(item.worker) }
  }
  var rows = [["project", "worker", "collector", "last success"]]
  for item in items {
    let state = item.collector
    let last = if let ms = state.lastSuccessAtMs { time.format_ms(ms, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)? } else { "never" }
    rows = rows.push([item.id, item.worker, if state.stale { "stale" } else { "fresh" }, last])
  }
  for row in rows {
    print (row[0] + " ".repeat(projects + 2 - width(row[0]))? + row[1] + " ".repeat(workers + 2 - width(row[1]))? + row[2] + " ".repeat(11 - width(row[2]))? + row[3])
  }
  Ok()
}

proc envelope(origin: Str) -> Map[Any] {
  {schema: "statsctl/1", command: "projects", generatedAtMs: time.now(), origin: origin, project: null,
   windows: [], pricingRevision: null, measurementRevision: null, coverage: null, units: null,
   priced: [], excluded: [], warnings: [], identities: {deploymentIds: [], versionIds: []}}
}

proc reject(origin: Str, machine: Bool, code: Str, message: Str, status: Int) -> Result[Int, Error] {
  if machine {
    print (json.encode(envelope(origin).set("error", {code: code, message: message}))?)
  } else {
    eprint $message
  }
  Ok(status)
}

## List configured projects in text or statsctl/1 form.
export proc read(origin: Str, machine: Bool) -> Result[Int, Error] {
  let url = origin + PATH
  let request = {url: url, method: "GET", headers: [{name: "Accept", value: "application/json"}],
    timeout: 15s, redirects: 0, redirect_limit: "return", max_body_bytes: 1048576, truncate_body: true}
  var result = net.request(request)
  for limit in [250, 500] {
    let retryable = match result {
      Ok(response) => !response.truncated and response.status in [502, 503, 504]
      Err(NetError.Timeout) => false
      Err(_) => true
    }
    if !retryable { break }
    let delay = bytes.unpack_le(random.bytes(2)?, 2)? * limit / 65536
    time.sleep(time.millis(delay))?
    result = net.request(request)
  }
  if result is Err(NetError.Timeout) { return reject(origin, machine, "timeout", "request exceeded 15000 ms", 4) }
  guard let reply = result else {
    return reject(origin, machine, "network", "request failed before a response", 4)
  }
  if reply.truncated { return reject(origin, machine, "body_too_large", "response is larger than 1048576 bytes", 4) }
  let status = reply.status
  if status >= 300 and status < 400 {
    return reject(origin, machine, "redirect", f"{PATH} answered {status}, a redirect that is not followed; the session is not signed in to {origin}", 3)
  }
  if status == 401 or status == 403 { return reject(origin, machine, "unauthorized", f"{PATH} answered {status}", 3) }
  if status < 200 or status >= 300 {
    return reject(origin, machine, if status == 404 { "not_found" } else { f"http_{status}" }, f"{PATH} answered {status}", 4)
  }
  let body = reply.body.utf8() ?? ""
  let head = body.trim().lower()
  if head.starts_with("<html") or head.starts_with("<!doctype html") or
      [h for h in reply.headers if h.name.lower() == "content-type" and "text/html" in h.value.lower()].len() > 0 {
    return reject(origin, machine, "login_page", f"{PATH} answered an HTML page instead of data; the session is not signed in to {origin}", 3)
  }
  guard let data = json.decode(body) else { return reject(origin, machine, "malformed_json", f"{PATH} did not return valid JSON", 4) }
  guard let items = data.require(List[Project]) else { return reject(origin, machine, "contract", f"{PATH} did not match the telemetry contract", 4) }
  if !valid(items) { return reject(origin, machine, "contract", f"{PATH} did not match the telemetry contract", 4) }
  # XSH treats absent optional fields as null. The HTTP contract requires each key.
  for row in data.require(List[Map[Any]])? {
    let state = row.get("collector")?.require(Map[Any])?
    for key in ["lastError", "lastRunAtMs", "lastSuccessAtMs"] {
      if !(key in state) { return reject(origin, machine, "contract", f"{PATH} did not match the telemetry contract", 4) }
    }
  }
  let ordered = items |> sort-by .id |> collect()
  if machine {
    print (json.encode(envelope(origin).set("payload", {projects: ordered}))?)
  } else {
    table(ordered)?
  }
  Ok(0)
}
