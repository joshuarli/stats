##! Bounded HTTP/1.1 request reader and response writer for TCP and Unix sockets.

const MAX_HEAD = 16384
## Largest body a route accepts without raising its own limit.
export const MAX_BODY = 65536
# Larger declared lengths are only compared with a route limit, so parsing stops here.
const MAX_LENGTH = 1073741824
const DISCARD_BYTES = 1048576
const DISCARD_IDLE_NS = 250000000
const CHUNK_LINE = rx"""\A[0-9A-Fa-f]+([ \t]*;[ \t]*[!#$%&'*+.^_`|~0-9A-Za-z-]+([ \t]*=[ \t]*([!#$%&'*+.^_`|~0-9A-Za-z-]+|"([\t\x20-\x21\x23-\x5b\x5d-\x7e\x{80}-\x{10ffff}]|\\[\t\x20-\x7e\x{80}-\x{10ffff}])*"))?)*\z"""
const FORBIDDEN_TRAILERS = ["transfer-encoding", "content-length", "host", "authorization", "content-type", "content-encoding", "stats-gateway-secret", "stats-tailnet-identity", "tailscale-user-login", "trailer"]

## A connection accepted from either transport.
export type Wire = {tcp: TcpConnection?, fd: Int}
## One parsed HTTP request with its decoded body.
export type Request = {
  method: Str, target: Str, path: Str, query: Str?, origin: Str,
  headers: Map[Str], body: Bytes, too_large: Bool,
}
## One HTTP response header.
export type Header = {name: Str, value: Str}
## One HTTP response before serialization.
export type Response = {status: Int, media: Str?, body: Bytes, headers: List[Header]}

## A parsed head whose body is still unread.
export type Pending = {request: Request, initial: Bytes, chunked: Bool, length: Int}

type Line = {value: Bytes, rest: Bytes}
type Chunked = {body: Bytes, too_large: Bool}
type Target = {target: Str, path: Str, query: Str?, origin: Str}

## Build a response with no extra headers.
export pure response(status: Int, media: Str?, body: Bytes) -> Response {
  Response(status:, media:, body:, headers: [])
}

## Read one header value by lower-case name.
export pure header(request: Request, name: Str) -> Str? {
  if name in request.headers { request.headers.get(name) ?? null } else { null }
}

proc receive(wire: Wire, limit: Int, deadline: Int) -> Result[Bytes] {
  let remaining = deadline - time.monotonic()?
  fail "request timed out" when remaining <= 0
  let millis = (remaining + 999999) / 1000000
  let timeout = time.millis(if millis < 1 { 1 } else { millis })
  if let connection = wire.tcp {
    return connection.recv(limit, timeout: timeout)
  }
  let ready = unix.poll_fd(wire.fd, ["readable"], timeout_ms: if millis < 1 { 1 } else { millis })?
  fail "request timed out" when ready.is_empty()
  unix.read_fd(wire.fd, limit)
}

proc send_all(wire: Wire, data: Bytes, timeout_ms: Int) -> Result[Unit] {
  if let connection = wire.tcp {
    return connection.send(data, timeout: time.millis(timeout_ms))
  }
  let started = time.monotonic()?
  let deadline = started + timeout_ms * 1000000
  var offset = 0
  while offset < data.len() {
    let left_ns = deadline - time.monotonic()?
    fail "write timed out" when left_ns <= 0
    let remaining_ms = (left_ns + 999999) / 1000000
    let ready = unix.poll_fd(wire.fd, ["writable"], timeout_ms: remaining_ms)?
    fail "write timed out" when ready.is_empty()
    fail "write failed" when "error" in ready or "invalid" in ready
    let end = if data.len() - offset > 65536 { offset + 65536 } else { data.len() }
    let written = unix.write_fd(wire.fd, data[offset..end])?
    fail "write failed" when written <= 0
    offset += written
  }
  Ok(())
}

proc read_line(wire: Wire, initial: Bytes, budget: Int, deadline: Int) -> Result[Line] {
  var buffer = initial
  while true {
    if let end = buffer.find(b"\r\n") {
      fail "chunk metadata too large" when end + 2 > budget
      return Ok(Line(value: buffer[..end], rest: buffer[end + 2..]))
    }
    fail "chunk metadata too large" when buffer.len() >= budget
    let part = receive(wire, budget - buffer.len(), deadline)?
    fail "incomplete chunk metadata" when part.is_empty()
    buffer = bytes.concat([buffer, part])
  }
}

