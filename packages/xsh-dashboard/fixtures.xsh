##! Fixture response builder for captured API data, tests and preview.
use format
use model
use pages
use routes

const HOST_CAPTURES = ["lisa", "m1-max", "sentry", "threadripper"]
const RANGE_KEYS = ["1h", "6h", "24h"]

pure package_dir() -> Path {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  here
}

pure repo_root() -> Path {
  let pkg = package_dir()
  pkg.parent().parent()
}

pure json_answer(body: Str) -> model.ApiResponse {
  model.ApiResponse(status: 200, media: "application/json", body: bytes.from_text(body) ?? b"")
}

pure missing_answer() -> model.ApiResponse {
  fn_with_status(json_answer(r"""{"error":{"code":"not_found","message":"fixture missing"}}"""))
}

pure fn_with_status(response: model.ApiResponse) -> model.ApiResponse {
  model.ApiResponse(status: 404, media: response.media, body: response.body)
}

proc read_json_file(path: Path) -> Result[model.ApiResponse, Error] {
  if !(path.exists() ?? false) { return Ok(missing_answer()) }
  let body = path.read_bytes()?
  Ok(model.ApiResponse(status: 200, media: "application/json", body: body))
}

## Frozen clock of a capture directory.
export proc now_for(capture_name: Str) -> Result[Int, Error] {
  let root = repo_root()
  if capture_name == "services" {
    let text = fp"{package_dir()}/fixtures/services/capture.json".read_text()?
    let value = json.decode(text)?.require(Map[Any])?
    let raw = value.get("nowMs")?
    return Ok(raw.require(Int)?)
  }
  let text = fp"{root}/cloudflare/test/ui/captures/{capture_name}/capture.json".read_text()?
  let value = json.decode(text)?.require(Map[Any])?
  let raw = value.get("capturedAtMs")?
  Ok(raw.require(Int)?)
}

proc capture_name_for_host(host_id: Str, fallback: Str) -> Result[Str, Error] {
  let root = repo_root()
  for name in HOST_CAPTURES {
    let path = fp"{root}/cloudflare/test/ui/captures/{name}/capture.json"
    if !(path.exists() ?? false) { continue }
    let value = json.decode(path.read_text()?)?.require(Map[Any])?
    match value.get("hostId") {
      Ok(raw) => {
        match raw.require(Str) {
          Ok(found) => { if found == host_id { return Ok(name) } }
          Err(_) => {}
        }
      }
      Err(_) => {}
    }
  }
  Ok(fallback)
}

pure range_from_span(from_ms: Int, to_ms: Int, now_ms: Int) -> Str {
  let span = to_ms - from_ms
  if span <= 3600000 { "1h" } else if span <= 21600000 { "6h" } else { "24h" }
}

pure json_page(body: Str) -> model.ApiResponse {
  json_answer(body)
}

pure empty_page() -> model.ApiResponse {
  json_page(r"""{"items":[],"next":null}""")
}

pure host_services_empty(host_id: Str, from_ms: Int, to_ms: Int) -> model.ApiResponse {
  let body = f"""{{"hostId":"{host_id}","fromMs":{from_ms},"toMs":{to_ms},"stepMs":60000,"resolution":"1m","services":[]}}"""
  json_page(body)
}

pure newest_start(summary: model.ApplicationSummary, capacity: Int) -> Int {
  var ordered = summary.buckets
  let n = ordered.len()
  for i in range(n) {
    for j in range(0, n - i - 1) {
      if ordered[j].atMs < ordered[j + 1].atMs {
        let temp = ordered[j]
        ordered[j] = ordered[j + 1]
        ordered[j + 1] = temp
      }
    }
  }
  var start = if ordered.is_empty() { summary.fromMs } else { ordered[0].atMs }
  var events = 0
  for bucket in ordered {
    events = events + bucket.events
    if events > capacity { return start }
    start = bucket.atMs
  }
  summary.fromMs
}

proc events_fixture(name: Str, from_ms: Int, to_ms: Int) -> Result[model.ApiResponse, Error] {
  let dir = fp"{package_dir()}/fixtures/services"
  for key in RANGE_KEYS {
    let summary_path = fp"{dir}/summary-{name}-{key}.json"
    if !(summary_path.exists() ?? false) { continue }
    let response = read_json_file(summary_path)?
    match model.read_application_summary(response) {
      Ok(summary) => {
        if summary.toMs == to_ms and newest_start(summary, 5000) == from_ms {
          return read_json_file(fp"{dir}/events-{name}-{key}.json")
        }
      }
      Err(_) => {}
    }
  }
  let range = range_from_span(from_ms, to_ms, to_ms)
  read_json_file(fp"{dir}/events-{name}-{range}.json")
}

