##! Bounded HTTP transport for local receiver requests.

## A single HTTP request with its raw body.
export type Request = {method: Str, target: Str, authorization: Str?, content_type: Str?, encoding: Str?, gateway_secret: Str?, tailnet_identity: Str?, body: Bytes, origin: Str? = null, request_origin: Str = "", sec_fetch_site: Str? = null, if_none_match: Str? = null, accept_encoding: Str? = null, content_length: Int? = null}
## An HTTP response with its raw body.
export type Response = {status: Int, media: Str, body: Bytes, retry_after_seconds: Int?, cache_control: Str? = null, etag: Str? = null}

## A request whose decoded body exceeds the receiver limit.
export error TransportError = BodyTooLarge

const MAX_HEAD = 16384
const MAX_BODY = 65536
const DEADLINE_NS = 5000000000
# Chunk extensions are tokens or quoted strings, including HTTP obs-text bytes.
const CHUNK_LINE = rx"""\A[0-9A-Fa-f]+([ \t]*;[ \t]*[!#$%&'*+.^_`|~0-9A-Za-z-]+([ \t]*=[ \t]*([!#$%&'*+.^_`|~0-9A-Za-z-]+|"([\t\x20-\x21\x23-\x5b\x5d-\x7e\x{80}-\x{10ffff}]|\\[\t\x20-\x7e\x{80}-\x{10ffff}])*"))?)*\z"""

type Line = {value: Bytes, rest: Bytes}

## Weak and strong opaque tag comparison for If-None-Match.
export pure etag_matches(header: Str?, etag: Str) -> Bool {
  guard let raw = header else { return false }
  for candidate in raw.split(",") {
    let trimmed = candidate.trim()
    if trimmed == "*" { return true }
    let tag = if trimmed.starts_with("W/") { trimmed[2..] } else { trimmed }
    if tag == etag { return true }
  }
  false
}

pure valid_host(text: Str) -> Bool {
  if text == "" { return false }
  for i in range(text.count_chars()) {
    let ch = text[i..i + 1]
    let ok = rx"\A[A-Za-z0-9]\z".matches(ch) or ch in ".:[]-"
    if !ok { return false }
  }
  true
}

proc read_line(connection: TcpConnection, initial: Bytes, budget: Int, started: Int) -> Result[Line] {
  var buffer = initial
  while true {
    if let end = buffer.find(b"\r\n") {
      fail "chunk metadata too large" when end + 2 > budget
      return Ok(Line(value: buffer[..end], rest: buffer[end + 2..]))
    }
    fail "chunk metadata too large" when buffer.len() >= budget
    let part = receive(connection, budget - buffer.len(), started)?
    fail "incomplete chunk metadata" when part.is_empty()
    buffer = bytes.concat([buffer, part])
  }
}

