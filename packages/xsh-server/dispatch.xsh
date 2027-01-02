##! Request authorization and dispatch to receiver, observation, page and asset routes.
use assets
use comparison
use config
use health_check
use http
use observations
use observe_http
use observe_routes
use observe_store
use pages
use query
use routes
use runtime
use services_admin
use transport
use worker_state

const IDENTITY = rx"\A(user:[^\s,]+|tags:tag:[a-z0-9-]+(,tag:[a-z0-9-]+)*)\z"
const PAGE = rx"\A/(services|host/[A-Za-z0-9:_-]+|service/[A-Za-z0-9:_-]+)?\z"
const MARKER = rx"\A/ingest/services/[^/]+/deployments\z"
const NATIVE_METRICS = "/api/observe/stats-infra/metrics/native"
# Asset URLs carry no version, so browsers must revalidate them against the ETag.
const ASSET_CACHE = "private, no-cache"
const APPLICATION_EVENT_LIMIT = 5000
const COMPRESSED_MEDIA = ["application/vnd.stats.history.v1", "application/json", "text/html"]
const IMPORT_LIMITS: Map[Int] = {
  "/api/v1/admin/objects/installation/import/begin": 1048576,
  "/api/v1/admin/objects/installation/import/rows": 8388608,
}

## Worker state needed to answer one request.
export type Context = {
  db: SqliteDb, metrics_db: SqliteDb, subject: worker_state.Subject, assets_dir: Path,
  auth: config.Auth, loopback: Bool, transport: Str, now_ms: Int, release: Str?,
}
type Decision = {ok: Bool, status: Int, message: Str}
type ServiceRow = {expected_producers: Int?, lifecycle: Str}
type Failure = {code: Str}
type FailureBody = {error: Failure}

proc problem(status: Int, code: Str, message: Str) -> Result[http.Response, Error] {
  Ok(http.response(status, "application/json", bytes.from_text(json.encode({error: {code, message}})?)))
}

pure with_header(headers: List[http.Header], name: Str, value: Str) -> List[http.Header] {
  [@[item for item in headers if item.name.lower() != name.lower()], http.Header(name:, value:)]
}

pure cross_site(request: http.Request) -> Bool {
  if request.method in ["GET", "HEAD", "OPTIONS"] { return false }
  if let origin = http.header(request, "origin") {
    if origin != request.origin { return true }
  }
  http.header(request, "sec-fetch-site") == "cross-site"
}

pure tailscale_decision(request: http.Request, context: Context) -> Decision {
  if context.transport != "unix" and !context.loopback {
    return Decision(ok: false, status: 401, message: "requests must arrive through tailscale serve on loopback")
  }
  let login = http.header(request, "tailscale-user-login")
  if login == null or login == "" {
    return Decision(ok: false, status: 401, message: "a Tailscale identity is required")
  }
  Decision(ok: true, status: 200, message: "")
}

pure gateway_decision(request: http.Request, secret: Str) -> Decision {
  if secret == "" { return Decision(ok: false, status: 503, message: "gateway identity is not configured") }
  guard let supplied = http.header(request, "stats-gateway-secret") else {
    return Decision(ok: false, status: 401, message: "gateway identity is required")
  }
  let matches = crypto.constant_time_equal(bytes.from_text(secret), bytes.from_text(supplied))
  let identity = http.header(request, "stats-tailnet-identity")
  let valid_identity = if let value = identity {
    value.count_chars() <= 512 and IDENTITY.matches(value)
  } else { false }
  if !matches or !valid_identity {
    return Decision(ok: false, status: 401, message: "gateway identity is required")
  }
  Decision(ok: true, status: 200, message: "")
}

pure authorize(request: http.Request, context: Context) -> Decision {
  if context.auth.kind == .Gateway { gateway_decision(request, context.auth.secret) } else { tailscale_decision(request, context) }
}

