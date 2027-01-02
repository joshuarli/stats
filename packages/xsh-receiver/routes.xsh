##! Single request dispatcher over one opened connection for a long-running server.
use comparison
use frame_error
use health_check
use history
use history_frame
use history_window
use host_admin
use host_details
use host_list
use host_usage
use jobs
use maintenance
use metrics_store
use probes
use query
use rollups
use runtime
use service_detail
use service_list
use services_admin
use snapshot
use storage
use transport
use wire

type CollectionInterval = {sampleIntervalMs: Int}
type HostLife = {created_at_ms: Int, retired_at_ms: Int?, collection: Str?}
type RollupUsageRow = {bucket_ms: Int, payload: Str}
type RollupPayloadRow = {payload: Str}
type ServiceHosts = {name: Str, host_ids: Str}
type MarkerPayload = {id: Str, atMs: Int, versions: List[Any]}
type PresentRow = {present: Int}
type VersionRow = {version: Int}

const HOST_ID = rx"\Ah_[0-9a-f]{32}\z"

## Whether a path belongs to the observe package rather than this receiver.
export pure observe_path(path: Str) -> Bool {
  path == "/api/observe" or path.starts_with("/api/observe/") or path.starts_with("/ingest/observe/")
}

pure response(status: Int, body: Str, media: Str = "application/json") -> transport.Response {
  transport.Response(status:, media:, body: bytes.from_text(body), retry_after_seconds: null, cache_control: "no-store")
}

pure problem(status: Int, code: Str, message: Str, retry_after_seconds: Int? = null) -> transport.Response {
  let body = f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}"
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds:, cache_control: "no-store")
}

pure with_no_store(value: transport.Response) -> transport.Response {
  let cache = if value.cache_control == null { "no-store" } else { value.cache_control }
  transport.Response(status: value.status, media: value.media, body: value.body, retry_after_seconds: value.retry_after_seconds, cache_control: cache, etag: value.etag)
}

pure is_json(request: transport.Request) -> Bool {
  (request.content_type ?? "").split(";")[0].trim().lower() == "application/json"
}

pure cross_site(request: transport.Request) -> Bool {
  if request.method in ["GET", "HEAD", "OPTIONS"] { return false }
  if let origin = request.origin {
    if origin != request.request_origin { return true }
  }
  request.sec_fetch_site == "cross-site"
}

pure query_value(request: transport.Request, key: Str) -> Str? {
  query.first(query.params(request.target), key)
}

pure query_has(request: transport.Request, key: Str) -> Bool {
  key in query.keys(query.params(request.target))
}

proc body_json(request: transport.Request, limit: Int) -> Result[Any, Error] {
  if request.body.len() > limit {
    return Err(snapshot.SnapshotError.Invalid("body exceeds the cap"))
  }
  let parsed = json.decode(request.body.decode_lossy())
  if parsed is Err(_) {
    return Err(snapshot.SnapshotError.Invalid("body must be valid JSON"))
  }
  Ok(parsed?)
}

pure any_text(value: Any) -> Result[Str, Error] {
  if value == null { return Ok("null") }
  if let Ok(text) = value.require(Str) { return Ok(text) }
  if let Ok(integer) = value.require(Int) { return Ok(f"{integer}") }
  if let Ok(decimal) = value.require(Float) { return Ok(f"{decimal}") }
  if let Ok(flag) = value.require(Bool) { return Ok(if flag { "true" } else { "false" }) }
  json.encode(value)
}

pure manifest_object_text(value: Any) -> Result[Str, Error] {
  guard let map = value.require(Map[Any]) else { return Ok("undefined") }
  if !("object" in map) { return Ok("undefined") }
  any_text(map.get("object")?)
}