## Build the API response for one fixture target.
export proc response_for_target(capture_name: Str, target: Str, now_ms: Int) -> Result[model.ApiResponse, Error] {
  let parsed = routes.parse_target(target)?
  let path = parsed.path
  let params = parsed.params
  let root = repo_root()
  let pkg = package_dir()
  let captures = fp"{root}/cloudflare/test/ui/captures"
  let service_dir = fp"{pkg}/fixtures/services"
  if path == "/api/v1/hosts" {
    if capture_name == "services" { return read_json_file(fp"{service_dir}/hosts.json") }
    return read_json_file(fp"{captures}/{capture_name}/hosts.json")
  }
  if path == "/api/v1/services" {
    if capture_name == "services" { return read_json_file(fp"{service_dir}/services.json") }
    return Ok(json_page(r"""{"services":[]}"""))
  }
  let history_match = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/history\z".captures(path)
  if !history_match.is_empty() {
    let host_id = history_match[1]
    let dir_name = capture_name_for_host(host_id, if capture_name == "services" { "lisa" } else { capture_name })?
    let range_raw = routes.param(params, "range") ?? "1h"
    let range = if range_raw in ["1h", "24h", "7d"] { range_raw } else { "1h" }
    let kinds = routes.param(params, "kinds") ?? "summary"
    let kind = if "block" in kinds.split(",") { "host" } else { "fleet" }
    let path_file = fp"{pkg}/fixtures/frames/{dir_name}/{range}-{kind}.stc1"
    if !(path_file.exists() ?? false) { return Ok(missing_answer()) }
    let body = path_file.read_bytes()?
    return Ok(model.ApiResponse(status: 200, media: "application/vnd.stats.history.v1", body: body))
  }
  let system_match = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/system\z".captures(path)
  if !system_match.is_empty() {
    let host_id = system_match[1]
    if capture_name == "services" {
      return Ok(fn_with_status(json_answer(r"""{"error":{"code":"not_found","message":"no system details for host"}}""")))
    }
    let dir_name = capture_name_for_host(host_id, capture_name)?
    return read_json_file(fp"{captures}/{dir_name}/system.json")
  }
  let services_match = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/services\z".captures(path)
  if !services_match.is_empty() {
    let host_id = services_match[1]
    let from_raw = routes.param(params, "fromMs") ?? f"{now_ms - 3600000}"
    let to_raw = routes.param(params, "toMs") ?? f"{now_ms}"
    let from_ms = from_raw.parse_int() ?? (now_ms - 3600000)
    let to_ms = to_raw.parse_int() ?? now_ms
    if capture_name == "services" {
      let range = range_from_span(from_ms, to_ms, now_ms)
      let path_file = fp"{service_dir}/host-services-{range}.json"
      if path_file.exists() ?? false {
        let existing = read_json_file(path_file)?
        let body = existing.body.utf8() ?? ""
        if body.find("\"hostId\":\"") != null {
          let decoded = json.decode(body)?.require(Map[Any])? 
          let recorded = (decoded.get("hostId") ?? null).require(Str) ?? ""
          if recorded == host_id { return Ok(existing) }
        }
      }
    }
    return Ok(host_services_empty(host_id, from_ms, to_ms))
  }
  let deploy_match = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/deployments\z".captures(path)
  if !deploy_match.is_empty() {
    let name = deploy_match[1]
    return read_json_file(fp"{service_dir}/deployments-{name}.json")
  }
  let compare_match = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/deployments/[^/]+/comparison\z".captures(path)
  if !compare_match.is_empty() {
    let name = compare_match[1]
    let window = routes.param(params, "window") ?? "1h"
    return read_json_file(fp"{service_dir}/comparison-{name}-{window}.json")
  }
  let health_match = rx"\A/api/v1/services/([a-z][a-z0-9-]{0,31})/health\z".captures(path)
  if !health_match.is_empty() {
    let name = health_match[1]
    let from_ms = (routes.param(params, "fromMs") ?? "0").parse_int() ?? 0
    let to_ms = (routes.param(params, "toMs") ?? "0").parse_int() ?? 0
    let range = range_from_span(from_ms, to_ms, now_ms)
    return read_json_file(fp"{service_dir}/health-{name}-{range}.json")
  }
  let issues_match = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/issues\z".captures(path)
  if !issues_match.is_empty() {
    let state = routes.param(params, "state") ?? "open"
    if state == "resolved" { return read_json_file(fp"{service_dir}/issues-resolved.json") }
    if routes.param(params, "introducedIn") != null { return Ok(empty_page()) }
    return read_json_file(fp"{captures}/stats/observe-issues.json")
  }
  let occurrences_match = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/issues/([0-9a-f]{64})/occurrences\z".captures(path)
  if !occurrences_match.is_empty() {
    let fingerprint = occurrences_match[2]
    let file = fp"{captures}/stats/observe-occurrences-{fingerprint}.json"
    if file.exists() ?? false { return read_json_file(file) }
    return Ok(empty_page())
  }
  let summary_match = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/external/telemetry/summary\z".captures(path)
  if !summary_match.is_empty() {
    let name = summary_match[1]
    let from_ms = (routes.param(params, "from") ?? "0").parse_int() ?? 0
    let to_ms = (routes.param(params, "to") ?? "0").parse_int() ?? 0
    let range = range_from_span(from_ms, to_ms, now_ms)
    return read_json_file(fp"{service_dir}/summary-{name}-{range}.json")
  }
  let events_match = rx"\A/api/observe/([a-z][a-z0-9-]{0,31})/external\z".captures(path)
  if !events_match.is_empty() {
    let name = events_match[1]
    let from_ms = (routes.param(params, "from") ?? "0").parse_int() ?? 0
    let to_ms = (routes.param(params, "to") ?? "0").parse_int() ?? 0
    return events_fixture(name, from_ms, to_ms)
  }
  Ok(missing_answer())
}

## Build all responses a page needs for one capture.
export proc build_responses(capture_name: Str, target: Str, now_ms: Int) -> Result[Map[model.ApiResponse], Error] {
  var responses: Map[model.ApiResponse] = {}
  let first = pages.needs(target, now_ms)?
  for item in first {
    responses[item] = response_for_target(capture_name, item, now_ms)?
  }
  let second = pages.needs_after(target, responses, now_ms)?
  for item in second {
    if item not in responses {
      responses[item] = response_for_target(capture_name, item, now_ms)?
    }
  }
  Ok(responses)
}