proc denied(decision: Decision) -> Result[http.Response, Error] {
  let code = if decision.status == 503 { "unavailable" } else { "unauthorized" }
  problem(decision.status, code, decision.message)
}

## Largest body accepted for this request; only an authorized import may exceed the default.
export pure body_limit(request: http.Request, context: Context) -> Int {
  guard let limit = IMPORT_LIMITS.get(request.path) else { return http.MAX_BODY }
  if authorize(request, context).ok { limit } else { http.MAX_BODY }
}

proc clock() -> Int { time.now() }
proc monotonic() -> Int { time.monotonic() ?? 0 }

pure adapt(inner: transport.Response) -> http.Response {
  var headers: List[http.Header] = []
  if let delay = inner.retry_after_seconds { headers += [http.Header(name: "Retry-After", value: f"{delay}")] }
  if let cache = inner.cache_control { headers += [http.Header(name: "Cache-Control", value: cache)] }
  if let etag = inner.etag { headers += [http.Header(name: "ETag", value: etag)] }
  http.Response(status: inner.status, media: if inner.media == "" { null } else { inner.media }, body: inner.body, headers:)
}

proc read_application(root: Path, service: Str, now_ms: Int, from_ms: Int, to_ms: Int) -> Result[observe_store.ExternalRead, Error] {
  with store = observations.open(root, service)? {
    observe_store.read_external_events(store, service, now_ms, from_ms, to_ms, APPLICATION_EVENT_LIMIT, true)?
  }?
}

proc application_evidence(root: Path, service: Str, now_ms: Int, from_ms: Int, to_ms: Int) -> comparison.ApplicationEvidence {
  match read_application(root, service, now_ms, from_ms, to_ms) {
    Ok(value) => comparison.Read(value)
    Err(_) => comparison.Failed
  }
}

proc receive(request: http.Request, context: Context, identity: Str? = null) -> Result[http.Response, Error] {
  let length = if request.too_large { http.MAX_BODY + 1 } else { request.body.len() }
  let inner = transport.Request(
    method: request.method, target: request.target, authorization: http.header(request, "authorization"),
    content_type: http.header(request, "content-type"), encoding: http.header(request, "content-encoding"),
    gateway_secret: null, tailnet_identity: null, body: request.body, origin: http.header(request, "origin"),
    request_origin: request.origin, sec_fetch_site: http.header(request, "sec-fetch-site"),
    if_none_match: http.header(request, "if-none-match"), content_length: length,
  )
  let snapshot: runtime.RuntimeSnapshot? = if identity != null and request.path == "/api/v1/runtime" { worker_state.snapshot(context.subject)? } else { null }
  Ok(adapt(routes.handle(inner, context.db, identity, clock, context.metrics_db, snapshot, comparison.ApplicationReader(root: context.subject.observe_dir, read: application_evidence))?))
}

proc negotiated(request: http.Request, response: http.Response) -> Result[http.Response, Error] {
  if request.method != "GET" or !(response.status in [200, 304]) { return Ok(response) }
  if response.status == 200 and !((response.media ?? "").split(";")[0] in COMPRESSED_MEDIA) { return Ok(response) }
  let headers = with_header(response.headers, "Vary", "Accept-Encoding")
  if response.status == 200 {
    if let coding = assets.accepted_coding(http.header(request, "accept-encoding")) {
      return Ok({...response, body: compression.compress(response.body, .Gzip)?, headers: with_header(headers, "Content-Encoding", coding)})
    }
  }
  Ok({...response, headers: headers})
}

proc finish(response: http.Response) -> http.Response {
  var headers = response.headers
  for item in [
    http.Header(name: "Content-Security-Policy", value: "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; font-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"),
    http.Header(name: "X-Content-Type-Options", value: "nosniff"),
    http.Header(name: "X-Frame-Options", value: "DENY"),
    http.Header(name: "Referrer-Policy", value: "no-referrer"),
    http.Header(name: "Permissions-Policy", value: "camera=(), microphone=(), geolocation=(), payment=()"),
  ] { headers = with_header(headers, item.name, item.value) }
  if !(headers |> any { .name == "Cache-Control" }) { headers += [http.Header(name: "Cache-Control", value: "no-store")] }
  {...response, headers: headers}
}

