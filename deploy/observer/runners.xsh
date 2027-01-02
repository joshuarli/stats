##! Runner webhook delivery, GitHub Actions scans and loopback health rendering.

use outbox_state as outbox

const RUNNER_CONDITIONS = ["smolrunners", "smolrunners-worker"]
const GITHUB_BASE = "https://api.github.com"
const SCAN_INTERVAL_MS = 40000
const SCAN_FRESH_MS = 55000
const STALL_MS = 60000

type Scan = {key: Str, lane: Map[Any], labels: List[Str], next: Int?, running: Bool, completed: Bool, jobs: List[Map[Any]]?, expires: Int?}
## One active lane key and its policy labels.
export type LaneSpec = {key: Str, lane: Map[Any], labels: List[Str], name: Str}
## One published scan status written by a scan worker.
export type ScanStatus = {key: Str, lane_name: Str, next_ms: Int, has_result: Bool, jobs: List[Map[Any]]?, expires_ms: Int?}
## Queue demand computed from published scan statuses.
export type SnapshotOutcome = {sample: Map[Any], waiting: Map[Int], lane_order: List[Str]}
## One lane scan result and its updated in-memory token cache.
export type ActionsOutcome = {state: ActionsState, jobs: List[Map[Any]]}
type ActionPage = {rows: List[Map[Any]], state: ActionsState}
type Token = {owner: Str, token: Str, until: Int}
type Started = {index: Int, at: Int}
type Header = {name: Str, value: Str}
type Check = {status: Str, detail: Str}
type HealthBody = {service: Str, status: Str, checks: Map[Check]}
type HealthReply = {status: Int, body: HealthBody}

## Captured in-process GitHub app credentials and token cache.
export type ActionsState = {config: Any, base: Str, tokens: List[Token]}
## Per-observer queue scan schedule, stall clock and lane order.
export type QueueState = {scans: List[Scan], waiting: Map[Int], lane_order: List[Str]}
## Result of one queue observation step and its updated state.
export type QueueResult = {state: QueueState, sample: Map[Any]}
type TokenResult = {tokens: List[Token], token: Str}
## Page reader supplied to queued job scans.
export type Reader = proc(repo: Str, path: Str, timeout: Duration) [fs, net, process, time, error] -> Result[Any, Error]
## Result of one Actions API read and its updated token cache.
export type ActionRead = {state: ActionsState, value: Any}

## Write one diagnostic line to the process standard error descriptor.
export proc warn(text: Str) [net, process] -> Result[Unit, Error] {
  unix.write_all_fd(2, bytes.from_text(text + "\n"))
}

pure member(fields: Map[Any], key: Str) -> Any? {
  (fields.get(key) ?? null).require(Any?) ?? null
}

pure as_bool(value: Any?) -> Bool {
  guard value != null else { return false }
  value.require(Bool) is Ok(true)
}

pure as_str(value: Any?) -> Result[Str?, Error] {
  guard value != null else { return Ok(null) }
  Ok(value.require(Str)?)
}

pure safe_str(value: Any?) -> Str {
  guard value != null else { return "" }
  match value.require(Str) {
    Ok(text) => text,
    Err(_) => "",
  }
}

pure as_int(value: Any?) -> Result[Int?, Error] {
  guard value != null else { return Ok(null) }
  Ok(value.require(Int)?)
}

pure as_str_list(value: Any?) -> Result[List[Str], Error] {
  guard value != null else { return Ok([]) }
  match value.require(List[Str]) {
    Ok(rows) => Ok(rows),
    Err(_) => { fail "invalid string list" },
  }
}

