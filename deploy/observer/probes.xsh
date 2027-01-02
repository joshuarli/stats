##! Live observer probes: status checks and pinned content downloads.

use health
use targets

const CONTENT_TIMEOUT = 120s
const BODY_CAP = 16777216
const MAX_HEAD = 65536
const INT_MAX = 9223372036854775807

type Header = {name: Str, value: Str}
type HeadReply = {status: Int, headers: List[Header], rest: Bytes}
type OkReply = {ok: Bool}
error ProbeError = Failed(code: Str)

pure content_fail(code: Str) -> Error { ProbeError.Failed(code: code) }

pure probe_code(problem: Error) -> Str {
  match problem {
    ProbeError.Failed {code} => code,
    else => "ECONNRESET",
  }
}

pure net_error_name(problem: Error) -> Str {
  match problem {
    NetError.Dns {..} => "ENOTFOUND",
    NetError.Connect {..} => "ECONNREFUSED",
    NetError.ConnectTimeout {..} => "ETIMEDOUT",
    NetError.Timeout {..} => "ETIMEDOUT",
    NetError.Tls {..} => "EPROTO",
    NetError.Certificate {..} => "DEPTH_ZERO_SELF_SIGNED_CERT",
    NetError.TrustStore {..} => "DEPTH_ZERO_SELF_SIGNED_CERT",
    NetError.EmptyReply {..} => "ECONNRESET",
    NetError.Io {..} => "ECONNRESET",
    else => "ECONNRESET",
  }
}

proc started_ns() -> Int {
  match time.monotonic() {
    Ok(value) => value,
    Err(_) => 0,
  }
}

proc elapsed_ms(start_ns: Int) -> Int {
  let now = started_ns()
  let delta = if now > start_ns { now - start_ns } else { 0 }
  (delta + 500000) / 1000000
}

## Probe a URL once; a 2xx status succeeds without reading its body or following redirects.
export proc http_check(url: Str, timeout = 15s) -> Result[OkReply, Error] {
  let opened = net.open({url: url, method: "GET", redirects: 0, redirect_limit: "return", timeout: timeout})
  if opened is Err(_) { return Ok(OkReply(ok: false)) }
  let response = opened?
  let status = response.status
  let _ = response.close()
  Ok(OkReply(ok: status >= 200 and status < 300))
}

## Probe a TCP address once, closing the connection immediately after a successful connect.
export proc tcp_check(host: Str, port: Int, timeout = 10s) -> Result[OkReply, Error] {
  if port < 1 or port > 65535 or timeout <= 0s { return Ok(OkReply(ok: false)) }
  let connected = net.connect(host, port, timeout: timeout)
  if connected is Err(_) { return Ok(OkReply(ok: false)) }
  let socket = connected?
  let _ = socket.close()
  Ok(OkReply(ok: true))
}

proc recv_some(connection: TcpConnection, max_bytes: Int, timeout: Duration) -> Result[Bytes, ProbeError] {
  match connection.recv(max_bytes, timeout: timeout) {
    Ok(value) => Ok(value),
    Err(NetError.Timeout {..}) => Err(ProbeError.Failed(code: "ETIMEDOUT")),
    Err(NetError.Io {..}) => Err(ProbeError.Failed(code: "ECONNRESET")),
    Err(NetError.EmptyReply {..}) => Err(ProbeError.Failed(code: "ECONNRESET")),
    Err(_) => Err(ProbeError.Failed(code: "ECONNRESET")),
  }
}

pure parse_status(token: Str) -> Result[Int, ProbeError] {
  if token.byte_len() != 3 or token.delete("0123456789") != "" {
    return Err(ProbeError.Failed(code: "HPE_INVALID_CONSTANT"))
  }
  match token.parse_int() {
    Ok(value) => Ok(value),
    Err(_) => Err(ProbeError.Failed(code: "HPE_INVALID_CONSTANT")),
  }
}

