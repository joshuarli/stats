##! Authenticated project registry and collector/deployment summary.
use transport

type Probe = {name: Str, url: Str}
enum WorkerBilling: Str { RequestsAndCpu = "requests-and-cpu", CpuOnly = "cpu-only" }
type Project = {id: Str, name: Str, worker: Str, workerBilling: WorkerBilling, buckets: List[Str], durableObjectNamespaces: List[Str], d1Databases: List[Str], probes: List[Probe]}
type JsonPart = {text: Str, next: Int}
type JsonEntry = {key: Str, value: Str}
type Run = {at_ms: Int, ok: Int, detail: Str}
type Success = {at_ms: Int}
type Payload = {payload: Str}
type Version = {id: Str}
type Deployment = {versions: List[Version]}

const ID = rx"\A[a-z][a-z0-9-]{0,31}\z"
const WORKER = rx"\A[a-z0-9][a-z0-9_-]{0,62}\z"
const BUCKET = rx"\A[a-z0-9][a-z0-9-]{1,62}\z"
const NAMESPACE = rx"\A[0-9a-f]{32}\z"
const DATABASE = rx"\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z"

pure json_space(text: Str, start: Int, length: Int) -> Int {
  var i = start
  while i < length and text[i..i + 1] in " \t\r\n" { i += 1 }
  i
}

pure json_string(text: Str, start: Int, length: Int) -> Result[JsonPart, Error] {
  fail "expected JSON string" if start >= length or text[start..start + 1] != "\""
  var i = start + 1
  var escaped = false
  var closed = false
  while i < length {
    let char = text[i..i + 1]
    i += 1
    if escaped { escaped = false } else if char == "\\" { escaped = true } else if char == "\"" { closed = true; break }
  }
  fail "unterminated JSON string" unless closed
  Ok(JsonPart(text: text[start..i], next: i))
}

# Node's JSON.parse keeps the last value of a duplicate object key, while the
# XSH decoder rejects duplicates. Rewrite only those duplicate members away and
# leave grammar, numbers and strings for the strict decoder to validate.
pure json_value(text: Str, start: Int, length: Int) -> Result[JsonPart, Error] {
  let i = json_space(text, start, length)
  fail "expected JSON value" if i >= length
  let char = text[i..i + 1]
  if char == "\"" { return json_string(text, i, length) }
  if char == "{" { return json_object(text, i, length) }
  if char == "[" { return json_array(text, i, length) }
  var end = i
  while end < length and !(text[end..end + 1] in " \t\r\n,]}") { end += 1 }
  fail "expected JSON value" if end == i
  Ok(JsonPart(text: text[i..end], next: end))
}

pure json_object(text: Str, start: Int, length: Int) -> Result[JsonPart, Error] {
  var i = json_space(text, start + 1, length)
  if i < length and text[i..i + 1] == "}" { return Ok(JsonPart(text: "{}", next: i + 1)) }
  var entries: List[JsonEntry] = []
  while true {
    i = json_space(text, i, length)
    fail "expected object key" if i >= length or text[i..i + 1] != "\""
    let key_part = json_string(text, i, length)?
    let key = json.decode(key_part.text)?.require(Str)?
    i = json_space(text, key_part.next, length)
    fail "expected colon" if i >= length or text[i..i + 1] != ":"
    let value = json_value(text, i + 1, length)?
    var replaced = false
    var next_entries: List[JsonEntry] = []
    for entry in entries {
      if entry.key == key {
        next_entries += [JsonEntry(key: key, value: value.text)]
        replaced = true
      } else {
        next_entries += [entry]
      }
    }
    if !replaced { next_entries += [JsonEntry(key: key, value: value.text)] }
    entries = next_entries
    i = json_space(text, value.next, length)
    fail "expected comma or closing brace" if i >= length
    let char = text[i..i + 1]
    if char == "," { i += 1; continue }
    fail "expected closing brace" unless char == "}"
    i += 1
    break
  }
  let parts = [json.encode(entry.key)? + ":" + entry.value for entry in entries]
  Ok(JsonPart(text: "{" + parts.join(",") + "}", next: i))
}

pure json_array(text: Str, start: Int, length: Int) -> Result[JsonPart, Error] {
  var i = json_space(text, start + 1, length)
  if i < length and text[i..i + 1] == "]" { return Ok(JsonPart(text: "[]", next: i + 1)) }
  var items: List[Str] = []
  while true {
    let item = json_value(text, i, length)?
    items += [item.text]
    i = json_space(text, item.next, length)
    fail "expected comma or closing bracket" if i >= length
    let char = text[i..i + 1]
    if char == "," { i += 1; continue }
    fail "expected closing bracket" unless char == "]"
    i += 1
    break
  }
  Ok(JsonPart(text: "[" + items.join(",") + "]", next: i))
}

pure last_key_wins(text: Str) -> Result[Str, Error] {
  let length = text.count_chars()
  let value = json_value(text, 0, length)?
  fail "trailing JSON data" if json_space(text, value.next, length) != length
  Ok(value.text)
}

