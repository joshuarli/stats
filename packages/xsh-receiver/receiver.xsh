##! One request on a disposable loopback connection backed by a Stats fixture.
use frame_error
use gateway
use history
use storage
use system_record
use transport
use wire

const INGEST = "/ingest/v2/batches"
const HOSTS = "/api/v1/hosts/"
const SUMMARY = "/history?range=1h&kind=summary"
const HOST_TOKEN = rx"\ABearer nft_[A-Za-z0-9_-]{43}\z"
const HOST_ID = rx"\Ah_[0-9a-f]{32}\z"

pure problem(status: Int, code: Str, message: Str, retry_after_seconds: Int? = null) -> Result[transport.Response, Error] {
  let body = json.encode({error: {code, message}})?
  Ok(transport.Response(status:, retry_after_seconds:, media: "application/json", body: bytes.from_text(body)))
}

proc ingest(request: transport.Request, database: Path, now_ms: Int) -> Result[transport.Response, Error] {
  guard request.method == "POST" else { return problem(405, "invalid_request", "POST required") }
  let header = request.authorization ?? ""
  if !HOST_TOKEN.matches(header) { return problem(401, "unauthorized", "a host bearer token is required") }
  let media = (request.content_type ?? "").split(";")[0].trim().lower()
  if media != "application/vnd.stats.ingest.v2" {
    return problem(415, "invalid_request", "application/vnd.stats.ingest.v2 required")
  }
  if (request.encoding ?? "identity").trim().lower() != "identity" {
    return problem(415, "invalid_request", "content encodings are not accepted")
  }
  let batch = match wire.decode(request.body) {
    Ok(value) => value
    Err(frame_error.FrameError.UnknownVersion {message, ..}) => { return problem(400, "unknown_version", message) }
    Err(frame_error.FrameError.InvalidFrame {message, ..}) => { return problem(400, "invalid_frame", message) }
    Err(frame_error.FrameError.InvalidBatch {message, ..}) => { return problem(400, "invalid_batch", message) }
    Err(system_record.SystemError.InvalidBatch {..}) => { return problem(400, "invalid_batch", "invalid system data") }
    Err(_) => { return problem(400, "invalid_frame", "invalid or unsupported STB2 frame") }
  }
  let result = storage.ingest(database, header[7..], batch, now_ms)
  if result is Err(storage.StorageError.Unauthorized {..}) {
    return problem(401, "unauthorized", "host credential rejected")
  }
  if result is Err(storage.StorageError.RateLimited {..}) {
    return problem(429, "rate_limited", "host request rate exceeded", retry_after_seconds: 60)
  }
  let outcome = result?
  if outcome.accepted + outcome.duplicates == 0 {
    let code = outcome.rejected[0].code
    let body = json.encode({error: {code, message: "no samples were accepted"}, rejected: outcome.rejected})?
    return Ok(transport.Response(status: 400, retry_after_seconds: null, media: "application/json", body: bytes.from_text(body)))
  }
  let body = wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
  Ok(transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.ingest-ack.v2", body:))
}

proc handle(request: transport.Request, database: Path, secret: Str, now_ms: Int) -> Result[transport.Response, Error] {
  return ingest(request, database, now_ms) when request.target == INGEST
  if !gateway.authorized(request, secret) {
    return problem(401, "unauthorized", "gateway identity is required")
  }
  if request.method == "GET" and request.target.starts_with(HOSTS) and request.target.ends_with(SUMMARY) {
    let host_id = request.target[HOSTS.byte_len()..request.target.byte_len() - SUMMARY.byte_len()]
    if HOST_ID.matches(host_id) {
      let frame = history.summary(database, host_id, now_ms)?
      return Ok(transport.Response(status: 200, retry_after_seconds: null, media: "application/vnd.stats.history.v1", body: frame))
    }
  }
  problem(404, "not_found", "unsupported receiver route")
}

## Handles one synthetic request. The test owns the socket and disposable database.
export proc serve(connection: TcpConnection, database: Path, gateway_secret: Str, now_ms: Int) -> Result[Unit, Error] {
  let request = transport.read_request(connection)
  let response = if request is Err(transport.TransportError.BodyTooLarge {..}) {
    problem(413, "too_large", "batch exceeds the body cap")?
  } else if request is Err(_) {
    problem(400, "invalid_request", "invalid request framing")?
  } else {
    let result = handle(request?, database, gateway_secret, now_ms)
    if result is Err(_) { problem(500, "internal", "receiver failed")? } else { result? }
  }
  transport.respond(connection, response)
}