proc api_failure(error: Error) -> Result[transport.Response, Error] {
  match error {
    snapshot.SnapshotError.Incompatible {..} => { snapshot_failure(error) }
    snapshot.SnapshotError.Conflict {..} => { snapshot_failure(error) }
    snapshot.SnapshotError.Integrity {..} => { snapshot_failure(error) }
    snapshot.SnapshotError.Invalid {..} => { snapshot_failure(error) }
    snapshot.SnapshotError.Maintenance {..} => { snapshot_failure(error) }
    maintenance.Denied.Importing {..} => problem(503, "maintenance", "an import is in progress", retry_after_seconds: 60)
    maintenance.Denied.Fenced {..} => problem(503, "maintenance", "writes are paused for maintenance", retry_after_seconds: 60)
    else => Err(error)
  }
}

proc snapshot_failure(error: Error) -> transport.Response {
  ok_failure(snapshot.status_for(error), snapshot.code_for(error), snapshot.message_for(error))
}

pure ok_failure(status: Int, code: Str, message: Str) -> transport.Response {
  response(status, f"{{\"error\":{{\"code\":{json.encode(code)?},\"message\":{json.encode(message)?}}}}}")
}

proc maintenance_state(db: SqliteDb) -> Result[Str, Error] {
  snapshot.state(db)
}

proc fence_check(db: SqliteDb, method: Str) -> Result[transport.Response?, Error] {
  let current = maintenance_state(db)?
  if current == "open" or (current == "fenced" and (method == "GET" or method == "HEAD")) {
    return Ok(null)
  }
  let message = if current == "importing" { "an import is in progress" } else { "writes are paused for maintenance" }
  Ok(problem(503, "maintenance", message, retry_after_seconds: 60))
}

