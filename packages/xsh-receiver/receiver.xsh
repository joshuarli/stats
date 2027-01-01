##! One request on a disposable loopback connection backed by a Stats fixture.
use frame_error
use gateway
use history
use meter
use operation
use storage
use system_record
use transport
use wire

const INGEST = "/ingest/v2/batches"
const SUMMARY_PATH = rx"\A/api/v1/hosts/(h_[0-9a-f]{32})/history\z"
const WINDOW_NUMBER = rx"\A[0-9]{1,15}\z"
type SummaryQuery = {host_id: Str, range: history.Range, with_devices: Bool, invalid_window: Bool, invalid_kind: Bool, invalid_volume: Bool}
const HOST_TOKEN = rx"\ABearer nft_[A-Za-z0-9_-]{43}\z"
type Handled = {response: transport.Response, work: Result[operation.Work, Error]?}
type HostMatch = {present: Int}
enum ProblemCode: Str { InvalidRequest = "invalid_request", Unauthorized = "unauthorized", UnknownVersion = "unknown_version", InvalidFrame = "invalid_frame", InvalidBatch = "invalid_batch", RateLimited = "rate_limited", NotFound = "not_found", Internal = "internal", TooLarge = "too_large" }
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

proc ingest(request: transport.Request, database: Path, now_ms: Int, tally: SqliteDb, content: IngestBody, input_bytes: Int) -> Result[Handled, Error] {
  let work: Result[operation.Work, Error] = Ok(operation.empty(input_bytes))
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

pure summary_query(request: transport.Request) -> SummaryQuery? {
  return null when request.method != "GET"
  let target = request.target.split("?")
  return null when target.len() > 2
  let parts = SUMMARY_PATH.captures(target[0])
  return null when parts.is_empty()
  var range_value = null
  var kind = null
  var kinds = null
  var volume = null
  var from = null
  var to = null
  if target.len() == 2 {
    for item in target[1].split("&") {
      continue when item == ""
      let pair = item.split("=")
      guard let key = pair[0].percent_decode(plus_as_space: true) else { return null }
      guard let value = pair[1..].join("=").percent_decode(plus_as_space: true) else { return null }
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
      } else { return null }
    }
  }
  let has_window = from != null or to != null
  var invalid_window = false
  if has_window {
    if range_value != null or from == null or to == null {
      invalid_window = true
    } else if !WINDOW_NUMBER.matches(from) or !WINDOW_NUMBER.matches(to) {
      invalid_window = true
    } else {
      let first = from as Int
      let last = to as Int
      if first >= last or last - first > 2592000000 { invalid_window = true } else { return null }
    }
  }
  if invalid_window { return SummaryQuery(host_id: parts[1], range: .Hour, with_devices: false, invalid_window: true, invalid_kind: false, invalid_volume: false) }
  guard let range = (range_value ?? "1h").require(history.Range) else { return null }
  let invalid_kind = kinds != null and kind != null
  let invalid_volume = volume != null and kinds == null and (kind == null or kind == "summary")
  let with_devices = kinds == "summary,disks,nets,filesystems" and volume == null
  return null when !with_devices and !invalid_kind and !invalid_volume and (kinds != null or (kind != null and kind != "summary"))
  {host_id: parts[1], range, with_devices, invalid_window: false, invalid_kind, invalid_volume}
}

proc query(request: transport.Request, database: Path, secret: Str, now_ms: Int) -> Result[Handled, Error] {
  guard gateway.authorized(request, secret) else {
    return Handled(response: problem(401, .Unauthorized, "gateway identity is required")?, work: null)
  }
  guard let selected = summary_query(request) else {
    return Handled(response: problem(404, .NotFound, "unsupported receiver route")?, work: null)
  }
  if selected.invalid_window { return Handled(response: problem(400, .InvalidRequest, "range, from and to, or kind is not supported")?, work: null) }
  let hosts = with db = sqlite.open(database, mode: .ReadOnly)? {
    sqlite.rows(db, "SELECT 1 AS present FROM hosts WHERE host_id = ?", [selected.host_id])?.require(List[HostMatch])?
  }?
  guard !hosts.is_empty() else { return Handled(problem(404, .NotFound, "host not found")?, null) }
  if selected.invalid_kind { return Handled(response: problem(400, .InvalidRequest, "kind and kinds cannot be combined")?, work: null) }
  if selected.invalid_volume { return Handled(response: problem(400, .InvalidRequest, "volume must be 1 and requires kinds")?, work: null) }
  let frame = history.summary(database, selected.host_id, now_ms, range: selected.range, with_devices: selected.with_devices)?
  Handled(response: transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.history.v1", body: frame), work: null)
}

## Handles one synthetic request. The test owns the socket and disposable database.
export proc serve(connection: TcpConnection, database: Path, gateway_secret: Str, now_ms: Int) -> Result[Unit, Error] {
  let observed = serve_observed(connection, database, gateway_secret, now_ms)?
  observed.delivery?
}

## Handles a request and returns its host.ingest work when classification succeeds.
export proc serve_observed(connection: TcpConnection, database: Path, gateway_secret: Str, now_ms: Int) -> Result[Observed, Error] {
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
    let result = query(request?, database, gateway_secret, now_ms)
    if result is Err(_) {
      Handled(response: problem(500, .Internal, "internal error")?, work: null)
    } else { result? }
  }
  let delivery = transport.respond(connection, handled.response)
  Observed(work: handled.work, summary: null, delivery:)
}
