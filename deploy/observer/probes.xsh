##! Live observer probes: status checks and pinned content downloads.

use health
use targets

const CONTENT_TIMEOUT = 120s

type Header = {name: Str, value: Str}
type HeadReply = {status: Int, headers: List[Header], rest: Bytes}
type OkReply = {ok: Bool}

proc elapsed_ms(start_ns: Int) -> Result[Int, Error] {
  let now = time.monotonic()?
  let delta = if now > start_ns { now - start_ns } else { 0 }
  Ok((delta + 500000) / 1000000)
}

proc remaining(deadline_ns: Int) -> Result[Duration?, Error] {
  let left = deadline_ns - time.monotonic()?
  if left <= 0 { return Ok(null) }
  let ms = (left + 999999) / 1000000
  Ok(time.millis(ms))
}

pure net_error_name(problem: Error) -> Str {
  match problem {
    NetError.Dns {..} => "ENOTFOUND",
    NetError.Connect {..} => "ECONNREFUSED",
    NetError.ConnectTimeout {..} => "ETIMEDOUT",
    NetError.Timeout {..} => "ETIMEDOUT",
    NetError.Tls {..} => "ERR_SSL_WRONG_VERSION_NUMBER",
    NetError.Certificate {..} => "ERR_TLS_CERT_ALTNAME_INVALID",
    NetError.TrustStore {..} => "DEPTH_ZERO_SELF_SIGNED_CERT",
    NetError.EmptyReply {..} => "ECONNRESET",
    NetError.Io {..} => "ECONNRESET",
    else => "ECONNRESET",
  }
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

proc read_head(connection: TcpConnection, deadline_ns: Int) -> Result[HeadReply, Error] {
  var buffer = b""
  loop {
    if let end = buffer.find(b"\r\n\r\n") {
      let head = buffer[..end].decode_lossy().split("\r\n")
      let first = head[0].split(" ")
      guard first.len() >= 2 and first[0].starts_with("HTTP/1.") else { fail "invalid HTTP response" }
      guard let parsed_status = first[1].parse_int() else { fail "invalid HTTP status" }
      var headers: List[Header] = []
      for index in range(1, head.len()) {
        let line = head[index]
        guard let colon = line.find(":") else { continue }
        headers += [Header(name: line[..colon].trim().lower(), value: line[colon + 1..].trim())]
      }
      return Ok(HeadReply(status: parsed_status, headers: headers, rest: buffer[end + 4..]))
    }
    if buffer.len() > 65536 { fail "HTTP head too large" }
    let pause_opt = remaining(deadline_ns)?
    if pause_opt == null { fail "timed out" }
    let pause_dur = pause_opt ?? 1ms
    let part = connection.recv(8192, timeout: pause_dur)?
    if part.is_empty() { fail "aborted" }
    buffer = bytes.concat([buffer, part])
  }
  fail "incomplete HTTP head"
}

pure header_value(headers: List[Header], name: Str) -> Str? {
  for header in headers {
    if header.name == name { return header.value }
  }
  null
}

proc chunk_size(line: Bytes) -> Result[Int, Error] {
  let text = line.decode_lossy().split(";")[0].trim().lower()
  if text.is_empty() { fail "invalid chunk size" }
  var value = 0
  for char in text {
    guard let digit = "0123456789abcdef".find(char) else { fail "invalid chunk size" }
    value = value * 16 + digit
  }
  Ok(value)
}

proc content_failure(target: targets.ContentTarget, started: Int, status: Int, ttfb_ms: Int, bytes: Int, code: Str) -> Result[Map[Any], Error] {
  let path = json.decode(json.encode(target.path)?)?.require(Str)?
  let record: Map[Any] = {path: path, ms: elapsed_ms(started)?, ok: false, status: status, ttfbMs: ttfb_ms, bytes: bytes, error: code}
  Ok(record)
}

proc request_failure(target: targets.ContentTarget, started: Int, code: Str) -> Result[Map[Any], Error] {
  let path = json.decode(json.encode(target.path)?)?.require(Str)?
  let record: Map[Any] = {path: path, ms: elapsed_ms(started)?, ok: false, error: code}
  Ok(record)
}

proc write_chunk(handle: FsFile, offset: Int, chunk: Bytes) -> Result[Int, Error] {
  if chunk.is_empty() { return Ok(offset) }
  let _ = handle.write_at(offset as UInt, chunk)?
  Ok(offset + chunk.len())
}

## Probe one content target at its pinned IPv4 address, hashing the complete body.
export proc content_check(target: targets.ContentTarget, timeout = CONTENT_TIMEOUT) -> Result[Map[Any], Error] {
  let started = time.monotonic()?
  let deadline = started + timeout / 1ms * 1000000
  let parsed = net.parse_url(target.url) ?? { |_| return request_failure(target, started, "ERR_INVALID_URL") }
  let fields = parsed.require(Map[Any])?
  let scheme = fields.get("scheme")?.require(Str)? ?? ""
  let host = fields.get("host")?.require(Str)? ?? ""
  let port = fields.get("port")?.require(Int?)? ?? (if scheme == "https" { 443 } else { 80 })
  let path = fields.get("path")?.require(Str)? ?? "/"
  let query = fields.get("query")?.require(Str?)?
  let target_path = if query == null { path } else { path + "?" + (query ?? "") }
  let pause_opt = remaining(deadline)?
  if pause_opt == null { return request_failure(target, started, "ETIMEDOUT") }
  let pause_dur = pause_opt ?? 1ms
  let connected = net.connect(target.resolve, port, timeout: pause_dur)
  if let Err(problem) = connected { return request_failure(target, started, net_error_name(problem)) }
  let connection = connected?
  defer { let _ = connection.close() }
  if scheme == "https" {
    let tls_opt = remaining(deadline)?
    if tls_opt == null { return request_failure(target, started, "ETIMEDOUT") }
    let secured = connection.tls_connect(host, timeout: tls_opt ?? 1ms)
    if let Err(problem) = secured { return request_failure(target, started, net_error_name(problem)) }
    secured?
  }
  let default_port = if scheme == "https" { 443 } else { 80 }
  let authority = if port == default_port { host } else { f"{host}:{port}" }
  let request = f"GET {target_path} HTTP/1.1\r\nHost: {authority}\r\nUser-Agent: stats-observer\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
  let send_opt = remaining(deadline)?
  let sent = connection.send(bytes.from_text(request), timeout: send_opt ?? 1ms)
  if let Err(problem) = sent { return request_failure(target, started, net_error_name(problem)) }
  let head = match read_head(connection, deadline) {
    Ok(value) => value,
    Err(problem) => { return request_failure(target, started, if problem.message == "timed out" { "ETIMEDOUT" } else { problem.message }) },
  }
  let ttfb = elapsed_ms(started)?
  let status = head.status
  let headers = head.headers
  let content_length_text = header_value(headers, "content-length")
  let transfer = header_value(headers, "transfer-encoding")
  let etag = header_value(headers, "etag")
  var expected: Int? = null
  if content_length_text != null {
    let text = (content_length_text ?? "").trim()
    if text == "" or text.delete("0123456789") != "" { return content_failure(target, started, status, ttfb, 0, "HPE_INVALID_CONTENT_LENGTH") }
    expected = text as Int
  }
  let chunked = transfer != null and "chunked" in (transfer ?? "").lower()
  let path_out = json.decode(json.encode(target.path)?)?.require(Str)?
  let temp_result = with root = fs.tempdir()? {
    let body_path = root.host_path()? / "body"
    with handle = fs.open_file(body_path, create: true)? {
      var buffer = head.rest
      var bytes_read = 0
      var complete = true
      var error_code: Str? = null
      if chunked {
        var done = false
        while !done {
          while buffer.find(b"\r\n") == null {
            let more = remaining(deadline)?
            if more == null { error_code = "ETIMEDOUT"; break }
            let part = connection.recv(65536, timeout: more ?? 1ms)?
            if part.is_empty() { error_code = "aborted"; break }
            buffer = bytes.concat([buffer, part])
          }
          if error_code != null { complete = false; break }
          let line_end = buffer.find(b"\r\n") ?? 0
          let size = match chunk_size(buffer[..line_end]) {
            Ok(value) => value,
            Err(_) => { error_code = "HPE_INVALID_CHUNK_SIZE"; 0 },
          }
          if error_code != null { complete = false; break }
          buffer = buffer[line_end + 2..]
          if size == 0 {
            while buffer.find(b"\r\n\r\n") == null and !buffer.starts_with(b"\r\n") {
              let more = remaining(deadline)?
              if more == null { error_code = "ETIMEDOUT"; break }
              let part = connection.recv(65536, timeout: more ?? 1ms)?
              if part.is_empty() { error_code = "aborted"; break }
              buffer = bytes.concat([buffer, part])
            }
            done = true
            break
          }
          var left = size
          while left > 0 {
            if buffer.is_empty() {
              let more = remaining(deadline)?
              if more == null { error_code = "ETIMEDOUT"; break }
              let part = connection.recv(65536, timeout: more ?? 1ms)?
              if part.is_empty() { error_code = "aborted"; break }
              buffer = part
            }
            let take = if buffer.len() < left { buffer.len() } else { left }
            bytes_read = write_chunk(handle, bytes_read, buffer[..take])?
            buffer = buffer[take..]
            left -= take
          }
          if error_code != null { complete = false; break }
          while buffer.len() < 2 {
            let more = remaining(deadline)?
            if more == null { error_code = "ETIMEDOUT"; break }
            let part = connection.recv(2 - buffer.len(), timeout: more ?? 1ms)?
            if part.is_empty() { error_code = "aborted"; break }
            buffer = bytes.concat([buffer, part])
          }
          if error_code != null or buffer[..2] != b"\r\n" {
            complete = false
            if error_code == null { error_code = "HPE_INVALID_CHUNK_SIZE" }
            break
          }
          buffer = buffer[2..]
        }
      } else if expected != null {
        let length = expected ?? 0
        while bytes_read < length {
          if buffer.is_empty() {
            let more = remaining(deadline)?
            if more == null { error_code = "ETIMEDOUT"; break }
            let part = connection.recv(65536, timeout: more ?? 1ms)?
            if part.is_empty() { error_code = "aborted"; break }
            buffer = part
          }
          let take = if buffer.len() < length - bytes_read { buffer.len() } else { length - bytes_read }
          bytes_read = write_chunk(handle, bytes_read, buffer[..take])?
          buffer = buffer[take..]
        }
        if error_code != null { complete = false }
      } else {
        loop {
          if !buffer.is_empty() {
            bytes_read = write_chunk(handle, bytes_read, buffer)?
            buffer = b""
          }
          let more = remaining(deadline)?
          if more == null { error_code = "ETIMEDOUT"; break }
          let part = connection.recv(65536, timeout: more ?? 1ms)?
          if part.is_empty() { break }
          buffer = part
        }
        if error_code != null { complete = false }
      }
      if error_code != null {
        var failure: Map[Any] = {path: path_out, ms: elapsed_ms(started)?, ok: false, status: status, ttfbMs: ttfb, bytes: bytes_read, error: error_code ?? "aborted"}
        failure
      } else {
        let digest = hash.sha256(body_path)?.hex()
        let digest_ok = target.sha256 == null or target.sha256 == digest
        let length_ok = expected == null or expected == bytes_read
        let finished = complete and length_ok
        let good = status == 200 and finished and digest_ok
        var row: Map[Any] = {path: path_out, ms: elapsed_ms(started)?, ok: good, status: status, ttfbMs: ttfb, bytes: bytes_read, sha256: digest, complete: finished, digestOk: digest_ok}
        row["etag"] = etag
        row
      }
    }?
  }?
  Ok(temp_result)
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