proc log_rejection(event: Str, request: http.Request, response: http.Response) -> Result[Unit, Error] {
  return Ok(()) when response.status < 400
  guard let failure = json.decode(response.body.decode_lossy())?.require(FailureBody) else { return Ok(()) }
  var fields: Map[Str] = {event: event, code: failure.error.code}
  # An STB2 frame names its host in the 16 bytes after the magic and version.
  if event == "ingest_rejected" and response.status in [400, 401, 429] and request.body.len() >= 22 and request.body.starts_with(b"STB2") {
    fields["hostId"] = f"h_{request.body[6..22].hex()}"
  }
  eprint --flush f"{json.encode(fields)?}"
  Ok(())
}

proc ingest(request: http.Request, context: Context, event: Str) -> Result[http.Response, Error] {
  let response = receive(request, context)?
  log_rejection(event, request, response)?
  Ok(response)
}

proc observe(request: http.Request, context: Context, service: Str, path: Str) -> Result[http.Response, Error] {
  let rows = sqlite.rows(context.db, "SELECT expected_producers, lifecycle FROM services WHERE name = ?", [service])?.require(List[ServiceRow])?
  if rows.is_empty() { return problem(404, "not_found", "unknown observed service") }
  let parsed = observe_routes.ParsedRequest(
    method: request.method, path:, query: [observe_routes.QueryParam(key: item.key, value: item.value) for item in query.params(request.target)],
    content_type: http.header(request, "content-type"), content_length: request.body.len(), body: request.body.decode_lossy(),
  )
  let registration = observe_routes.ServiceRegistration(name: service, expectedProducers: rows[0].expected_producers, finite: rows[0].lifecycle == "finite")
  with store = observations.open(context.subject.observe_dir, service)? {
    let inner = observe_routes.handle(parsed, store, registration, {nowMs: context.now_ms, monotonic: monotonic})?
    http.Response(
      status: inner.status, media: if "Content-Type" in inner.headers { inner.headers.get("Content-Type")? } else { null },
      body: if let text = inner.body { bytes.from_text(text) } else { b"" },
      headers: [http.Header(name: key, value: inner.headers.get(key)?) for key in inner.headers.keys() if key != "Content-Type"],
    )
  }?
}

proc observe_ingest(request: http.Request, context: Context) -> Result[http.Response, Error] {
  guard let service = observe_http.ingest_service(request.path) else { return problem(404, "not_found", "unknown ingest route") }
  if request.method != "POST" { return problem(405, "invalid_request", "POST required") }
  let token = services_admin.bearer_token(http.header(request, "authorization"))
  if token == null { return problem(401, "unauthorized", "a service ingest token is required") }
  let accepted = match services_admin.authenticate_ingest_token(context.db, service, token) {
    Ok(value) => value
    Err(_) => { return problem(503, "unavailable", "the ingest credential cannot be checked now") }
  }
  if !accepted { return problem(401, "unauthorized", "ingest credential rejected") }
  if !observe_http.is_json_content_type(http.header(request, "content-type")) { return problem(415, "unsupported_media_type", "application/json required") }
  if request.too_large { return problem(413, "too_large", "batch exceeds the body cap") }
  observe(request, context, service, observe_http.INGEST_BATCH_PATH)
}

proc observe_api(request: http.Request, context: Context) -> Result[http.Response, Error] {
  guard let service = observe_http.api_service(request.path) else { return problem(404, "not_found", "unknown observe route") }
  let path = observe_http.api_route_path(request.path) ?? "/"
  if request.method == "GET" { return negotiated(request, observe(request, context, service, path)?) }
  guard let limit = observe_http.state_write_cap(request.method, request.path) else { return problem(405, "invalid_request", "method not allowed") }
  if http.header(request, "origin") != request.origin { return problem(403, "forbidden", "cross-origin request") }
  if request.too_large or request.body.len() > limit { return problem(413, "too_large", "body exceeds the cap") }
  observe(request, context, service, path)
}

