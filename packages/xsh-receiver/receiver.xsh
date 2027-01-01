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
const HOSTS = "/api/v1/hosts/"
const SUMMARY = "/history?range=1h&kind=summary"
const HOST_TOKEN = rx"\ABearer nft_[A-Za-z0-9_-]{43}\z"
const HOST_ID = rx"\Ah_[0-9a-f]{32}\z"
type Handled = {response: transport.Response, work: Result[operation.Work, Error]?}
enum ProblemCode: Str { InvalidRequest = "invalid_request", Unauthorized = "unauthorized", UnknownVersion = "unknown_version", InvalidFrame = "invalid_frame", InvalidBatch = "invalid_batch", RateLimited = "rate_limited", NotFound = "not_found", Internal = "internal", TooLarge = "too_large" }
## Classified ingest work or its failure, alongside response delivery.
export type Observed = {work: Result[operation.Work, Error]?, summary: operation.Summary?, delivery: Result[Unit, Error]}

pure problem(status: Int, code: ProblemCode, message: Str, retry_after_seconds: Int? = null) -> Result[transport.Response, Error] {
  let body = json.encode({error: {code, message}})?
  Ok(transport.Response(status:, retry_after_seconds:, media: "application/json", body: bytes.from_text(body)))
}

proc ingest(request: transport.Request, database: Path, now_ms: Int, tally: SqliteDb?) -> Result[Handled, Error] {
  let media = (request.content_type ?? "").split(";")[0].trim().lower()
  let encoding = (request.encoding ?? "identity").trim().lower()
  let input_bytes = if request.method == "POST" and media == "application/vnd.stats.ingest.v2" and encoding == "identity" { request.body.len() } else { 0 }
  let work: Result[operation.Work, Error] = Ok(operation.empty(input_bytes))
  guard request.method == "POST" else { return Handled(response: problem(405, .InvalidRequest, "POST required")?, work:) }
  let header = request.authorization ?? ""
  if !HOST_TOKEN.matches(header) { return Handled(response: problem(401, .Unauthorized, "a host bearer token is required")?, work:) }
  if media != "application/vnd.stats.ingest.v2" {
    return Handled(response: problem(415, .InvalidRequest, "application/vnd.stats.ingest.v2 required")?, work:)
  }
  if encoding != "identity" {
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

proc handle(request: transport.Request, database: Path, secret: Str, now_ms: Int, tally: SqliteDb?) -> Result[Handled, Error] {
  return ingest(request, database, now_ms, tally) when request.target == INGEST
  if !gateway.authorized(request, secret) {
    return Handled(response: problem(401, .Unauthorized, "gateway identity is required")?, work: null)
  }
  if request.method == "GET" and request.target.starts_with(HOSTS) and request.target.ends_with(SUMMARY) {
    let host_id = request.target[HOSTS.byte_len()..request.target.byte_len() - SUMMARY.byte_len()]
    if HOST_ID.matches(host_id) {
      let frame = history.summary(database, host_id, now_ms)?
      return Handled(response: transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.history.v1", body: frame), work: null)
    }
  }
  Handled(response: problem(404, .NotFound, "unsupported receiver route")?, work: null)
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
      let result = handle(request?, database, gateway_secret, now_ms, tally)
      let handled = if let Err(error) = result {
        let work: Result[operation.Work, Error]? = Err(error)
        Handled(response: problem(500, .Internal, "receiver failed")?, work:)
      } else { result? }
      let media = (request?.content_type ?? "").split(";")[0].trim().lower()
      let encoding = (request?.encoding ?? "identity").trim().lower()
      let input_bytes = if request?.method == "POST" and media == "application/vnd.stats.ingest.v2" and encoding == "identity" { request?.body.len() } else { 0 }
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
    let result = handle(request?, database, gateway_secret, now_ms, null)
    if result is Err(_) {
      Handled(response: problem(500, .Internal, "receiver failed")?, work: null)
    } else { result? }
  }
  let delivery = transport.respond(connection, handled.response)
  Observed(work: handled.work, summary: null, delivery:)
}