proc iso_now() -> Result[Str, Error] {
  time.format_ms(time.now(), "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)
}

pure b64url(data: Bytes) -> Str {
  let standard = data.base64()
  var output = ""
  for char in standard {
    if char == "+" { output += "-" } else if char == "/" { output += "_" } else if char == "=" { break } else { output += char }
  }
  output
}

proc uuid_v4() -> Result[Str, Error] {
  var raw = random.secure_bytes(16)?
  raw = bytes.with_bytes(raw, 6, b"\x40") ?? raw
  raw = bytes.with_bytes(raw, 8, b"\x80") ?? raw
  let hex = raw.hex()
  Ok(f"{hex[0..8]}-{hex[8..12]}-{hex[12..16]}-{hex[16..20]}-{hex[20..32]}")
}

## Read and validate the single HTTPS runner webhook destination.
export proc webhook_url(file: Path) [fs, error] -> Result[Str, Error] {
  let text = file.read_text()?.trim()
  let parsed = net.parse_url(text) ?? { |_| fail "invalid runner webhook file" }
  let fields = parsed.require(Map[Any])?
  let scheme = as_str(member(fields, "scheme"))? ?? ""
  let user = as_str(member(fields, "username"))? ?? ""
  let password = as_str(member(fields, "password"))? ?? ""
  let fragment = member(fields, "fragment")
  let href = as_str(member(fields, "href"))? ?? ""
  guard scheme == "https" and user == "" and password == "" and fragment == null and href != "" else {
    fail "invalid runner webhook file"
  }
  Ok(href)
}

## Record one observer condition transition, pending only for runner alerts when a webhook is configured.
export proc transition(dir: Path, condition: Str, failed: Bool, webhook: Str?, now_ms: Int? = null) [env, fs, time, error] -> Result[Unit, Error] {
  let at = if let value = now_ms { time.format_ms(value, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)? } else { iso_now()? }
  let send = webhook != null and condition in RUNNER_CONDITIONS
  let id = if send { uuid_v4()? } else { null }
  outbox.transition(dir, condition, failed, send, at, id)
}

proc post_webhook(webhook: Str, record: Map[Any]) -> Result[Bool, Error] {
  let id = as_str(member(record, "id"))? ?? ""
  let body = json.encode(record)?
  let opened = net.open({
    url: webhook, method: "POST",
    headers: [{name: "content-type", value: "application/json"}, {name: "idempotency-key", value: id}],
    body: bytes.from_text(body), timeout: 8s, redirects: 0, redirect_limit: "error",
  })
  if opened is Err(_) { return Ok(false) }
  let response = opened?
  let status = response.status
  let _ = response.close()
  Ok(status >= 200 and status < 300)
}

proc pending_record(alert: Any) -> Result[Map[Any], Error] {
  let encoded = json.encode(alert)?
  let fields = json.decode(encoded)?.require(Map[Any])?
  let id = as_str(member(fields, "id"))? ?? ""
  let at = as_str(member(fields, "at"))? ?? ""
  let condition = as_str(member(fields, "condition"))? ?? ""
  let transition = as_str(member(fields, "transition"))? ?? ""
  let record: Map[Any] = {id: id, at: at, condition: condition, transition: transition, text: f"{condition} {transition} at {at}"}
  Ok(record)
}

proc flush_one(dir: Path, webhook: Str, now_ms: Int?) -> Result[Bool, Error] {
  let state = outbox.reconstruct(dir)?
  if state.pending.is_empty() { return Ok(true) }
  let alert: Any = state.pending[0]
  let record = pending_record(alert)?
  let delivered = post_webhook(webhook, record)?
  if !delivered { return Ok(false) }
  let at = if let value = now_ms { time.format_ms(value, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)? } else { iso_now()? }
  let _ = outbox.complete(dir, true, at)?
  Ok(true)
}

## Deliver pending runner alerts in order, stopping at the first failure.
export proc flush(dir: Path, webhook: Str, now_ms: Int? = null) [fs, net, time, error] -> Result[Bool, Error] {
  loop {
    let before = outbox.reconstruct(dir)?
    if before.pending.is_empty() { return Ok(true) }
    let ok = flush_one(dir, webhook, now_ms)?
    return Ok(false) unless ok
    let after = outbox.reconstruct(dir)?
    if after.pending.len() >= before.pending.len() { return Ok(false) }
  }
  Ok(true)
}

## Deliver pending runner alerts forever at the incumbent retry cadence.
export proc delivery_loop(dir: Path, webhook: Str) [fs, net, process, time, error] -> Result[Unit, Error] {
  loop {
    let result = flush(dir, webhook)
    if result is Err(_) {
      let _ = warn("runner receipt write failed")
      exit 1
    }
    let ok = result?
    if !ok { let _ = warn("runner alert delivery failed, retrying") }
    time.sleep(if ok { 2s } else { 30s })
  }
}

proc parse_iso_ms(text: Str) -> Result[Int?, Error] {
  if !rx"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$".matches(text) { return Ok(null) }
  let year = text[0..4] as Int
  let month = text[5..7] as Int
  let day = text[8..10] as Int
  let hour = text[11..13] as Int
  let minute = text[14..16] as Int
  let second = text[17..19] as Int
  let ns = match time.from_calendar(year, month, day, hour: hour, minute: minute, second: second, utc: true) {
    Ok(value) => value,
    Err(_) => { return Ok(null) },
  }
  var fraction = 0
  if text.count_chars() > 20 {
    var digits = text[20..text.count_chars() - 1]
    while digits.byte_len() < 3 { digits += "0" }
    fraction = digits[0..3] as Int
  }
  Ok(ns / 1000000 + fraction)
}

pure enum_text(value: Any) -> Result[Str, Error] {
  let encoded = json.encode(value)?
  json.decode(encoded)?.require(Str)
}

pure safe_reason(value: Any?) -> Str {
  guard value != null else { return "" }
  if let Ok(text) = value.require(Str) { return text }
  match enum_text(value) {
    Ok(text) => text,
    Err(_) => "",
  }
}

proc sign_jwt(key_path: Path, data: Str) -> Result[Bytes, Error] {
  let captured = process.capture(process.command_argv("openssl", ["openssl", "dgst", "-sha256", "-sign", key_path.display(), "-binary"],
    stdin: bytes.from_text(data)), max_output: 65536)
  guard let result = captured else { fail "signing failed" }
  if !result.status.ok { fail "signing failed" }
  Ok(result.stdout)
}

proc github_request(base: Str, path: Str, token: Str, method: Str, body: Any?, timeout: Duration) -> Result[Any, Error] {
  let headers: List[Header] = [
    {name: "authorization", value: f"Bearer {token}"},
    {name: "user-agent", value: "stats-observer"},
    {name: "content-type", value: "application/json"},
  ]
  let url = base + "/" + path
  let answered = if body == null {
    net.request({url: url, method: method, headers: headers, timeout: timeout, redirects: 0, redirect_limit: "error"})
  } else {
    net.request({url: url, method: method, headers: headers, body: bytes.from_text(json.encode(body)?), timeout: timeout, redirects: 0, redirect_limit: "error"})
  }
  guard let response = answered else { fail "GitHub request failed" }
  if response.status < 200 or response.status >= 300 { fail f"GitHub HTTP {response.status}" }
  let text = response.body.utf8() ?? ""
  let value = json.decode(text) ?? { |_| fail "invalid GitHub response" }
  Ok(value)
}

pure installation_text(value: Any?) -> Result[Str, Error] {
  guard value != null else { fail "invalid installation" }
  if let Ok(number) = value.require(Int) { return Ok(f"{number}") }
  if let Ok(text) = value.require(Str) {
    guard text != "" else { fail "invalid installation" }
    return Ok(text)
  }
  fail "invalid installation"
}

proc renew_grant(base: Str, app: Map[Any]) -> Result[Map[Any], Error] {
  let client = as_str(member(app, "client"))? ?? ""
  let installation = installation_text(member(app, "installation"))?
  let key = as_str(member(app, "key"))? ?? ""
  let now_s = time.now() / 1000
  let header = b64url(bytes.from_text("{\"alg\":\"RS256\",\"typ\":\"JWT\"}"))
  let payload = b64url(bytes.from_text(f"{{\"iat\":{now_s - 60},\"exp\":{now_s + 480},\"iss\":{json.encode(client)?}}}"))
  let signed = f"{header}.{payload}"
  let signature = sign_jwt(fp"{key}", signed)?
  let jwt = f"{signed}.{b64url(signature)}"
  let permissions: Map[Any] = {actions: "read"}
  let body: Map[Any] = {permissions: permissions}
  let result = github_request(base, f"app/installations/{installation}/access_tokens", jwt, "POST", body, 8s)?
  let fields = match result.require(Map[Any]) {
    Ok(value) => value,
    Err(_) => { fail "invalid Actions grant" },
  }
  let token = safe_str(member(fields, "token"))
  let permissions_value = member(fields, "permissions")
  var permission_fields: Map[Any] = {}
  if permissions_value != null {
    match permissions_value.require(Map[Any]) {
      Ok(value) => permission_fields = value,
      Err(_) => (),
    }
  }
  let actions = safe_str(member(permission_fields, "actions"))
  let expires_raw = safe_str(member(fields, "expires_at"))
  let expires = parse_iso_ms(expires_raw)?
  if token.trim() == "" or actions != "read" or expires == null or (expires ?? 0) <= time.now() {
    fail "invalid Actions grant"
  }
  let renewed: Map[Any] = {token: token, expires: expires ?? 0}
  Ok(renewed)
}

## Create the GitHub app state for one observer process.
export pure actions_new(config: Any, base = GITHUB_BASE) -> ActionsState {
  ActionsState(config: config, base: base, tokens: [])
}

proc owner_token(base: Str, tokens: List[Token], owner: Str, app: Map[Any]) -> Result[TokenResult, Error] {
  let now_ms = time.now()
  for entry in tokens {
    if entry.owner == owner and entry.until > now_ms { return Ok(TokenResult(tokens: tokens, token: entry.token)) }
  }
  let renewed = renew_grant(base, app)?
  let token = as_str(member(renewed, "token"))? ?? ""
  let expires = as_int(member(renewed, "expires"))? ?? 0
  let remaining = [entry for entry in tokens if entry.owner != owner]
  Ok(TokenResult(tokens: remaining + [Token(owner: owner, token: token, until: expires - 120000)], token: token))
}

## Perform one Actions API read with the supplied app configuration and token cache.
export proc actions_read(state: ActionsState, repo: Str, path: Str, timeout: Duration) [net, process, time, error] -> Result[ActionRead, Error] {
  let owner = repo.split("/")[0]
  let config = state.config.require(Map[Any]) ?? {}
  let app_value = config.get(owner) ?? null
  guard app_value != null else { fail "unconfigured repository" }
  let app = app_value.require(Map[Any])?
  let repositories = as_str_list(member(app, "repositories"))?
  guard repo in repositories else { fail "unconfigured repository" }
  let token_result = owner_token(state.base, state.tokens, owner, app)?
  let value = github_request(state.base, f"repos/{repo}/actions/{path}", token_result.token, "GET", null, timeout)?
  Ok(ActionRead(state: ActionsState(config: state.config, base: state.base, tokens: token_result.tokens), value: value))
}

pure safe_id(value: Int) -> Bool {
  value >= -9007199254740991 and value <= 9007199254740991
}

proc encode_branch(value: Str) -> Result[Str, Error] {
  let allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
  let hex = "0123456789ABCDEF"
  var output = ""
  for byte in bytes.from_text(value) {
    if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or byte in [45, 95, 46, 33, 126, 42, 39, 40, 41] {
      var index = 0
      for candidate in bytes.from_text(allowed) {
        if candidate == byte { output += allowed[index..index + 1]; break }
        index += 1
      }
    } else {
      output += f"%{hex[byte / 16..byte / 16 + 1]}{hex[byte % 16..byte % 16 + 1]}"
    }
  }
  Ok(output)
}

proc valid_job_date(value: Str) -> Result[Bool, Error] {
  let size = value.byte_len()
  return false when size < 20 or size > 30
  if value[4..5] != "-" or value[7..8] != "-" or value[10..11] != "T" or value[13..14] != ":" or value[16..17] != ":" or value[size - 1..size] != "Z" { return false }
  return false when size > 20 and (size < 22 or value[19..20] != ".")
  let raw = bytes.from_text(value)
  for i in range(size) {
    if i in [4, 7, 10, 13, 16, size - 1] or (size > 20 and i == 19) { continue }
    let byte = raw.byte_at(i) ?? 0
    return false when byte < 48 or byte > 57
  }
  let year = value[0..4] as Int
  let month = value[5..7] as Int
  let day = value[8..10] as Int
  let hour = value[11..13] as Int
  let minute = value[14..16] as Int
  let second = value[17..19] as Int
  if month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59 { return false }
  time.from_calendar(year, month, day, hour: hour, minute: minute, second: second, utc: true, normalize: true) is Ok(_)
}

proc list_rows(read: Reader, repo: Str, path: Str, key: Str, deadline: Int) [fs, net, process, time, error] -> Result[List[Map[Any]], Error] {
  var rows: Map[Map[Any]] = {}
  var keys: List[Str] = []
  var total: Int? = null
  for page in range(1, 10001) {
    let left = deadline - time.monotonic()?
    if left <= 0 { fail f"timeout reading {key}" }
    let remaining = time.millis((left + 999999) / 1000000)
    let suffix = if page == 1 { "" } else { f"&page={page}" }
    let result = match read(repo, path + suffix, remaining) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    let fields = match result.require(Map[Any]) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    let raw_total_value = member(fields, "total_count")
    guard raw_total_value != null else { fail f"incomplete {key}" }
    let raw_total = match raw_total_value.require(Int) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    if total == null { total = raw_total }
    if !safe_id(raw_total) or raw_total < 0 or raw_total != (total ?? -1) { fail f"incomplete {key}" }
    let values_value = member(fields, key)
    guard values_value != null else { fail f"incomplete {key}" }
    let values = match values_value.require(List[Any]) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    for entry in values {
      let row = match entry.require(Map[Any]) {
        Ok(value) => value,
        Err(_) => { fail f"incomplete {key}" },
      }
      let id_value = member(row, "id")
      guard id_value != null else { fail f"invalid {key}" }
      let ident = match id_value.require(Int) {
        Ok(value) => value,
        Err(_) => { fail f"invalid {key}" },
      }
      let row_key = f"{ident}"
      if !safe_id(ident) or row_key in rows { fail f"invalid {key}" }
      rows[row_key] = row
      keys += [row_key]
    }
    if keys.len() == (total ?? 0) {
      var output: List[Map[Any]] = []
      for row_key in keys { output += [rows[row_key]?] }
      return Ok(output)
    }
    if keys.len() > (total ?? 0) or values.len() != 100 { fail f"incomplete {key}" }
  }
  fail f"incomplete {key}"
}

## Read pending queue demand for one trusted lane through the supplied page reader.
export proc queued_jobs(lane: Map[Any], labels: List[Str], read: Reader) [fs, net, process, time, error] -> Result[List[Map[Any]], Error] {
  let deadline = time.monotonic()? + 15000000000
  let lane_name = as_str(member(lane, "name"))? ?? ""
  let repositories = as_str_list(member(lane, "trusted_repositories"))?
  let workflows = as_str_list(member(lane, "trusted_workflows"))?
  let refs = as_str_list(member(lane, "trusted_refs"))?
  let events = as_str_list(member(lane, "trusted_events"))?
  var pending: List[Map[Any]] = []
  var positions: Map[Int] = {}
  var branch = ""
  if refs.len() == 1 and refs[0].starts_with("refs/heads/") {
    branch = "&branch=" + encode_branch(refs[0][11..])?
  }
  for repo in repositories {
    for status in ["queued", "in_progress"] {
      let path = f"runs?status={status}{branch}&per_page=100"
      let runs = list_rows(read, repo, path, "workflow_runs", deadline)?
      for run_row in runs {
        let event = as_str(member(run_row, "event"))? ?? ""
        let workflow = as_str(member(run_row, "path"))? ?? ""
        if !(event in events) or !(workflow in workflows) { continue }
        if !refs.is_empty() {
          let branch_name = as_str(member(run_row, "head_branch"))? ?? ""
          if !(f"refs/heads/{branch_name}" in refs) { continue }
        }
        let run_id_value = member(run_row, "id")
        guard run_id_value != null else { fail "invalid runs" }
        let run_id = match run_id_value.require(Int) {
          Ok(value) => value,
          Err(_) => { fail "invalid runs" },
        }
        let jobs = list_rows(read, repo, f"runs/{run_id}/jobs?per_page=100", "jobs", deadline)?
        for job in jobs {
          let job_status = as_str(member(job, "status"))? ?? ""
          if job_status != "queued" { continue }
          let job_labels_value = member(job, "labels")
          guard job_labels_value != null else { fail "invalid job labels" }
          let job_labels = match job_labels_value.require(List[Str]) {
            Ok(value) => value,
            Err(_) => { fail "invalid job labels" },
          }
          if job_labels.len() != labels.len() { continue }
          var matches = true
          for label in labels {
            if !(label in job_labels) { matches = false }
          }
          if !matches { continue }
          let created_value = member(job, "created_at")
          guard created_value != null else { fail "invalid job" }
          let created = match created_value.require(Str) {
            Ok(value) => value,
            Err(_) => { fail "invalid job" },
          }
          if !(valid_job_date(created)?) { fail "invalid job" }
          let job_id_value = member(job, "id")
          guard job_id_value != null else { fail "invalid job" }
          let job_id = match job_id_value.require(Int) {
            Ok(value) => value,
            Err(_) => { fail "invalid job" },
          }
          let record: Map[Any] = {lane: lane_name, id: job_id, created: created}
          let job_key = f"{job_id}"
          if job_key in positions {
            pending[positions[job_key]?] = record
          } else {
            positions[job_key] = pending.len()
            pending += [record]
          }
        }
      }
    }
  }
  Ok(pending)
}

proc list_rows_actions(state: ActionsState, repo: Str, path: Str, key: Str, deadline: Int) [net, process, time, error] -> Result[ActionPage, Error] {
  var rows: Map[Map[Any]] = {}
  var keys: List[Str] = []
  var total: Int? = null
  var current = state
  for page in range(1, 10001) {
    let left = deadline - time.monotonic()?
    if left <= 0 { fail f"timeout reading {key}" }
    let remaining = time.millis((left + 999999) / 1000000)
    let suffix = if page == 1 { "" } else { f"&page={page}" }
    let outcome = match actions_read(current, repo, path + suffix, remaining) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    current = outcome.state
    let fields = match outcome.value.require(Map[Any]) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    let raw_total_value = member(fields, "total_count")
    guard raw_total_value != null else { fail f"incomplete {key}" }
    let raw_total = match raw_total_value.require(Int) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    if total == null { total = raw_total }
    if !safe_id(raw_total) or raw_total < 0 or raw_total != (total ?? -1) { fail f"incomplete {key}" }
    let values_value = member(fields, key)
    guard values_value != null else { fail f"incomplete {key}" }
    let values = match values_value.require(List[Any]) {
      Ok(value) => value,
      Err(_) => { fail f"incomplete {key}" },
    }
    for entry in values {
      let row = match entry.require(Map[Any]) {
        Ok(value) => value,
        Err(_) => { fail f"incomplete {key}" },
      }
      let id_value = member(row, "id")
      guard id_value != null else { fail f"invalid {key}" }
      let ident = match id_value.require(Int) {
        Ok(value) => value,
        Err(_) => { fail f"invalid {key}" },
      }
      let row_key = f"{ident}"
      if !safe_id(ident) or row_key in rows { fail f"invalid {key}" }
      rows[row_key] = row
      keys += [row_key]
    }
    if keys.len() == (total ?? 0) {
      var output: List[Map[Any]] = []
      for row_key in keys { output += [rows[row_key]?] }
      return Ok({rows: output, state: current})
    }
    if keys.len() > (total ?? 0) or values.len() != 100 { fail f"incomplete {key}" }
  }
  fail f"incomplete {key}"
}

## Scan one trusted lane through GitHub with a private in-memory token cache.
export proc queued_jobs_actions(lane: Map[Any], labels: List[Str], initial: ActionsState) [net, process, time, error] -> Result[ActionsOutcome, Error] {
  let deadline = time.monotonic()? + 15000000000
  let lane_name = as_str(member(lane, "name"))? ?? ""
  let repositories = as_str_list(member(lane, "trusted_repositories"))?
  let workflows = as_str_list(member(lane, "trusted_workflows"))?
  let refs = as_str_list(member(lane, "trusted_refs"))?
  let events = as_str_list(member(lane, "trusted_events"))?
  var pending: List[Map[Any]] = []
  var positions: Map[Int] = {}
  var branch = ""
  if refs.len() == 1 and refs[0].starts_with("refs/heads/") {
    branch = "&branch=" + encode_branch(refs[0][11..])?
  }
  var state = initial
  for repo in repositories {
    for status in ["queued", "in_progress"] {
      let path = f"runs?status={status}{branch}&per_page=100"
      let run_page = list_rows_actions(state, repo, path, "workflow_runs", deadline)?
      state = run_page.state
      for run_row in run_page.rows {
        let event = as_str(member(run_row, "event"))? ?? ""
        let workflow = as_str(member(run_row, "path"))? ?? ""
        if !(event in events) or !(workflow in workflows) { continue }
        if !refs.is_empty() {
          let branch_name = as_str(member(run_row, "head_branch"))? ?? ""
          if !(f"refs/heads/{branch_name}" in refs) { continue }
        }
        let run_id_value = member(run_row, "id")
        guard run_id_value != null else { fail "invalid runs" }
        let run_id = match run_id_value.require(Int) {
          Ok(value) => value,
          Err(_) => { fail "invalid runs" },
        }
        let job_page = list_rows_actions(state, repo, f"runs/{run_id}/jobs?per_page=100", "jobs", deadline)?
        state = job_page.state
        for job in job_page.rows {
          let job_status = as_str(member(job, "status"))? ?? ""
          if job_status != "queued" { continue }
          let job_labels_value = member(job, "labels")
          guard job_labels_value != null else { fail "invalid job labels" }
          let job_labels = match job_labels_value.require(List[Str]) {
            Ok(value) => value,
            Err(_) => { fail "invalid job labels" },
          }
          if job_labels.len() != labels.len() { continue }
          var matches = true
          for label in labels {
            if !(label in job_labels) { matches = false }
          }
          if !matches { continue }
          let created_value = member(job, "created_at")
          guard created_value != null else { fail "invalid job" }
          let created = match created_value.require(Str) {
            Ok(value) => value,
            Err(_) => { fail "invalid job" },
          }
          if !(valid_job_date(created)?) { fail "invalid job" }
          let job_id_value = member(job, "id")
          guard job_id_value != null else { fail "invalid job" }
          let job_id = match job_id_value.require(Int) {
            Ok(value) => value,
            Err(_) => { fail "invalid job" },
          }
          let record: Map[Any] = {lane: lane_name, id: job_id, created: created}
          let job_key = f"{job_id}"
          if job_key in positions {
            pending[positions[job_key]?] = record
          } else {
            positions[job_key] = pending.len()
            pending += [record]
          }
        }
      }
    }
  }
  Ok(ActionsOutcome(state: state, jobs: pending))
}

## Validate the active lane list and its labels from a runner policy document.
export pure policy_lanes(policy: Any?) -> Result[List[LaneSpec], Error] {
  guard policy != null else { return Ok([]) }
  let fields = policy.require(Map[Any])?
  let labels_value = member(fields, "labels")
  guard labels_value != null else { fail "invalid policy" }
  let labels = labels_value.require(List[Str])?
  let lanes_value = member(fields, "lanes")
  guard lanes_value != null else { fail "invalid policy" }
  let raw_lanes = lanes_value.require(List[Any])?
  let labels_key = json.encode(labels)?
  var result: List[LaneSpec] = []
  for item in raw_lanes {
    let lane = item.require(Map[Any])?
    let name_value = member(lane, "name")
    guard name_value != null else { fail "invalid policy" }
    let name = name_value.require(Str)?
    let key = json.encode(lane)? + "|" + labels_key
    result += [LaneSpec(key: key, lane: lane, labels: labels, name: name)]
  }
  Ok(result)
}

## Compute queue demand from already published scan results without waiting on GitHub.
export pure queue_snapshot(policy_present: Bool, status: Map[Any], now: Int, lanes: List[LaneSpec], states: List[ScanStatus], waiting: Map[Int]) -> Result[SnapshotOutcome, Error] {
  if lanes.len() != states.len() { fail "scan states do not match lanes" }
  var reason: Str? = null
  if let reason_value = member(status, "reason") { reason = safe_reason(reason_value.require(Any?) ?? null) }
  let verified = as_bool(member(status, "verified"))
  let disconnected = match as_str_list(member(status, "disconnected")) {
    Ok(value) => value,
    Err(_) => [],
  }
  let active = match as_int(member(status, "active")) {
    Ok(value) => value,
    Err(_) => null,
  }
  let capacity = match as_int(member(status, "capacity")) {
    Ok(value) => value,
    Err(_) => null,
  }
  let assigned_value = member(status, "assigned")
  var assigned: Map[Any] = {}
  if assigned_value != null {
    if let Ok(value) = assigned_value.require(Map[Any]) { assigned = value }
  }
  var counts: Map[Int?] = {}
  var stalled: List[Map[Any]] = []
  var blocked: Map[Int] = {}
  var warming = states.len() > 0
  var oldest: Map[Any]? = null
  var order: List[Str] = []
  for index in range(states.len()) {
    let state = states[index]
    let lane_name = lanes[index].name
    if !(lane_name in order) { order += [lane_name] }
    let jobs: List[Map[Any]]? = if state.expires_ms != null and (state.expires_ms ?? 0) > now { state.jobs } else { null }
    if jobs == null and (state.has_result or now >= state.next_ms) { warming = false }
    counts[lane_name] = if jobs == null { null } else { (jobs ?? []).len() }
    let job_list: List[Map[Any]] = jobs ?? []
    for job in job_list {
      var reason_text = "unavailable"
      if policy_present and (reason == null or reason == "") and verified and !(lane_name in disconnected) {
        let busy = if active == null or capacity == null { false } else { (active ?? 0) >= (capacity ?? 0) }
        if busy {
          reason_text = "capacity occupied"
        } else {
          let assigned_lane = assigned.get(lane_name) ?? null
          let truthy = assigned_lane != null and assigned_lane != false and assigned_lane != 0
          reason_text = if truthy { "admission pending" } else { "demand unseen" }
          let job_id = as_int(member(job, "id"))? ?? 0
          let key = f"{job_id}"
          let start = waiting.get(key) ?? now
          blocked[key] = start
          if now - start >= STALL_MS {
            var stalled_row = job
            stalled_row = stalled_row.set("reason", reason_text)
            stalled += [stalled_row]
          }
        }
      }
      let created = as_str(member(job, "created"))? ?? ""
      let current_created = if oldest == null { null } else { as_str(member(oldest ?? {}, "created"))? }
      if oldest == null or created < (current_created ?? "") {
        var row: Map[Any] = {lane: lane_name, id: member(job, "id") ?? null, created: created, reason: reason_text}
        oldest = row
      }
    }
  }
  var all_known = states.len() > 0
  var total = 0
  for index in range(states.len()) {
    let lane_name = lanes[index].name
    let maybe = counts.get(lane_name) ?? null
    if maybe == null {
      all_known = false
    } else {
      total += maybe ?? 0
    }
  }
  let sample: Map[Any] = {
    warming: warming and !all_known,
    queued: if all_known { total } else { null },
    queued_by_lane: counts,
    oldest: oldest,
    stalled: stalled,
  }
  Ok(SnapshotOutcome(sample: sample, waiting: blocked, lane_order: order))
}

## Serialize queue observer state for an observer process.
export pure queue_encode(state: QueueState) -> Result[Str, Error] {
  json.encode(state)
}

## Decode queue observer state from its serialized form.
export proc queue_decode(text: Str) [error] -> Result[QueueState, Error] {
  json.decode(text)?.require(QueueState)
}

## Serialize the GitHub app state for an observer process.
export pure actions_encode(state: ActionsState) -> Result[Str, Error] {
  json.encode(state)
}

## Decode the GitHub app state from its serialized form.
export proc actions_decode(text: Str) [error] -> Result[ActionsState, Error] {
  json.decode(text)?.require(ActionsState)
}

## Return an empty queue observer state.
export pure queue_reset() -> QueueState {
  QueueState(scans: [], waiting: {}, lane_order: [])
}

## Return the lane order used for redacted health detail.
export pure queue_lanes(state: QueueState) -> List[Str] { state.lane_order }

pure scan_active(scans: List[Scan], key: Str) -> Bool {
  for scan in scans { if scan.key == key { return true } }
  false
}

## Run one queue observation step with explicit state and clock. Scans due for
## this step run after the returned snapshot, matching the incumbent's async start.
export proc queue_observe(state: QueueState, policy: Any?, status: Map[Any], now: Int, read: Reader) [fs, net, process, time, error] -> Result[QueueResult, Error] {
  var state_scans = state.scans
  if policy != null {
    let fields = policy.require(Map[Any])?
    let labels_value = member(fields, "labels")
    guard labels_value != null else { fail "invalid policy" }
    let labels = match labels_value.require(List[Str]) {
      Ok(value) => value,
      Err(_) => { fail "invalid policy" },
    }
    let raw_lanes_value = member(fields, "lanes")
    guard raw_lanes_value != null else { fail "invalid policy" }
    let raw_lanes = match raw_lanes_value.require(List[Any]) {
      Ok(value) => value,
      Err(_) => { fail "invalid policy" },
    }
    var active_keys: List[Str] = []
    for raw in raw_lanes {
      let lane = raw.require(Map[Any])?
      let key = json.encode(lane)? + "|" + json.encode(labels)?
      active_keys += [key]
      if !scan_active(state_scans, key) {
        state_scans += [Scan(key: key, lane: lane, labels: labels, next: null, running: false, completed: false, jobs: null, expires: null)]
      }
    }
    var kept: List[Scan] = []
    for scan in state_scans {
      if scan.key in active_keys { kept += [scan] }
    }
    state_scans = kept
  }
  var working = state_scans
  var started: List[Started] = []
  for index in range(working.len()) {
    let scan = working[index]
    let due = scan.next == null or now >= (scan.next ?? now)
    if due and !scan.running {
      working[index] = Scan(key: scan.key, lane: scan.lane, labels: scan.labels, next: now + SCAN_INTERVAL_MS, running: true, completed: scan.completed, jobs: scan.jobs, expires: scan.expires)
      started += [Started(index: index, at: now)]
    }
  }
  var reason: Str? = null
  if let reason_value = member(status, "reason") { reason = enum_text(reason_value)? }
  let verified = as_bool(member(status, "verified"))
  let disconnected = as_str_list(member(status, "disconnected"))?
  let active = as_int(member(status, "active"))?
  let capacity = as_int(member(status, "capacity"))?
  let assigned_value = member(status, "assigned")
  var assigned: Map[Any] = {}
  if assigned_value != null {
    if let Ok(value) = assigned_value.require(Map[Any]) { assigned = value }
  }
  var counts: Map[Int?] = {}
  var stalled: List[Map[Any]] = []
  var blocked: Map[Int] = {}
  var warming = working.len() > 0
  var oldest: Map[Any]? = null
  var order: List[Str] = []
  for scan in working {
    let lane_name = as_str(member(scan.lane, "name"))? ?? ""
    if !(lane_name in order) { order += [lane_name] }
    let jobs: List[Map[Any]]? = if scan.expires != null and (scan.expires ?? 0) > now { scan.jobs } else { null }
    if jobs == null and (scan.completed or (scan.next != null and now >= (scan.next ?? now))) { warming = false }
    counts[lane_name] = if jobs == null { null } else { (jobs ?? []).len() }
    let job_list: List[Map[Any]] = jobs ?? []
    for job in job_list {
      var reason_text = "unavailable"
      if policy != null and reason == null and verified and !(lane_name in disconnected) {
        let busy = if active == null or capacity == null { false } else { (active ?? 0) >= (capacity ?? 0) }
        if busy {
          reason_text = "capacity occupied"
        } else {
          let assigned_lane = assigned.get(lane_name) ?? null
          let truthy = assigned_lane != null and assigned_lane != false and assigned_lane != 0
          reason_text = if truthy { "admission pending" } else { "demand unseen" }
          let job_id = as_int(member(job, "id"))? ?? 0
          let key = f"{job_id}"
          let start = state.waiting.get(key) ?? now
          blocked[key] = start
          if now - start >= STALL_MS {
            var stalled_row = job
            stalled_row = stalled_row.set("reason", reason_text)
            stalled += [stalled_row]
          }
        }
      }
      let created = as_str(member(job, "created"))? ?? ""
      let current_created = if oldest == null { null } else { as_str(member(oldest ?? {}, "created"))? }
      if oldest == null or created < (current_created ?? "") {
        var row: Map[Any] = {lane: lane_name, id: member(job, "id") ?? null, created: created, reason: reason_text}
        oldest = row
      }
    }
  }
  var all_known = working.len() > 0
  var total = 0
  for scan in working {
    let lane_name = as_str(member(scan.lane, "name"))? ?? ""
    let maybe = counts.get(lane_name) ?? null
    if maybe == null {
      all_known = false
    } else {
      total += maybe ?? 0
    }
  }
  let result: Map[Any] = {
    warming: warming and !all_known,
    queued: if all_known { total } else { null },
    queued_by_lane: counts,
    oldest: oldest,
    stalled: stalled,
  }
  for item in started {
    let scan = working[item.index]
    let outcome = queued_jobs(scan.lane, scan.labels, read)
    let jobs: List[Map[Any]]? = match outcome {
      Ok(rows) => rows,
      Err(_) => null,
    }
    let expires = if jobs == null { scan.expires } else { item.at + SCAN_FRESH_MS }
    working[item.index] = Scan(key: scan.key, lane: scan.lane, labels: scan.labels, next: scan.next, running: false, completed: true, jobs: jobs, expires: expires)
  }
  Ok(QueueResult(state: QueueState(scans: working, waiting: blocked, lane_order: order), sample: result))
}

pure truncate_units(text: Str, limit: Int) -> Str {
  var units = 0
  var end = 0
  for char in text {
    let width = if char.byte_len() == 4 { 2 } else { 1 }
    if units + width > limit { break }
    units += width
    end += 1
  }
  text[0..end]
}

## Build the redacted loopback health response for one runner sample.
export proc health_response(now_ms: Int, sample: Map[Any]?, lane_order: List[Str]) [error] -> Result[HealthReply, Error] {
  var checks: Map[Check] = {}
  let result: Map[Any]? = if sample == null { null } else {
    let raw = member(sample ?? {}, "result")
    if raw == null { null } else { match raw.require(Map[Any]) { Ok(value) => value, Err(_) => null } }
  }
  let at = if sample == null { 0 } else { as_int(member(sample ?? {}, "at"))? ?? 0 }
  var controller = false
  if result != null and (as_str(member(result ?? {}, "reason"))? ?? "") == "controller" { controller = true }
  let down = sample == null or now_ms - at > 30000 or controller
  if down {
    checks["coordinator"] = Check(status: "degraded", detail: "missing or stale observation")
    return Ok(HealthReply(status: 503, body: HealthBody(service: "smolrunners-macos", status: "down", checks: checks)))
  }
  let fields = result ?? {}
  let reason = safe_reason(member(fields, "reason"))
  if reason == "lanes" { checks["lanes"] = Check(status: "degraded", detail: "configuration mismatch") }
  if reason == "scheduler" { checks["scheduler"] = Check(status: "degraded", detail: "missing, invalid or stale snapshot") }
  let pending = as_int(member(fields, "pending"))?
  if pending != null and (pending ?? 0) != 0 {
    checks["registrations"] = Check(status: "degraded", detail: f"{pending ?? 0} unconfirmed removals")
  }
  if !as_bool(member(fields, "verified")) { checks["vm"] = Check(status: "degraded", detail: "unverified") }
  let disconnected = as_str_list(member(fields, "disconnected"))?
  for lane in disconnected { checks[lane] = Check(status: "degraded", detail: "session stale") }
  let queued_value = member(fields, "queued")
  if "queued" in fields and queued_value == null {
    let lanes_value = member(fields, "queued_by_lane")
    var lanes: Map[Int?] = {}
    if lanes_value != null {
      if let Ok(value) = lanes_value.require(Map[Int?]) { lanes = value }
    }
    let unknown = [name for name in lane_order if (lanes.get(name) ?? null) == null]
    checks["github"] = Check(status: "degraded", detail: truncate_units("demand unknown for " + unknown.join(", "), 256))
  }
  let stalled_value = member(fields, "stalled")
  if stalled_value != null {
    let stalled_rows = match stalled_value.require(List[Map[Any]]) { Ok(value) => value, Err(_) => [] }
    for job in stalled_rows {
      let lane = as_str(member(job, "lane"))? ?? ""
      let why = as_str(member(job, "reason"))? ?? ""
      checks[lane] = Check(status: "degraded", detail: why)
    }
  }
  let ok = as_bool(member(fields, "ok"))
  if !ok and checks.is_empty() { checks["coordinator"] = Check(status: "degraded", detail: "unavailable") }
  let health = if ok { "ok" } else { "degraded" }
  Ok(HealthReply(status: 200, body: HealthBody(service: "smolrunners-macos", status: health, checks: checks)))
}