pure registry(text: Str?) -> Result[List[Project], Error] {
  fail "missing project registry" when text == null
  let projects = json.decode(last_key_wins(text)?)?.require_exact(List[Project])?
  var ids = []
  for project in projects {
    fail "invalid project id" if !ID.matches(project.id) or project.id in ids
    ids += [project.id]
    # JavaScript counts UTF-16 code units, not Unicode scalar values.
    var units = 0
    for i in range(project.name.count_chars()) {
      units += if project.name[i..i + 1].byte_len() == 4 { 2 } else { 1 }
    }
    fail "invalid project name" if units == 0 or units > 64 or project.name.trim() != project.name
    fail "invalid worker" unless WORKER.matches(project.worker)
    fail "too many resources" if project.buckets.len() > 8 or project.durableObjectNamespaces.len() > 8 or project.d1Databases.len() > 8 or project.probes.len() > 8
    var buckets = []
    for value in project.buckets {
      fail "invalid bucket" if !BUCKET.matches(value) or value in buckets
      buckets += [value]
    }
    var namespaces = []
    for value in project.durableObjectNamespaces {
      fail "invalid namespace" if !NAMESPACE.matches(value) or value in namespaces
      namespaces += [value]
    }
    var databases = []
    for value in project.d1Databases {
      fail "invalid database" if !DATABASE.matches(value) or value in databases
      databases += [value]
    }
    var probes = []
    for probe in project.probes {
      fail "invalid probe name" if !ID.matches(probe.name) or probe.name in probes
      probes += [probe.name]
      let url = net.parse_url(probe.url)?
      fail "invalid probe url" if url.scheme != "https" or url.username != "" or url.password != "" or (url.fragment != null and url.fragment != "")
    }
  }
  Ok(projects)
}

proc collector(db: SqliteDb, now_ms: Int) -> Result[Str, Error] {
  let runs = sqlite.rows(db, "SELECT at_ms, ok, detail FROM collector_runs ORDER BY id DESC LIMIT 1")?.require(List[Run])?
  let successes = sqlite.rows(db, "SELECT at_ms FROM collector_runs WHERE ok = 1 ORDER BY id DESC LIMIT 1")?.require(List[Success])?
  let last = if runs.is_empty() { null } else { runs[0].at_ms }
  let success = if successes.is_empty() { null } else { successes[0].at_ms }
  let error = if !runs.is_empty() and runs[0].ok == 0 { runs[0].detail } else { null }
  let stale = if let at = success { now_ms.float() - at.float() >= 900000.0 } else { true }
  json.encode({lastRunAtMs: last, lastSuccessAtMs: success, lastError: error, stale})
}

proc latest(db: SqliteDb, project: Project, now_ms: Int) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT payload FROM project_deployments WHERE project = ? AND worker = ? AND at_ms >= ? ORDER BY at_ms DESC, id LIMIT 1", [project.id, project.worker, now_ms - 2592000000])?.require(List[Payload])?
  return Ok(r"""{"status":"none"}""") when rows.is_empty()
  let value = json.decode(rows[0].payload)?
  let deployment = value.require(Deployment)?
  let versions: List[Str] = collect {
    for version in deployment.versions {
      let items = sqlite.rows(db, "SELECT payload FROM project_deployment_versions WHERE project = ? AND worker = ? AND id = ?", [project.id, project.worker, version.id])?.require(List[Payload])?
      for item in items { yield json.encode(json.decode(item.payload)?)? }
    }
  }
  Ok(f"""{{"status":"available","deployment":{json.encode(value)?},"versions":[{versions.join(",")}]}}""")
}

proc listing(db: SqliteDb, projects: List[Project], now_ms: Int) -> Result[Str, Error] {
  let health = collector(db, now_ms)?
  let entries: List[Str] = collect {
    for project in projects {
      let deployment = latest(db, project, now_ms) ?? r"""{"status":"unavailable"}"""
      let base = json.encode(project)?
      yield f"{base[..-1]},\"collector\":{health},\"latestDeployment\":{deployment}}}"
    }
  }
  Ok(f"[{entries.join(",")}]")
}

## Return the inner response for an authenticated GET with explicit registry and clock.
export proc response(database: Path, projects: Str?, now_ms: Int) -> Result[transport.Response, Error] {
  fail "unsafe project list clock" if now_ms < -9007196662740991 or now_ms > 9007199254740991
  guard let parsed = registry(projects) else {
    return Ok(transport.Response(status: 503, media: "application/json", body: bytes.from_text(r"""{"error":{"code":"unavailable","message":"project configuration is invalid"}}"""), retry_after_seconds: null))
  }
  with db = sqlite.open(database, mode: .ReadOnly)? {
    defer { if db.in_transaction() { db.rollback() } }
    db.begin()
    let result = listing(db, parsed, now_ms)
    let status = if result is Ok(_) { 200 } else { 500 }
    let body = if let Ok(value) = result { value } else { r"""{"error":{"code":"internal","message":"internal error"}}""" }
    transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
  }?
}