proc read_head(connection: TcpConnection, timeout: Duration) -> Result[HeadReply, ProbeError] {
  var buffer = b""
  loop {
    if let end = buffer.find(b"\r\n\r\n") {
      let block = buffer[..end]
      let rest = buffer[end + 4..]
      let head = block.decode_lossy().split("\r\n")
      if head.is_empty() { return Err(ProbeError.Failed(code: "HPE_INVALID_CONSTANT")) }
      let first = head[0].split(" ")
      if first.len() < 2 or !first[0].starts_with("HTTP/1.") {
        return Err(ProbeError.Failed(code: "HPE_INVALID_CONSTANT"))
      }
      let status = match parse_status(first[1]) {
        Ok(value) => value,
        Err(problem) => { return Err(problem) },
      }
      if status >= 100 and status < 200 {
        buffer = rest
        continue
      }
      var headers: List[Header] = []
      for index in range(1, head.len()) {
        let line = head[index]
        guard let colon = line.find(":") else { continue }
        headers += [Header(name: line[..colon].trim().lower(), value: line[colon + 1..].trim())]
      }
      return Ok(HeadReply(status: status, headers: headers, rest: rest))
    }
    if buffer.len() > MAX_HEAD { return Err(ProbeError.Failed(code: "HPE_HEADER_OVERFLOW")) }
    let part = match recv_some(connection, 8192, timeout) {
      Ok(value) => value,
      Err(problem) => { return Err(problem) },
    }
    if part.is_empty() { return Err(ProbeError.Failed(code: "ECONNRESET")) }
    buffer = bytes.concat([buffer, part])
  }
  Err(ProbeError.Failed(code: "ECONNRESET"))
}

pure header_value(headers: List[Header], name: Str) -> Str? {
  for header in headers {
    if header.name == name { return header.value }
  }
  null
}

pure parse_content_length(text: Str) -> Result[Int, ProbeError] {
  let trimmed = text.trim()
  if trimmed == "" or trimmed.delete("0123456789") != "" {
    return Err(ProbeError.Failed(code: "HPE_INVALID_CONTENT_LENGTH"))
  }
  var value = 0
  for char in trimmed {
    let found = "0123456789".find(char)
    guard let digit = found else { return Err(ProbeError.Failed(code: "HPE_INVALID_CONTENT_LENGTH")) }
    if value > (INT_MAX - digit) / 10 {
      return Err(ProbeError.Failed(code: "HPE_INVALID_CONTENT_LENGTH"))
    }
    value = value * 10 + digit
  }
  Ok(value)
}

pure parse_chunk_size(line: Bytes) -> Result[Int, ProbeError] {
  let parts = line.decode_lossy().split(";")
  let text = parts[0].trim().lower()
  if text.is_empty() { return Err(ProbeError.Failed(code: "HPE_INVALID_CHUNK_SIZE")) }
  var value = 0
  for char in text {
    let found = "0123456789abcdef".find(char)
    guard let digit = found else { return Err(ProbeError.Failed(code: "HPE_INVALID_CHUNK_SIZE")) }
    if value > (INT_MAX - digit) / 16 {
      return Err(ProbeError.Failed(code: "HPE_INVALID_CHUNK_SIZE"))
    }
    value = value * 16 + digit
  }
  Ok(value)
}

pure path_spelling(value: targets.ContentPath) -> Str {
  "direct"
}

proc request_failure(target: targets.ContentTarget, started: Int, code: Str) -> Result[Map[Any], Error] {
  let row: Map[Any] = {path: path_spelling(target.path), ms: elapsed_ms(started), ok: false, error: code}
  Ok(row)
}

proc failure_row(path: Str, started: Int, code: Str) -> Map[Any] {
  let row: Map[Any] = {path: path, ms: elapsed_ms(started), ok: false, error: code}
  row
}

proc content_failure(path: Str, started: Int, status: Int, ttfb_ms: Int, bytes: Int, code: Str) -> Map[Any] {
  let row: Map[Any] = {path: path, ms: elapsed_ms(started), ok: false, status: status, ttfbMs: ttfb_ms, bytes: bytes, error: code}
  row
}

proc write_chunk(handle: FsFile, offset: Int, chunk: Bytes) -> Result[Int, Error] {
  if chunk.is_empty() { return Ok(offset) }
  let _ = handle.write_at(offset as UInt, chunk)?
  Ok(offset + chunk.len())
}

