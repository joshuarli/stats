##! One request on a disposable loopback connection backed by a Stats fixture.
use frame_error
use gateway
use history
use history_frame
use history_window
use host_details
use host_list
use maintenance
use meter
use operation
use project_list
use service_detail
use service_list
use storage
use system_record
use transport
use wire

const INGEST = "/ingest/v2/batches"
const HOST_PATH = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/(latest|system)\z"
const SUMMARY_PATH = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/history\z"
enum HistoryQuery { InvalidWindow, Host(Str, Selection) }
enum Selection { Read(history_window.Window, history.Selection), Reject(QueryError) }
enum QueryError: Str {
  InvalidKind = "range, from and to, or kind is not supported",
  Combined = "kind and kinds cannot be combined",
  InvalidKinds = "kinds must be supported history kinds",
  InvalidVolume = "volume must be 1 and requires kinds",
}
const HOST_TOKEN = rx"\ABearer nft_[A-Za-z0-9_-]{43}\z"
type Handled = {response: transport.Response, work: Result[operation.Work, Error]?}
type HostMatch = {present: Int}
enum ProblemCode: Str { InvalidRequest = "invalid_request", Unauthorized = "unauthorized", UnknownVersion = "unknown_version", InvalidFrame = "invalid_frame", InvalidBatch = "invalid_batch", RateLimited = "rate_limited", NotFound = "not_found", Internal = "internal", Maintenance = "maintenance", TooLarge = "too_large" }
## Classified ingest work or its failure, alongside response delivery.
export type Observed = {work: Result[operation.Work, Error]?, summary: operation.Summary?, delivery: Result[Unit, Error]}

pure problem(status: Int, code: ProblemCode, message: Str, retry_after_seconds: Int? = null) -> Result[transport.Response, Error] {
  let body = json.encode({error: {code, message}})?
  Ok(transport.Response(status:, retry_after_seconds:, media: "application/json", body: bytes.from_text(body)))
}

enum IngestBody { WrongMethod, WrongMedia, Encoded, Identity }

pure classify(request: transport.Request) -> IngestBody {
  return WrongMethod when request.method != "POST"
  return WrongMedia when (request.content_type ?? "").split(";")[0].trim().lower() != "application/vnd.stats.ingest.v2"
  return Encoded when (request.encoding ?? "identity").trim().lower() != "identity"
  Identity
}

proc check_maintenance(database: Path, write: Bool, tally: SqliteDb? = null) {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    defer { if db.in_transaction() { db.rollback() } }
    maintenance.check(db, write, tally:)
  }
}