proc read_chunked(wire: Wire, initial: Bytes, limit: Int, deadline: Int) -> Result[Chunked] {
  var buffer = initial
  var metadata = 0
  var size = 0
  var parts: List[Bytes] = []
  var too_large = false
  while true {
    let line = read_line(wire, buffer, MAX_HEAD - metadata, deadline)?
    metadata += line.value.len() + 2
    buffer = line.rest
    let text = line.value.decode_lossy()
    fail "invalid chunk size or extension" unless CHUNK_LINE.matches(text)
    let digits = text.split(";")[0].trim().lower()
    var count = 0
    for i in range(digits.count_chars()) {
      guard let digit = "0123456789abcdef".find(digits[i..i + 1]) else { fail "invalid chunk size" }
      count = count * 16 + digit
      if count > limit - size {
        too_large = true
        break
      }
    }
    break when too_large
    break when count == 0
    var remaining = count
    while remaining > 0 {
      if buffer.is_empty() {
        buffer = receive(wire, remaining, deadline)?
        fail "incomplete chunk data" when buffer.is_empty()
      }
      let take = if buffer.len() < remaining { buffer.len() } else { remaining }
      parts += [buffer[..take]]
      buffer = buffer[take..]
      remaining -= take
    }
    while buffer.len() < 2 {
      let part = receive(wire, 2 - buffer.len(), deadline)?
      fail "incomplete chunk delimiter" when part.is_empty()
      buffer = bytes.concat([buffer, part])
    }
    fail "invalid chunk delimiter" when buffer[..2] != b"\r\n"
    size += count
    metadata += 2
    fail "chunk metadata too large" when metadata > MAX_HEAD
    buffer = buffer[2..]
  }
  if too_large { return Ok(Chunked(body: b"", too_large: true)) }
  var trailer = b"GET / HTTP/1.1\r\n"
  while true {
    let line = read_line(wire, buffer, MAX_HEAD - metadata, deadline)?
    metadata += line.value.len() + 2
    buffer = line.rest
    trailer = bytes.concat([trailer, line.value, b"\r\n"])
    break when line.value.is_empty()
  }
  guard let parsed = net.parse_request_head(trailer)? else { fail "incomplete trailers" }
  for item in parsed.headers {
    let name = item.name.lower()
    fail "forbidden trailer" when name in FORBIDDEN_TRAILERS
  }
  Ok(Chunked(body: bytes.concat(parts), too_large: false))
}

## Drop what the client is still sending: closing a socket with unread data resets it before the client reads the response.
export proc discard(wire: Wire, deadline: Int) -> Result[Unit, Error] {
  var remaining = DISCARD_BYTES
  while remaining > 0 {
    let idle = time.monotonic()? + DISCARD_IDLE_NS
    let chunk = receive(wire, 65536, if idle < deadline { idle } else { deadline }) ?? b""
    break when chunk.is_empty()
    remaining -= chunk.len()
  }
}

proc receive_body(wire: Wire, initial: Bytes, chunked: Bool, length: Int, limit: Int, deadline: Int) -> Result[Chunked] {
  if length > limit { return Ok(Chunked(body: b"", too_large: true)) }
  if chunked { return read_chunked(wire, initial, limit, deadline) }
  var chunks = [initial[..if initial.len() < length { initial.len() } else { length }]]
  var received = chunks[0].len()
  while received < length {
    let chunk = receive(wire, length - received, deadline)?
    fail "incomplete request body" when chunk.is_empty()
    chunks += [chunk]
    received += chunk.len()
  }
  Ok(Chunked(body: bytes.concat(chunks), too_large: false))
}

pure valid_host(host: Str) -> Bool {
  let allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.:-[]"
  return false when host == ""
  for character in host {
    guard allowed.find(character) != null else { return false }
  }
  true
}

pure origin_of(request_headers: Map[Str]) -> Str {
  let host = if "host" in request_headers { request_headers.get("host") ?? "" } else { "" }
  if !valid_host(host) { return "http://stats.internal" }
  let proto = if ("x-forwarded-proto" in request_headers) and (request_headers.get("x-forwarded-proto") ?? "") == "https" { "https" } else { "http" }
  f"{proto}://{host}"
}

proc parse_head(target: Str, base: Str) -> Result[Target] {
  let url = net.parse_url(target, base)?
  let path = url.path
  let query = url.query
  let normalized = if query == null { path } else { f"{path}?{query}" }
  Ok(Target(target: normalized, path: path, query: query, origin: url.origin ?? "null"))
}