proc content_check_inner(target: targets.ContentTarget, timeout: Duration, started: Int) -> Result[Map[Any], Error] {
  let path_out = path_spelling(target.path)
  let parsed = match net.parse_url(target.url) {
    Ok(value) => value,
    Err(_) => { return request_failure(target, started, "ERR_INVALID_URL") },
  }
  let scheme = parsed.scheme
  let host = parsed.host ?? ""
  let port = parsed.port ?? (if scheme == "https" { 443 } else { 80 })
  let path = parsed.path
  let query = parsed.query
  let target_path = if query == null { path } else { path + "?" + (query ?? "") }
  let connected = net.connect(target.resolve, port, timeout: timeout)
  if let Err(problem) = connected { return request_failure(target, started, net_error_name(problem)) }
  let connection = connected?
  defer { let _ = connection.close() }
  if scheme == "https" {
    let secured = connection.tls_connect(host, timeout: timeout)
    if let Err(problem) = secured { return request_failure(target, started, net_error_name(problem)) }
    secured?
  }
  let default_port = if scheme == "https" { 443 } else { 80 }
  let authority = if port == default_port { host } else { f"{host}:{port}" }
  let request = f"GET {target_path} HTTP/1.1\r\nHost: {authority}\r\nUser-Agent: stats-observer\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
  let sent = connection.send(bytes.from_text(request), timeout: timeout)
  if let Err(problem) = sent { return request_failure(target, started, net_error_name(problem)) }
  let head = match read_head(connection, timeout) {
    Ok(value) => value,
    Err(problem) => { return request_failure(target, started, probe_code(problem)) },
  }
  let ttfb = elapsed_ms(started)
  let status = head.status
  let headers = head.headers
  let content_length_text = header_value(headers, "content-length")
  let transfer = header_value(headers, "transfer-encoding")
  let etag = header_value(headers, "etag")
  var expected: Int? = null
  if content_length_text != null {
    let parsed_length = match parse_content_length(content_length_text ?? "") {
      Ok(value) => value,
      Err(problem) => { return request_failure(target, started, probe_code(problem)) },
    }
    expected = parsed_length
  }
  let chunked = transfer != null and "chunked" in (transfer ?? "").lower()
  let temp_result = with root = fs.tempdir()? {
    let body_path = root.host_path()? / "body"
    with handle = fs.open_file(body_path, create: true)? {
      var buffer = head.rest
      var bytes_read = 0
      var request_error: Str? = null
      var aborted = false
      if chunked {
        var done = false
        while !done and request_error == null and !aborted {
          while buffer.find(b"\r\n") == null and request_error == null and !aborted {
            if buffer.len() > MAX_HEAD { request_error = "HPE_INVALID_CHUNK_SIZE"; break }
            match recv_some(connection, 65536, timeout) {
              Ok(part) => { if part.is_empty() { aborted = true } else { buffer = bytes.concat([buffer, part]) } },
              Err(problem) => { request_error = probe_code(problem) },
            }
          }
          if request_error != null or aborted { break }
          let line_end = buffer.find(b"\r\n") ?? 0
          let size = match parse_chunk_size(buffer[..line_end]) {
            Ok(value) => value,
            Err(problem) => { request_error = probe_code(problem); break },
          }
          buffer = buffer[line_end + 2..]
          if size == 0 {
            while buffer.find(b"\r\n\r\n") == null and !buffer.starts_with(b"\r\n") and request_error == null and !aborted {
              if buffer.len() > MAX_HEAD { request_error = "HPE_INVALID_CHUNK_SIZE"; break }
              match recv_some(connection, 65536, timeout) {
                Ok(part) => { if part.is_empty() { aborted = true } else { buffer = bytes.concat([buffer, part]) } },
                Err(problem) => { request_error = probe_code(problem) },
              }
            }
            done = true
            break
          }
          var left = size
          while left > 0 and request_error == null and !aborted {
            if buffer.is_empty() {
              match recv_some(connection, 65536, timeout) {
                Ok(part) => { if part.is_empty() { aborted = true } else { buffer = part } },
                Err(problem) => { request_error = probe_code(problem) },
              }
              if request_error != null or aborted { break }
            }
            let take = if buffer.len() < left { buffer.len() } else { left }
            if bytes_read > BODY_CAP - take { request_error = "ERR_BODY_TOO_LARGE"; break }
            match write_chunk(handle, bytes_read, buffer[..take]) {
              Ok(next) => bytes_read = next,
              Err(_) => { request_error = "EIO"; break },
            }
            buffer = buffer[take..]
            left -= take
          }
          if request_error != null or aborted { break }
          while buffer.len() < 2 and request_error == null and !aborted {
            match recv_some(connection, 2 - buffer.len(), timeout) {
              Ok(part) => { if part.is_empty() { aborted = true } else { buffer = bytes.concat([buffer, part]) } },
              Err(problem) => { request_error = probe_code(problem) },
            }
          }
          if request_error != null or aborted { break }
          if buffer[..2] != b"\r\n" {
            request_error = "HPE_INVALID_CHUNK_SIZE"
            break
          }
          buffer = buffer[2..]
        }
      } else if expected != null {
        let length = expected ?? 0
        while bytes_read < length and request_error == null and !aborted {
          if buffer.is_empty() {
            match recv_some(connection, 65536, timeout) {
              Ok(part) => { if part.is_empty() { aborted = true } else { buffer = part } },
              Err(problem) => { request_error = probe_code(problem) },
            }
            if request_error != null or aborted { break }
          }
          let remaining = length - bytes_read
          let take = if buffer.len() < remaining { buffer.len() } else { remaining }
          if bytes_read > BODY_CAP - take { request_error = "ERR_BODY_TOO_LARGE"; break }
          match write_chunk(handle, bytes_read, buffer[..take]) {
            Ok(next) => bytes_read = next,
            Err(_) => { request_error = "EIO"; break },
          }
          buffer = buffer[take..]
        }
      } else {
        while request_error == null and !aborted {
          if !buffer.is_empty() {
            let take = buffer.len()
            if bytes_read > BODY_CAP - take { request_error = "ERR_BODY_TOO_LARGE"; break }
            match write_chunk(handle, bytes_read, buffer) {
              Ok(next) => bytes_read = next,
              Err(_) => { request_error = "EIO"; break },
            }
            buffer = b""
          }
          match recv_some(connection, 65536, timeout) {
            Ok(part) => { if part.is_empty() { break } else { buffer = part } },
            Err(problem) => { request_error = probe_code(problem) },
          }
        }
      }
      if request_error != null {
        failure_row(path_out, started, request_error ?? "ECONNRESET")
      } else if aborted {
        content_failure(path_out, started, status, ttfb, bytes_read, "aborted")
      } else {
        let digest = hash.sha256(body_path)?.hex()
        let digest_ok = target.sha256 == null or target.sha256 == digest
        let length_ok = expected == null or expected == bytes_read
        let finished = length_ok
        let good = status == 200 and finished and digest_ok
        var row: Map[Any] = {path: path_out, ms: elapsed_ms(started), ok: good, status: status, ttfbMs: ttfb, bytes: bytes_read, sha256: digest, complete: finished, digestOk: digest_ok}
        row["etag"] = etag
        row
      }
    }?
  }?
  Ok(temp_result)
}

## Probe one content target at its pinned IPv4 address, hashing the complete body.
export proc content_check(target: targets.ContentTarget, timeout = CONTENT_TIMEOUT) -> Result[Map[Any], Error] {
  let started = started_ns()
  match content_check_inner(target, timeout, started) {
    Ok(row) => Ok(row),
    Err(_) => request_failure(target, started, "EIO"),
  }
}

## Fetch and interpret a bounded Stats health response.
export proc health_check(url: Str) -> Result[health.HealthResult, Error] {
  let response = net.request({url: url, method: "GET", redirects: 0, redirect_limit: "return", timeout: 2s,
    max_body_bytes: 4096, truncate_body: true})
  if let Err(_) = response { return Ok(health.HealthResult(ok: false)) }
  let reply = response?
  if reply.truncated { return Ok(health.HealthResult(ok: false)) }
  var media: Str? = null
  for header in reply.headers {
    if header.name.lower() == "content-type" { media = header.value; break }
  }
  let body = reply.body.utf8() ?? null
  Ok(health.interpret(health.Response(status: reply.status, content_type: media, body: body)))
}
