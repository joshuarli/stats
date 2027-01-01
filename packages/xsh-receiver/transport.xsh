##! Bounded HTTP transport for local receiver requests.

## A single HTTP request with its raw body.
export type Request = {method: Str, target: Str, authorization: Str?, content_type: Str?, encoding: Str?, gateway_secret: Str?, tailnet_identity: Str?, body: Bytes}
## An HTTP response with its raw body.
export type Response = {status: Int, media: Str, body: Bytes, retry_after_seconds: Int?}

## A request whose declared body exceeds the receiver limit.
export error TransportError = BodyTooLarge

const MAX_HEAD = 16384
const MAX_BODY = 65536
const DEADLINE_NS = 5000000000

proc receive(connection: TcpConnection, limit: Int, started: Int) -> Result[Bytes] {
  let remaining = DEADLINE_NS - (time.monotonic()? - started)
  fail "request timed out" when remaining <= 0
  connection.recv(limit, timeout: time.millis((remaining + 999999) / 1000000))
}

## Reads one bounded HTTP/1.1 request before the deadline.
export proc read_request(connection: TcpConnection) -> Result[Request, Error] {
  let started = time.monotonic()?
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    fail "request head too large" when buffer.len() >= MAX_HEAD
    let chunk = receive(connection, MAX_HEAD - buffer.len(), started)?
    fail "incomplete request head" when chunk.len() == 0
    buffer = bytes.concat([buffer, chunk])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { fail "incomplete request head" }
  fail "HTTP/1.1 required" when parsed.version != "HTTP/1.1"
  var length: Int? = null
  var authorization: Str? = null
  var content_type: Str? = null
  var encoding: Str? = null
  var gateway_secret: Str? = null
  var tailnet_identity: Str? = null
  var host = false
  for header in parsed.headers {
    let name = header.name.lower()
    if name == "transfer-encoding" {
      fail "transfer encoding unsupported"
    } else if name == "content-length" {
      fail "duplicate content length" when length != null
      fail "invalid content length" when header.value == "" or header.value.delete("0123456789") != ""
      var n = 0
      for i in range(header.value.count_chars()) {
        n = (n * 10) + (header.value[i..i + 1].parse_int()?)
        return Err(TransportError.BodyTooLarge("request body too large")) when n > MAX_BODY
      }
      length = n
    } else if name == "authorization" {
      fail "duplicate authorization" when authorization != null
      authorization = header.value
    } else if name == "content-type" {
      fail "duplicate content type" when content_type != null
      content_type = header.value
    } else if name == "content-encoding" {
      fail "duplicate content encoding" when encoding != null
      encoding = header.value
    } else if name == "stats-gateway-secret" {
      fail "duplicate gateway secret" when gateway_secret != null
      gateway_secret = header.value
    } else if name == "stats-tailnet-identity" {
      fail "duplicate tailnet identity" when tailnet_identity != null
      tailnet_identity = header.value
    } else if name == "host" {
      fail "invalid host" when host or header.value == ""
      host = true
    }
  }
  fail "missing host" when !host
  let size = length ?? 0
  let initial = buffer[parsed.consumed..]
  fail "unexpected bytes after body" when initial.len() > size
  var chunks = [initial]
  var received = initial.len()
  while received < size {
    let chunk = receive(connection, size - received, started)?
    fail "incomplete request body" when chunk.len() == 0
    chunks += [chunk]
    received += chunk.len()
  }
  let body = bytes.concat(chunks)
  Ok(Request(method: parsed.method, target: parsed.target, authorization: authorization, content_type: content_type, encoding: encoding, gateway_secret: gateway_secret, tailnet_identity: tailnet_identity, body: body))
}

## Sends a response with an explicit body length and close header.
export proc respond(connection: TcpConnection, response: Response) -> Result[Unit, Error] {
  fail "invalid response status" when response.status < 100 or response.status > 599
  fail "invalid response media" when response.media == "" or response.media.delete("\r\n") != response.media
  let retry_header = if let delay = response.retry_after_seconds {
    fail "invalid retry delay" when delay < 0
    f"Retry-After: {delay}\r\n"
  } else { "" }
  let length = response.body.len()
  let head = f"HTTP/1.1 {response.status} Response\r\nContent-Type: {response.media}\r\nContent-Length: {length}\r\n{retry_header}Connection: close\r\n\r\n"
  connection.send(bytes.concat([bytes.from_text(head), response.body]), timeout: 5s)
}