proc api(request: http.Request, context: Context) -> Result[http.Response, Error] {
  if request.path == NATIVE_METRICS { return negotiated(request, receive(request, context, "tailnet")?) }
  if request.path.starts_with("/api/observe/") { return observe_api(request, context) }
  if cross_site(request) { return problem(403, "forbidden", "cross-origin request") }
  if request.too_large { return problem(413, "too_large", "body exceeds the cap") }
  negotiated(request, receive(request, context, "tailnet")?)
}

proc fetch(targets: List[Str], earlier: Map[pages.ApiResponse], context: Context) -> Result[Map[pages.ApiResponse], Error] {
  var responses = earlier
  for target in targets {
    let path = target.split("?")[0]
    fail "a page may only read API routes" unless path.starts_with("/api/")
    let inner = http.Request(method: "GET", target:, path:, query: null, origin: "", headers: {}, body: b"", too_large: false)
    let reply = api(inner, context)?
    responses[target] = pages.ApiResponse(status: reply.status, media: reply.media ?? "", body: reply.body)
  }
  Ok(responses)
}

proc page(request: http.Request, context: Context) -> Result[http.Response, Error] {
  let first = fetch(pages.needs(request.target, context.now_ms)?, {}, context)?
  let all = fetch(pages.needs_after(request.target, first, context.now_ms)?, first, context)?
  let rendered = pages.render(request.target, all, context.now_ms)?
  negotiated(request, http.response(rendered.status, rendered.media, rendered.body))
}

proc route(request: http.Request, context: Context) -> Result[http.Response, Error] {
  let path = request.path
  if path == "/health" and request.method == "GET" {
    return Ok(adapt(health_check.response(context.db, context.metrics_db, context.now_ms, context.release)?))
  }
  if path == "/ingest/v1/batches" or path == "/ingest/v2/batches" { return ingest(request, context, "ingest_rejected") }
  if request.method == "POST" and MARKER.matches(path) { return ingest(request, context, "deploy_mark_rejected") }
  if path.starts_with("/ingest/observe/") { return observe_ingest(request, context) }
  let is_api = path.starts_with("/api/v1/") or path.starts_with("/api/observe/")
  if path == NATIVE_METRICS and request.method != "GET" { return problem(405, "invalid_request", "GET required") }
  if !is_api and !(request.method in ["GET", "HEAD"]) { return problem(405, "invalid_request", "method not allowed") }
  let decision = authorize(request, context)
  if !decision.ok { return denied(decision) }
  if is_api { return api(request, context) }
  if PAGE.matches(path) { return page(request, context) }
  let asset = assets.serve(context.assets_dir, request)?
  let cache = if path.starts_with("/assets/") and asset.status < 400 { ASSET_CACHE } else { "no-store" }
  Ok({...asset, headers: with_header(asset.headers, "Cache-Control", cache)})
}

## Handle one parsed request after transport framing.
export proc handle(request: http.Request, context: Context) -> Result[http.Response, Error] {
  match route(request, context) {
    Ok(value) => Ok(finish(value))
    Err(error) => {
      if context.db.in_transaction() { context.db.rollback() }
      let path = if request.path.count_chars() > 256 { request.path[..256] } else { request.path }
      let message = if error.message.count_chars() > 200 { error.message[..200] } else { error.message }
      eprint --flush f"{json.encode({event: "request_failed", method: request.method, path: path, message: message})?}"
      Ok(finish(problem(500, "internal", "internal error")?))
    }
  }
}

## Build the secured response for a request whose framing was invalid.
export proc framing_error() -> Result[http.Response, Error] {
  Ok(finish(problem(400, "invalid_request", "invalid request framing")?))
}