proc handle_snapshot(request: transport.Request, db: SqliteDb, path: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let method = request.method
  if path == "/api/v1/admin/objects" {
    if method != "GET" { return Ok(problem(405, "invalid_request", "GET required")) }
    return Ok(response(200, r"""{"objects":["installation"]}"""))
  }
  let match_path = rx"\A/api/v1/admin/objects/(installation|observe:[a-z][a-z0-9-]{0,31})(/[a-z/]+)\z".captures(path)
  if match_path.is_empty() {
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  let object_name = match_path[1]
  let rest = match_path[2]
  if object_name != "installation" {
    return Ok(problem(404, "not_found", "observation stores are not part of the logical backup; back up the stopped data directory"))
  }
  if method == "POST" and !is_json(request) {
    return Ok(problem(415, "unsupported_media_type", "application/json required"))
  }
  if rest == "/maintenance" {
    if method == "GET" {
      let current = snapshot.state(db)?
      return Ok(response(200, f"{{\"object\":\"installation\",\"state\":{json.encode(current)?}}}"))
    }
    if method == "POST" {
      let value = body_json(request, 256)?
      guard let record = value.require(Map[Any]) else {
        return Err(snapshot.SnapshotError.Invalid("fenced must be a boolean"))
      }
      guard "fenced" in record else {
        return Err(snapshot.SnapshotError.Invalid("fenced must be a boolean"))
      }
      guard let fenced = record.get("fenced")?.require(Bool) else {
        return Err(snapshot.SnapshotError.Invalid("fenced must be a boolean"))
      }
      if fenced and snapshot.state(db)? == "open" {
        var failure: Str? = null
        while true {
          let outcome = rollups.finalize_hours_isolated(db, null)?
          if let problem = outcome.failure {
            failure = problem
            break
          }
          break when outcome.processed < 1000
        }
        if let problem = failure { fail problem }
      }
      db.begin(mode: .Immediate)
      defer { if db.in_transaction() { let _ = db.rollback() } }
      # Hours queued since the drain above must not be left behind for a fenced export.
      if fenced and snapshot.state(db)? == "open" { while rollups.finalize_hours(db, null)? >= 1000 {} }
      let state = snapshot.set_fence(db, fenced)?
      db.commit()
      return Ok(response(200, f"{{\"object\":\"installation\",\"state\":{json.encode(state)?}}}"))
    }
    return Ok(problem(405, "invalid_request", "method not allowed"))
  }
  if rest == "/export/manifest" {
    if method != "GET" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    let body = snapshot.export_manifest(db, "installation", now_ms)?
    return Ok(response(200, body))
  }
  if rest == "/export/rows" {
    if method != "GET" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    let table = query_value(request, "table") ?? ""
    let after = query_value(request, "after")
    let limit_text = query_value(request, "limit")
    let limit_value = snapshot.export_limit(limit_text)
    let body = snapshot.export_page(db, table, after, limit_value)?
    return Ok(response(200, body))
  }
  if rest == "/import/begin" {
    if method != "POST" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    let manifest = body_json(request, 1048576)?
    let described = manifest_object_text(manifest)?
    if described != "installation" {
      return Err(snapshot.SnapshotError.Incompatible(f"the export is for {described}, not installation"))
    }
    snapshot.begin_import(db, manifest, "installation")?
    return Ok(response(200, snapshot.status_json(db, "installation")?))
  }
  if rest == "/import/progress" {
    if method != "GET" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    return Ok(response(200, snapshot.status_json(db, "installation")?))
  }
  if rest == "/import/rows" {
    if method != "POST" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    let value = body_json(request, 8388608)?
    let body = snapshot.import_rows_body(db, value)?
    return Ok(response(200, body))
  }
  if rest == "/import/finish" {
    if method != "POST" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    let body = snapshot.finish_import(db, "installation")?
    return Ok(response(200, body))
  }
  Ok(problem(404, "not_found", "unknown object route"))
}

proc handle_ingest(request: transport.Request, db: SqliteDb, now_ms: Int) -> Result[transport.Response, Error] {
  if request.method != "POST" { return Ok(problem(405, "invalid_request", "POST required")) }
  let header = request.authorization ?? ""
  if services_admin.bearer_token(request.authorization) == null {
    return Ok(problem(401, "unauthorized", "a host bearer token is required"))
  }
  let media = (request.content_type ?? "").split(";")[0].trim().lower()
  if media != "application/vnd.stats.ingest.v2" {
    return Ok(problem(415, "invalid_request", "application/vnd.stats.ingest.v2 required"))
  }
  if let encoding = request.encoding {
    if encoding.trim().lower() != "identity" {
      return Ok(problem(415, "invalid_request", "content encodings are not accepted"))
    }
  }
  if let declared = request.content_length {
    if declared > 65536 { return Ok(problem(413, "too_large", "batch exceeds the body cap")) }
  }
  let batch = match wire.decode(request.body) {
    Ok(value) => value
    Err(frame_error.FrameError.UnknownVersion {message, ..}) => { return Ok(problem(400, "unknown_version", message)) }
    Err(frame_error.FrameError.InvalidFrame {message, ..}) => { return Ok(problem(400, "invalid_frame", message)) }
    Err(frame_error.FrameError.InvalidBatch {message, ..}) => { return Ok(problem(400, "invalid_batch", message)) }
    Err(_) => { return Ok(problem(400, "invalid_frame", "invalid or unsupported STB2 frame")) }
  }
  let result = storage.ingest_open(db, services_admin.bearer_token(request.authorization) ?? "", batch, now_ms)
  match result {
    Ok(outcome) => {
      if outcome.accepted + outcome.duplicates == 0 {
        let code = if !outcome.rejected.is_empty() { f"{outcome.rejected[0].code}" } else { "invalid_sample" }
        let body = json.encode({error: {code: code, message: "no samples were accepted"}, rejected: outcome.rejected})?
        return Ok(response(400, body))
      }
      let ack = wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
      Ok(transport.Response(status: 200, media: "application/vnd.stats.ingest-ack.v2", body: ack, retry_after_seconds: null, cache_control: "no-store"))
    }
    Err(storage.StorageError.Unauthorized {..}) => Ok(problem(401, "unauthorized", "host credential rejected"))
    Err(storage.StorageError.RateLimited {..}) => Ok(problem(429, "rate_limited", "host request rate exceeded", retry_after_seconds: 60))
    Err(error) => Err(error)
  }
}

proc handle_marker(request: transport.Request, db: SqliteDb, name: Str, now_ms: Int) -> Result[transport.Response, Error] {
  if request.method != "POST" { return Ok(problem(405, "invalid_request", "POST required")) }
  if services_admin.bearer_token(request.authorization) == null {
    return Ok(problem(401, "unauthorized", "a service deploy token is required"))
  }
  if cross_site(request) {
    return Ok(problem(403, "forbidden", "cross-origin request"))
  }
  if !is_json(request) {
    return Ok(problem(415, "unsupported_media_type", "application/json required"))
  }
  if let declared = request.content_length {
    if declared > 8192 { return Ok(problem(413, "too_large", "marker exceeds the body cap")) }
  }
  services_admin.mark_deployment(db, name, request, now_ms)
}

proc history_route(request: transport.Request, db: SqliteDb, host_id: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let items = query.params(request.target)
  let range_text = query.first(items, "range")
  let from_text = query.first(items, "from")
  let to_text = query.first(items, "to")
  let kind_text = query.first(items, "kind")
  let kinds_text = query.first(items, "kinds")
  let volume_text = query.first(items, "volume")
  # A repeated parameter uses its first value, matching URLSearchParams.get.
  guard let window = history_window.select(range_text, from_text, to_text, now_ms) else {
    return Ok(problem(400, "invalid_request", "range, from and to, or kind is not supported"))
  }
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, false)?
  let hosts = sqlite.rows(db, "SELECT 1 AS present FROM hosts WHERE host_id = ?", [host_id])?.require(List[PresentRow])?
  let versions = sqlite.rows(db, "SELECT version FROM host_history_versions WHERE host_id = ?", [host_id])?.require(List[VersionRow])?
  db.commit()
  if hosts.is_empty() { return Ok(problem(404, "not_found", "host not found")) }
  var kinds: List[history_frame.Kind] = []
  var include_volume = false
  var bundle = false
  if let requested_kinds = kinds_text {
    if kind_text != null { return Ok(problem(400, "invalid_request", "kind and kinds cannot be combined")) }
    for name in requested_kinds.split(",") {
      guard let kind = name.require(history_frame.Kind) else {
        return Ok(problem(400, "invalid_request", "kinds must be supported history kinds"))
      }
      if !(kind in kinds) { kinds += [kind] }
    }
    if volume_text != null and volume_text != "1" {
      return Ok(problem(400, "invalid_request", "volume must be 1 and requires kinds"))
    }
    include_volume = volume_text == "1"
    bundle = true
  } else {
    var selected: history_frame.Kind = .Summary
    if let requested_kind = kind_text {
      guard let kind = requested_kind.require(history_frame.Kind) else {
        return Ok(problem(400, "invalid_request", "range, from and to, or kind is not supported"))
      }
      selected = kind
    }
    if volume_text != null {
      return Ok(problem(400, "invalid_request", "volume must be 1 and requires kinds"))
    }
    kinds = [selected]
  }
  let selection: history.Selection = if bundle { .Bundle(kinds, include_volume) } else { .Single(kinds[0]) }
  let version = if versions.is_empty() { 0 } else { versions[0].version }
  let window_key = if let range = window.range { f"range={range}" } else { f"from={window.from_ms}&to={window.to_ms}" }
  let kinds_key = ([f"{kind}" for kind in kinds]).join("+") + (if include_volume { "+volume" } else { "" })
  let etag = f"\"host:{host_id}:{version}:{window_key}&to={window.to_ms}&res={window.resolution}:{kinds_key}:stc1\""
  if transport.etag_matches(request.if_none_match, etag) {
    return Ok(transport.Response(status: 304, media: "", body: b"", retry_after_seconds: null, cache_control: "no-store", etag:))
  }
  let frame = history.read_open(db, host_id, now_ms, window, selection)?
  Ok(transport.Response(status: 200, media: "application/vnd.stats.history.v1", body: frame, retry_after_seconds: null, cache_control: "no-store", etag:))
}