proc ingest(request: transport.Request, database: Path, now_ms: Int, tally: SqliteDb, content: IngestBody, input_bytes: Int) -> Result[Handled, Error] {
  let work: Result[operation.Work, Error] = Ok(operation.empty(input_bytes))
  let fence = check_maintenance(database, request.method != "GET" and request.method != "HEAD", tally:)
  if fence is Err(maintenance.Denied.Importing {..}) { return Handled(problem(503, .Maintenance, "an import is in progress", retry_after_seconds: 60)?, work:) }
  if fence is Err(maintenance.Denied.Fenced {..}) { return Handled(problem(503, .Maintenance, "writes are paused for maintenance", retry_after_seconds: 60)?, work:) }
  fence?
  if content == .WrongMethod { return Handled(response: problem(405, .InvalidRequest, "POST required")?, work:) }
  let header = request.authorization ?? ""
  if !HOST_TOKEN.matches(header) { return Handled(response: problem(401, .Unauthorized, "a host bearer token is required")?, work:) }
  if content == .WrongMedia {
    return Handled(response: problem(415, .InvalidRequest, "application/vnd.stats.ingest.v2 required")?, work:)
  }
  if content == .Encoded {
    return Handled(response: problem(415, .InvalidRequest, "content encodings are not accepted")?, work:)
  }
  let batch = match wire.decode(request.body) {
    Ok(value) => value
    Err(frame_error.FrameError.UnknownVersion {message, ..}) => { return Handled(response: problem(400, .UnknownVersion, message)?, work:) }
    Err(frame_error.FrameError.InvalidFrame {message, ..}) => { return Handled(response: problem(400, .InvalidFrame, message)?, work:) }
    Err(frame_error.FrameError.InvalidBatch {message, ..}) => { return Handled(response: problem(400, .InvalidBatch, message)?, work:) }
    Err(system_record.SystemError.InvalidBatch {..}) => { return Handled(response: problem(400, .InvalidBatch, "invalid system data")?, work:) }
    Err(_) => { return Handled(response: problem(400, .InvalidFrame, "invalid or unsupported STB2 frame")?, work:) }
  }
  let result = storage.ingest(database, header[7..], batch, now_ms, tally:)
  if result is Err(maintenance.Denied.Importing {..}) { return Handled(problem(503, .Maintenance, "an import is in progress", retry_after_seconds: 60)?, work:) }
  if result is Err(maintenance.Denied.Fenced {..}) { return Handled(problem(503, .Maintenance, "writes are paused for maintenance", retry_after_seconds: 60)?, work:) }
  if result is Err(storage.StorageError.Unauthorized {..}) {
    return Handled(response: problem(401, .Unauthorized, "host credential rejected")?, work:)
  }
  if result is Err(storage.StorageError.RateLimited {..}) {
    return Handled(response: problem(429, .RateLimited, "host request rate exceeded", retry_after_seconds: 60)?, work:)
  }
  let outcome = result?
  let completed = operation.completed(input_bytes, batch.samples.len(), outcome)?
  if outcome.accepted + outcome.duplicates == 0 {
    let code = outcome.rejected[0].code
    let body = json.encode({error: {code, message: "no samples were accepted"}, rejected: outcome.rejected})?
    return Handled(response: transport.Response(status: 400, retry_after_seconds: null, media: "application/json", body: bytes.from_text(body)), work: Ok(completed))
  }
  let body = wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
  Handled(response: transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.ingest-ack.v2", body:), work: Ok(completed))
}

pure history_query(request: transport.Request, now_ms: Int) -> HistoryQuery? {
  return null when request.method != "GET"
  let target = request.target.split("?")
  let parts = SUMMARY_PATH.captures(target[0])
  return null when parts.is_empty()
  var range_value = null
  var kind = null
  var kinds = null
  var volume = null
  var from = null
  var to = null
  if target.len() > 1 {
    for item in target[1..].join("?").split("&") {
      continue when item == ""
      let pair = item.split("=")
      guard let key = pair[0].percent_decode(plus_as_space: true) else { continue }
      let raw = pair[1..].join("=")
      let value = raw.percent_decode(plus_as_space: true) ?? raw
      if key == "range" {
        if range_value == null { range_value = value }
      } else if key == "kind" {
        if kind == null { kind = value }
      } else if key == "kinds" {
        if kinds == null { kinds = value }
      } else if key == "volume" {
        if volume == null { volume = value }
      } else if key == "from" {
        if from == null { from = value }
      } else if key == "to" {
        if to == null { to = value }
      }
    }
  }
  guard let window = history_window.select(range_value, from, to, now_ms) else { return .InvalidWindow }
  let host = parts[1]
  if kinds != null {
    return .Host(host, .Reject(.Combined)) when kind != null
    var requested: List[history_frame.Kind] = []
    for name in kinds.split(",") {
      let value = name.require(history_frame.Kind) ?? { |_| return .Host(host, .Reject(.InvalidKinds)) }
      if !(value in requested) { requested += [value] }
    }
    return .Host(host, .Reject(.InvalidVolume)) when volume != null and volume != "1"
    return .Host(host, .Read(window, .Bundle(requested, volume != null)))
  }
  let value = (kind ?? "summary").require(history_frame.Kind) ?? { |_| return .Host(host, .Reject(.InvalidKind)) }
  return .Host(host, .Reject(.InvalidVolume)) when volume != null
  (.Host(host, .Read(window, .Single(value))))
}

proc query(request: transport.Request, database: Path, secret: Str, now_ms: Int, projects: Str?) -> Result[Handled, Error] {
  guard gateway.authorized(request, secret) else {
    return Handled(response: problem(401, .Unauthorized, "gateway identity is required")?, work: null)
  }
  let path = request.target.split("?")[0]
  # Public marker writes are rejected before the installation is called.
  if request.method == "POST" and rx"\A/api/v1/services/[A-Za-z0-9:_-]+/deployments\z".matches(path) {
    return Handled(problem(405, .InvalidRequest, "post deploy markers to /ingest/services/NAME/deployments")?, null)
  }
  # Check before dispatch for errors that do not read data; each protected read
  # checks again on its own snapshot to close the maintenance race.
  check_maintenance(database, request.method != "GET" and request.method != "HEAD")
  if request.method != "GET" and rx"\A/api/v1/services/[A-Za-z0-9:_-]+(?:/deployments)?\z".matches(path) {
    return Handled(problem(405, .InvalidRequest, "method not allowed")?, null)
  }
  if request.method == "GET" {
    if path == "/api/v1/hosts" {
      return Handled(host_list.response(database, request.target, now_ms)?, null)
    }
    let host = HOST_PATH.captures(path)
    if !host.is_empty() {
      return Handled(host_details.response(database, host[1], host[2] == "system")?, null)
    }
    if path == "/api/v1/projects" {
      return Handled(project_list.response(database, projects, now_ms)?, null)
    }
    if path == "/api/v1/services" {
      return Handled(service_list.response(database, request.target, now_ms)?, null)
    }
    if service_detail.matches(path) {
      return Handled(service_detail.response(database, request.target, now_ms)?, null)
    }
  }
  guard let selected = history_query(request, now_ms) else {
    return Handled(response: problem(404, .NotFound, "unsupported receiver route")?, work: null)
  }
  let selected_host = match selected {
    InvalidWindow => { return Handled(problem(400, .InvalidRequest, "range, from and to, or kind is not supported")?, null) }
    Host(host_id, selection) => {host_id, selection}
  }
  let host_id = selected_host.host_id
  let hosts = with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    defer { if db.in_transaction() { db.rollback() } }
    maintenance.check(db, false)
    sqlite.rows(db, "SELECT 1 AS present FROM hosts WHERE host_id = ?", [host_id])?.require(List[HostMatch])?
  }?
  guard !hosts.is_empty() else { return Handled(problem(404, .NotFound, "host not found")?, null) }
  let frame = match selected_host.selection {
    Reject(reason) => { return Handled(problem(400, .InvalidRequest, f"{reason}")?, null) }
    Read(window, families) => history.read(database, host_id, now_ms, window, families)?
  }
  Handled(response: transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.history.v1", body: frame), work: null)
}

## Handles one synthetic request. The test owns the socket and disposable database.
export proc serve(connection: TcpConnection, database: Path, gateway_secret: Str, now_ms: Int, projects: Str? = null) -> Result[Unit, Error] {
  let observed = serve_observed(connection, database, gateway_secret, now_ms, projects)?
  observed.delivery?
}

## Handles a request and returns its host.ingest work when classification succeeds.
export proc serve_observed(connection: TcpConnection, database: Path, gateway_secret: Str, now_ms: Int, projects: Str? = null) -> Result[Observed, Error] {
  let started = time.monotonic()
  let request = transport.read_request(connection)
  if request is Ok(_) and request?.target == INGEST {
    let operation_started = started?
    with tally = sqlite.memory()? {
      meter.initialize(tally)
      let content = classify(request?)
      let input_bytes = if content == .Identity { request?.body.len() } else { 0 }
      let result = ingest(request?, database, now_ms, tally, content, input_bytes)
      let handled = if let Err(error) = result {
        let work: Result[operation.Work, Error]? = Err(error)
        Handled(response: problem(500, .Internal, "receiver failed")?, work:)
      } else { result? }
      let measured = handled.work
      let work = if measured != null and measured is Ok(_) { measured? } else { {...operation.empty(input_bytes), received: meter.received(tally)?} }
      let rows = meter.snapshot(tally)?
      let durationMs = (time.monotonic()? - operation_started + 500000) / 1000000
      let summary = operation.Summary(operation: .HostIngest, work:, rows:, durationMs:)
      let delivery = transport.respond(connection, handled.response)
      return Ok(Observed(work: handled.work, summary:, delivery:))
    }
  }
  let handled = if request is Err(transport.TransportError.BodyTooLarge {..}) {
    Handled(response: problem(413, .TooLarge, "batch exceeds the body cap")?, work: null)
  } else if request is Err(_) {
    Handled(response: problem(400, .InvalidRequest, "invalid request framing")?, work: null)
  } else {
    let result = query(request?, database, gateway_secret, now_ms, projects)
    if result is Err(maintenance.Denied.Importing {..}) {
      Handled(problem(503, .Maintenance, "an import is in progress", retry_after_seconds: 60)?, null)
    } else if result is Err(maintenance.Denied.Fenced {..}) {
      Handled(problem(503, .Maintenance, "writes are paused for maintenance", retry_after_seconds: 60)?, null)
    } else if result is Err(_) {
      Handled(response: problem(500, .Internal, "internal error")?, work: null)
    } else { result? }
  }
  let delivery = transport.respond(connection, handled.response)
  Observed(work: handled.work, summary: null, delivery:)
}