proc read_chunked(connection: TcpConnection, initial: Bytes, started: Int) -> Result[Bytes, Error] {
  var buffer = initial
  var metadata = 0
  var size = 0
  let parts: List[Bytes] = collect {
    while true {
      let line = read_line(connection, buffer, MAX_HEAD - metadata, started)?
      metadata += line.value.len() + 2
      buffer = line.rest
      let text = line.value.decode_lossy()
      fail "invalid chunk size or extension" unless CHUNK_LINE.matches(text)
      let digits = text.split(";")[0].trim().lower()
      var count = 0
      for i in range(digits.count_chars()) {
        guard let digit = "0123456789abcdef".find(digits[i..i + 1]) else { fail "invalid chunk size" }
        count = count * 16 + digit
        return Err(TransportError.BodyTooLarge("request body too large")) when count > MAX_BODY - size
      }
      break when count == 0
      var remaining = count
      while remaining > 0 {
        if buffer.is_empty() {
          buffer = receive(connection, remaining, started)?
          fail "incomplete chunk data" when buffer.is_empty()
        }
        let take = if buffer.len() < remaining { buffer.len() } else { remaining }
        yield buffer[..take]
        buffer = buffer[take..]
        remaining -= take
      }
      while buffer.len() < 2 {
        let part = receive(connection, 2 - buffer.len(), started)?
        fail "incomplete chunk delimiter" when part.is_empty()
        buffer = bytes.concat([buffer, part])
      }
      fail "invalid chunk delimiter" when buffer[..2] != b"\r\n"
      size += count
      metadata += 2
      fail "chunk metadata too large" when metadata > MAX_HEAD
      buffer = buffer[2..]
    }
  }
  # Parse trailer fields with the same strict HTTP parser as request headers.
  var trailer = b"GET / HTTP/1.1\r\n"
  while true {
    let line = read_line(connection, buffer, MAX_HEAD - metadata, started)?
    metadata += line.value.len() + 2
    buffer = line.rest
    trailer = bytes.concat([trailer, line.value, b"\r\n"])
    break when line.value.is_empty()
  }
  guard let parsed = net.parse_request_head(trailer)? else { fail "incomplete trailers" }
  for header in parsed.headers {
    let name = header.name.lower()
    fail "forbidden trailer" when name in ["transfer-encoding", "content-length", "host", "authorization", "content-type", "content-encoding", "stats-gateway-secret", "stats-tailnet-identity", "trailer"]
  }
  fail "unexpected bytes after body" unless buffer.is_empty()
  Ok(bytes.concat(parts))
}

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
    fail "incomplete request head" when chunk.is_empty()
    buffer = bytes.concat([buffer, chunk])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { fail "incomplete request head" }
  fail "HTTP/1.1 required" when parsed.version != "HTTP/1.1"
  var length = null
  var transfer = false
  var authorization = null
  var content_type = null
  var encoding = null
  var gateway_secret = null
  var tailnet_identity = null
  var host = false
  var host_value = ""
  var forwarded_proto = "http"
  var origin = null
  var sec_fetch_site = null
  var if_none_match = null
  var accept_encoding = null
  for header in parsed.headers {
    let name = header.name.lower()
    if name == "transfer-encoding" {
      fail "duplicate transfer encoding" when transfer
      fail "transfer encoding unsupported" when header.value.lower() != "chunked"
      transfer = true
    } else if name == "content-length" {
      fail "duplicate content length" when length != null
      fail "invalid content length" when header.value == "" or header.value.delete("0123456789") != ""
      var n = 0
      for i in range(header.value.count_chars()) {
        if n <= MAX_BODY { n = n * 10 + header.value[i..i + 1] as Int }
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
      host_value = header.value
    } else if name == "origin" {
      if origin == null { origin = header.value }
    } else if name == "sec-fetch-site" {
      if sec_fetch_site == null { sec_fetch_site = header.value }
    } else if name == "if-none-match" {
      if if_none_match == null { if_none_match = header.value }
    } else if name == "accept-encoding" {
      if accept_encoding == null { accept_encoding = header.value }
    } else if name == "x-forwarded-proto" {
      forwarded_proto = header.value
    }
  }
  fail "missing host" when !host
  fail "ambiguous request framing" when transfer and length != null
  let size = length ?? 0
  return Err(TransportError.BodyTooLarge("request body too large")) when size > MAX_BODY
  let initial = buffer[parsed.consumed..]
  let body = if transfer {
    read_chunked(connection, initial, started)?
  } else {
    fail "unexpected bytes after body" when initial.len() > size
    var chunks = [initial]
    var received = initial.len()
    while received < size {
      let chunk = receive(connection, size - received, started)?
      fail "incomplete request body" when chunk.is_empty()
      chunks += [chunk]
      received += chunk.len()
    }
    bytes.concat(chunks)
  }
  let request_origin = if valid_host(host_value) { if forwarded_proto == "https" { "https://" + host_value } else { "http://" + host_value } } else { "http://stats.internal" }
  Ok(Request(method: parsed.method, target: parsed.target, authorization:, content_type:, encoding:, gateway_secret:, tailnet_identity:, body:, origin:, request_origin:, sec_fetch_site:, if_none_match:, accept_encoding:, content_length: length))
}

## Sends a response with an explicit body length and close header.
export proc respond(connection: TcpConnection, response: Response) -> Result[Unit, Error] {
  fail "invalid response status" when response.status < 100 or response.status > 599
  fail "invalid response media" when response.media.delete("\r\n") != response.media
  let retry_header = if let delay = response.retry_after_seconds {
    fail "invalid retry delay" when delay < 0
    f"Retry-After: {delay}\r\n"
  } else { "" }
  let etag_header = if let value = response.etag {
    fail "invalid etag" when value == "" or value.delete("\r\n") != value
    f"ETag: {value}\r\n"
  } else { "" }
  let length = response.body.len()
  let cache = if let value = response.cache_control {
    fail "invalid cache control" when value == "" or value.delete("\r\n") != value
    f"Cache-Control: {value}\r\n"
  } else if response.status == 503 and response.retry_after_seconds != null { "Cache-Control: no-store\r\n" } else { "" }
  let media_header = if response.media == "" { "" } else { f"Content-Type: {response.media}\r\n" }
  let head = f"HTTP/1.1 {response.status} Response\r\n{media_header}Content-Length: {length}\r\n{retry_header}{etag_header}{cache}Connection: close\r\n\r\n"
  connection.send(bytes.concat([bytes.from_text(head), response.body]), timeout: 5s)
}