## Read one bounded HTTP/1.1 request head; its first bytes have a shorter monotonic deadline.
export proc read_head(wire: Wire, first_deadline: Int, deadline: Int) -> Result[Pending, Error] {
  var buffer = b""
  var head = net.parse_request_head(buffer)?
  while head == null {
    fail "request head too large" when buffer.len() >= MAX_HEAD
    let chunk = receive(wire, MAX_HEAD - buffer.len(), if buffer.is_empty() { first_deadline } else { deadline })?
    fail "incomplete request head" when chunk.is_empty()
    buffer = bytes.concat([buffer, chunk])
    head = net.parse_request_head(buffer)?
  }
  guard let parsed = head else { fail "incomplete request head" }
  # The parser also splits lines at a bare LF, which a proxy can forward inside a header value.
  let unframed = buffer[..parsed.consumed].decode_lossy().replace("\r\n", with: "")
  fail "bare CR or LF in request head" when "\n" in unframed or "\r" in unframed
  fail "HTTP/1.1 required" when parsed.version != "HTTP/1.1"
  var length: Int? = null
  var transfer = false
  var host_present = false
  var headers: Map[Str] = {}
  for item in parsed.headers {
    let name = item.name.lower()
    let value = item.value
    if name in headers {
      if name in ["host", "transfer-encoding", "content-length", "authorization", "content-type", "content-encoding", "stats-gateway-secret", "stats-tailnet-identity", "tailscale-user-login"] {
        fail f"duplicate {name}"
      }
      headers[name] = (headers.get(name) ?? "") + ", " + value
    } else {
      headers[name] = value
    }
    if name == "transfer-encoding" {
      fail "transfer encoding unsupported" when value.lower() != "chunked"
      transfer = true
    } else if name == "content-length" {
      fail "invalid content length" when value == "" or value.delete("0123456789") != ""
      var n = 0
      for i in range(value.count_chars()) {
        if n <= MAX_LENGTH { n = n * 10 + value[i..i + 1] as Int }
      }
      length = n
    } else if name == "host" {
      fail "invalid host" when host_present or value == ""
      host_present = true
    }
  }
  fail "missing host" when !host_present
  fail "ambiguous request framing" when transfer and length != null
  let base = origin_of(headers)
  let parsed_target = parse_head(parsed.target, base)?
  let request = Request(method: parsed.method, target: parsed_target.target, path: parsed_target.path, query: parsed_target.query, origin: parsed_target.origin, headers:, body: b"", too_large: false)
  Ok(Pending(request:, initial: buffer[parsed.consumed..], chunked: transfer, length: length ?? 0))
}

## Read the body of a pending request, up to the limit its route allows.
export proc read_body(wire: Wire, pending: Pending, limit: Int, deadline: Int) -> Result[Request, Error] {
  let request = pending.request
  if request.method == "GET" or request.method == "HEAD" or (!pending.chunked and pending.length == 0) { return Ok(request) }
  let result = receive_body(wire, pending.initial, pending.chunked, pending.length, limit, deadline)?
  Ok({...request, body: result.body, too_large: result.too_large})
}

pure reason(status: Int) -> Str {
  match status {
    200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
    301 => "Moved Permanently", 302 => "Found", 304 => "Not Modified",
    400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
    405 => "Method Not Allowed", 408 => "Request Timeout", 409 => "Conflict", 410 => "Gone",
    413 => "Payload Too Large", 415 => "Unsupported Media Type", 429 => "Too Many Requests",
    500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway", 503 => "Service Unavailable",
    else => "Response",
  }
}

## Serialize a response; HEAD sends the headers of the body without its bytes.
export proc serialize(response: Response, method: Str) -> Result[Bytes, Error] {
  fail "invalid response status" when response.status < 100 or response.status > 599
  var head = f"HTTP/1.1 {response.status} {reason(response.status)}\r\n"
  if let media = response.media {
    fail "invalid response media" when media == "" or media.delete("\r\n") != media
    head += f"Content-Type: {media}\r\n"
  }
  for item in response.headers {
    fail "invalid response header" when item.name == "" or item.name.delete("\r\n:") != item.name or item.value.delete("\r\n") != item.value
    head += f"{item.name}: {item.value}\r\n"
  }
  let statusless = response.status == 204 or response.status == 304
  if !statusless { head += f"Content-Length: {response.body.len()}\r\n" }
  head += "Connection: close\r\n\r\n"
  if method == "HEAD" or statusless { return Ok(bytes.from_text(head)) }
  Ok(bytes.concat([bytes.from_text(head), response.body]))
}

## Write a serialized response with a bounded write timeout.
export proc write_response(wire: Wire, response: Response, method: Str) -> Result[Unit, Error] {
  let data = serialize(response, method)?
  send_all(wire, data, 5000)
}