proc host_collection_interval(raw: Str?) -> Result[Int?, Error] {
  guard let text = raw else { return Ok(null) }
  let parsed = json.decode(text)?.require(CollectionInterval)?
  Ok(parsed.sampleIntervalMs)
}

proc handle_host_usage(request: transport.Request, db: SqliteDb, host_id: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let hosts = sqlite.rows(db, "SELECT created_at_ms, retired_at_ms, collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[HostLife])?
  if hosts.is_empty() { return Ok(problem(404, "not_found", "host not found")) }
  let host = hosts[0]
  guard let window = host_usage.usage_window(request.target, now_ms) else {
    return Ok(problem(400, "invalid_request", "fromMs and toMs must be epoch milliseconds that span at least one whole bucket inside retention"))
  }
  let interval = host_collection_interval(host.collection)?
  if window.bucketMs == 3600000 {
    db.begin(mode: .Immediate)
    defer { if db.in_transaction() { let _ = db.rollback() } }
    let _ = rollups.finalize_hours(db, host_id)?
    db.commit()
  }
  let body = host_usage.host_usage(db, host_id, window, host, interval)?
  Ok(response(200, body))
}

proc handle_host_services(request: transport.Request, db: SqliteDb, host_id: Str, now_ms: Int) -> Result[transport.Response, Error] {
  let hosts = sqlite.rows(db, "SELECT created_at_ms, retired_at_ms, collection FROM hosts WHERE host_id = ?", [host_id])?.require(List[HostLife])?
  if hosts.is_empty() { return Ok(problem(404, "not_found", "host not found")) }
  let interval = host_collection_interval(hosts[0].collection)? ?? 0
  guard let window = host_usage.resource_window(request.target, now_ms, interval) else {
    return Ok(problem(400, "invalid_request", "fromMs and toMs must be epoch milliseconds with fromMs before toMs inside retention"))
  }
  let rows = sqlite.rows(db, "SELECT bucket_ms, payload FROM rollups WHERE host_id = ? AND resolution = ? AND bucket_ms >= ? AND bucket_ms < ? ORDER BY bucket_ms", [host_id, window.resolution, window.fromMs, window.toMs])?.require(List[RollupUsageRow])?
  let mapped = [host_usage.ResourceRow(bucketMs: row.bucket_ms, payload: row.payload) for row in rows]
  let body = host_usage.host_service_resources(db, host_id, window, mapped)?
  Ok(response(200, body))
}

proc handle_api(request: transport.Request, db: SqliteDb, metrics_db: SqliteDb?, snapshot_value: runtime.RuntimeSnapshot?, now_ms: Int, read_application: comparison.ApplicationReader?) -> Result[transport.Response, Error] {
  let path = request.target.split("?")[0]
  let method = request.method
  let parts = path.split("/")
  if method == "POST" and rx"\A/api/v1/services/[A-Za-z0-9:_-]+/deployments\z".matches(path) {
    return Ok(problem(405, "invalid_request", "post deploy markers to /ingest/services/NAME/deployments"))
  }
  if method == "POST" and (path == "/api/v1/admin/hosts" or path == "/api/v1/admin/services" or rx"\A/api/v1/admin/hosts/[^/]+/retire\z".matches(path)) and !is_json(request) {
    return Ok(problem(415, "unsupported_media_type", "application/json required"))
  }
  if method == "PATCH" and (path.starts_with("/api/v1/admin/services/") or path.starts_with("/api/v1/admin/hosts/")) and !is_json(request) {
    return Ok(problem(415, "unsupported_media_type", "application/json required"))
  }
  if path == "/api/v1/admin/objects" or path.starts_with("/api/v1/admin/objects/") {
    return handle_snapshot(request, db, path, now_ms)
  }
  let denied = fence_check(db, method)?
  if let fence = denied { return Ok(fence) }
  if path == "/api/v1/runtime" {
    if method != "GET" { return Ok(problem(405, "invalid_request", "GET required")) }
    let current = if let value = snapshot_value { value } else {
      let process = runtime.measure_process(now_ms)
      runtime.make_snapshot(now_ms, null, process, 0, 0, 0, [], null, 0)
    }
    return Ok(response(200, runtime.snapshot_json(current)?))
  }
  if path == "/api/v1/ui-journeys" {
    if method != "POST" { return Ok(problem(405, "invalid_request", "POST required")) }
    return Ok(problem(503, "unavailable", "browser observations are unavailable"))
  }
  if !rx"\A/(hosts|admin/hosts|services|admin/services)(/[A-Za-z0-9:_-]+)*\z".matches(path[7..]) {
    return Ok(problem(404, "not_found", "unknown API route"))
  }
  if path == "/api/v1/hosts" {
    if method == "GET" { return host_list.response_open(db, request.target, now_ms) }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if path == "/api/v1/hosts/retired" {
    if method == "GET" { return host_admin.retired(db, request.target, now_ms) }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if path == "/api/v1/services" {
    if method == "GET" { return service_list.response_open(db, request.target, now_ms) }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if path == "/api/v1/admin/hosts" {
    if method == "POST" { return host_admin.create_host(db, request, now_ms) }
    if method == "GET" { return host_admin.admin_list(db, now_ms) }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if path == "/api/v1/admin/services" {
    if method == "POST" { return services_admin.create_service(db, request, now_ms) }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  let comparison_match = rx"\A/api/v1/services/([^/]+)/deployments/([^/]+)/comparison\z".captures(path)
  if !comparison_match.is_empty() {
    if method != "GET" { return Ok(problem(405, "invalid_request", "method not allowed")) }
    return comparison.compare_route(db, comparison_match[1], comparison_match[2], request.target, now_ms, read_application)
  }
  if parts.len() >= 5 and parts[1] == "api" and parts[2] == "v1" and parts[3] == "hosts" {
    let host_id = parts[4]
    if !HOST_ID.matches(host_id) { return Ok(problem(404, "not_found", "unknown object route")) }
    if parts.len() == 5 {
      if method == "GET" { return host_admin.single(db, host_id, now_ms) }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    if parts.len() == 6 {
      if method != "GET" { return Ok(problem(404, "not_found", "unknown object route")) }
      if parts[5] == "latest" or parts[5] == "system" {
        return host_details.response_open(db, host_id, parts[5] == "system")
      }
      if parts[5] == "history" {
        return history_route(request, db, host_id, now_ms)
      }
      if parts[5] == "usage" {
        return handle_host_usage(request, db, host_id, now_ms)
      }
      if parts[5] == "services" {
        return handle_host_services(request, db, host_id, now_ms)
      }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if parts.len() >= 6 and parts[1] == "api" and parts[2] == "v1" and parts[3] == "admin" and parts[4] == "hosts" {
    let host_id = parts[5]
    if parts.len() == 6 {
      if method == "PATCH" { return host_admin.patch_host(db, host_id, request, now_ms) }
      if method == "DELETE" { return host_admin.revoke_host(db, host_id, now_ms) }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    if parts.len() == 7 {
      if parts[6] == "retire" and method == "POST" { return host_admin.retire_host(db, host_id, request, now_ms) }
      if parts[6] == "rotate" and method == "POST" { return host_admin.rotate_host(db, host_id) }
      if parts[6] == "purge" and method == "DELETE" { return host_admin.purge_host(db, host_id) }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if parts.len() >= 6 and parts[1] == "api" and parts[2] == "v1" and parts[3] == "admin" and parts[4] == "services" {
    let name = parts[5]
    if parts.len() == 6 {
      if method == "DELETE" { return services_admin.delete_service(db, name) }
      if method == "PATCH" { return services_admin.update_service(db, name, request) }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    if parts.len() == 7 {
      if parts[6] == "rotate" and method == "POST" { return services_admin.rotate_deploy_token(db, name) }
      return Ok(problem(404, "not_found", "unknown object route"))
    }
    if parts.len() == 8 and parts[6] == "token" and parts[7] == "rotate" and method == "POST" {
      return services_admin.rotate_ingest_token(db, name)
    }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  if parts.len() >= 5 and parts[1] == "api" and parts[2] == "v1" and parts[3] == "services" {
    if service_detail.matches(path) {
      if method != "GET" {
        if parts.len() == 5 or (parts.len() == 6 and parts[5] == "deployments") {
          return Ok(problem(405, "invalid_request", "method not allowed"))
        }
        return Ok(problem(404, "not_found", "unknown object route"))
      }
      return service_detail.response_open(db, request.target, now_ms)
    }
    return Ok(problem(404, "not_found", "unknown object route"))
  }
  Ok(problem(404, "not_found", "unknown object route"))
}

proc dispatch(request: transport.Request, db: SqliteDb, identity: Str?, clock: proc() -> Int, metrics_db: SqliteDb?, snapshot_value: runtime.RuntimeSnapshot?, read_application: comparison.ApplicationReader?) -> Result[transport.Response, Error] {
  let now_ms = clock()
  let path = request.target.split("?")[0]
  if path == "/health" and request.method == "GET" {
    return health_check.response(db, metrics_db, now_ms)
  }
  if path == "/api/observe/stats-infra/metrics/native" {
    if request.method != "GET" { return Ok(problem(405, "invalid_request", "GET required")) }
    if identity == null { return Ok(problem(401, "unauthorized", "gateway identity is required")) }
    guard let store = metrics_db else { return Ok(problem(503, "unavailable", "native metrics store is unavailable")) }
    let pieces = request.target.split("?")
    let target = "/native" + (if pieces.len() > 1 { "?" + pieces[1..].join("?") } else { "" })
    return metrics_store.handle(store, "GET", target)
  }
  if observe_path(path) {
    if path.starts_with("/api/observe") {
      if identity == null { return Ok(problem(401, "unauthorized", "gateway identity is required")) }
      return Ok(problem(503, "unavailable", "observability is not available on this target"))
    }
    return Ok(problem(503, "unavailable", "observability is not available on this target"))
  }
  if path == "/ingest/v1/batches" {
    return Ok(problem(410, "gone", "this ingest protocol was removed; upgrade the agent to one that posts to /ingest/v2/batches"))
  }
  if path == "/ingest/v2/batches" {
    return handle_ingest(request, db, now_ms)
  }
  if request.method == "POST" and rx"\A/ingest/services/[^/]+/deployments\z".matches(path) {
    let parts = path.split("/")
    return handle_marker(request, db, parts[3], now_ms)
  }
  if path.starts_with("/ingest/observe/") {
    let match_path = rx"\A/ingest/observe/v1/([a-z][a-z0-9-]{0,31})/batches\z".captures(path)
    if match_path.is_empty() { return Ok(problem(404, "not_found", "unknown ingest route")) }
    if request.method != "POST" { return Ok(problem(405, "invalid_request", "POST required")) }
    if services_admin.bearer_token(request.authorization) == null {
      return Ok(problem(401, "unauthorized", "a service ingest token is required"))
    }
    return Ok(problem(503, "unavailable", "observability is not available on this target"))
  }
  if path.starts_with("/api/v1/") {
    if identity == null { return Ok(problem(401, "unauthorized", "gateway identity is required")) }
    if cross_site(request) { return Ok(problem(403, "forbidden", "cross-origin request")) }
    return handle_api(request, db, metrics_db, snapshot_value, now_ms, read_application)
  }
  Ok(problem(404, "not_found", "unsupported receiver route"))
}

## Handle one parsed request against an opened installation database and clock; unexpected failures are returned for the caller to log.
export proc handle(request: transport.Request, db: SqliteDb, identity: Str?, clock: proc() -> Int, metrics_db: SqliteDb? = null, snapshot_value: runtime.RuntimeSnapshot? = null, read_application: comparison.ApplicationReader? = null) -> Result[transport.Response, Error] {
  let result = dispatch(request, db, identity, clock, metrics_db, snapshot_value, read_application)
  match result {
    Ok(response_value) => Ok(with_no_store(response_value))
    Err(error) => api_failure(error)
  }
}
