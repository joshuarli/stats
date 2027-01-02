##! Origin resolution, bounded HTTP requests and stderr-compatible failures.
use paths

## Default production telemetry origin.
export const DEFAULT_ORIGIN = "https://stats.17166969.xyz"
## Default request deadline in milliseconds.
export const REQUEST_TIMEOUT_MS = 15000
## JSON response cap.
export const JSON_BODY_LIMIT = 1048576
## History and export response cap.
export const HISTORY_BODY_LIMIT = 8388608
## Retries of a GET after a network failure or a retryable status.
export const MAX_RETRIES = 2
## Marker replies are at most this many bytes.
export const MAX_MARKER_REPLY_BYTES = 65536

## One response header.
export type Header = {name: Str, value: Str}
## A completed HTTP reply body and status.
export type HttpReply = {status: Int, headers: List[Header], body: Bytes, truncated: Bool}

## A CLI failure carrying the process exit category and stable code.
export error CliError = Failure(exit: Int, code: Str, message: Str)

## Construct a usage, authentication or transport failure.
export pure usage(message: Str) -> Error { CliError.Failure(exit: 2, code: "usage", message:) }
## Construct an authentication failure.
export pure auth(code: Str, message: Str) -> Error { CliError.Failure(exit: 3, code:, message:) }
## Construct a transport or contract failure.
export pure transport(code: Str, message: Str) -> Error { CliError.Failure(exit: 4, code:, message:) }
## Construct a failure with an explicit exit category.
export pure failure(exit: Int, code: Str, message: Str) -> Error { CliError.Failure(exit:, code:, message:) }

## Resolve --origin, else STATS_URL, else the default, enforcing the safe origin rules.
export proc resolve_origin(flag: Str?) -> Result[Str, Error] {
  let raw = if flag != null {
    flag?
  } else if let Ok(value) = env.get("STATS_URL") {
    value
  } else {
    DEFAULT_ORIGIN
  }
  let parsed = net.parse_url(raw)
  guard let url = parsed else { return Err(usage(f"origin is not a URL: {raw}")) }
  let hostname = url.host ?? ""
  let loopback = hostname == "127.0.0.1" or hostname == "localhost" or hostname == "[::1]"
  let tailnet = hostname.ends_with(".ts.net") or (!("." in hostname) and !(":" in hostname) and !loopback)
  if !(url.scheme == "https" or (url.scheme == "http" and (loopback or tailnet))) {
    return Err(usage("origin must be https, or http on loopback or the tailnet"))
  }
  if url.username != "" or url.password != "" or url.path != "/" or url.query != null or url.fragment != null {
    return Err(usage("origin must be a bare scheme, host, and port"))
  }
  Ok(url.origin ?? "")
}

## Encode one query value as URLSearchParams does.
export pure url_encode(value: Str) -> Str {
  var encoded = ""
  for char in value {
    if char in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._" {
      encoded = encoded + char
    } else if char == " " {
      encoded = encoded + "+"
    } else {
      let hex = bytes.from_text(char).hex().upper()
      for i in range(hex.byte_len() / 2) { encoded = encoded + "%" + hex[i * 2..i * 2 + 2] }
    }
  }
  encoded
}

pure contains_text(headers: List[Header], needle: Str) -> Bool {
  for header in headers {
    if header.name.lower() == "content-type" and needle in header.value.lower() { return true }
  }
  false
}

pure body_head(reply: HttpReply) -> Str {
  let take = if reply.body.len() > 256 { 256 } else { reply.body.len() }
  reply.body[..take].decode_lossy().trim().lower()
}

## Whether a response is an HTML page despite its status.
export pure is_html(reply: HttpReply) -> Bool {
  if contains_text(reply.headers, "text/html") { return true }
  let head = body_head(reply)
  head.starts_with("<!doctype html") or head.starts_with("<html")
}

proc pause(tries: Int) -> Result[Unit, Error] {
  let sample = bytes.unpack_le(random.bytes(2)?, 2)?
  let factor = match tries { 0 => 1, 1 => 2, else => 4 }
  let delay = sample * (250 * factor) / 65536
  time.sleep(time.millis(delay))
}

proc attempt(method: Str, origin: Str, path: Str, accept: Str, limit: Int, timeout_ms: Int, headers: List[Header], body: Bytes?) -> Result[HttpReply, Error] {
  guard path.starts_with("/") and !path.starts_with("//") else { fail "request path must be absolute" }
  var request = {
    url: origin + path,
    method: method,
    headers: headers,
    timeout: time.millis(timeout_ms),
    redirects: 0,
    redirect_limit: "return",
    max_body_bytes: limit,
    truncate_body: true,
  }
  let answered = if let payload = body { net.request({...request, body: payload}) } else { net.request(request) }
  match answered {
    Ok(reply) => {
      if reply.truncated { return Err(transport("body_too_large", f"response is larger than {limit} bytes")) }
      Ok(HttpReply(status: reply.status, headers: reply.headers, body: reply.body, truncated: false))
    }
    Err(NetError.Timeout) => { Err(transport("timeout", f"request exceeded {timeout_ms} ms")) },
    Err(NetError.ConnectTimeout) => { Err(transport("timeout", f"request exceeded {timeout_ms} ms")) },
    Err(_) => { Err(transport("network", "request failed before a response")) },
  }
}

## Send one request; GET retries network failures and 502, 503 or 504 at most twice.
export proc send(method: Str, origin: Str, path: Str, accept: Str, limit: Int, timeout_ms: Int, headers: List[Header], body: Bytes?, retries: Int) -> Result[HttpReply, Error] {
  var tries = 0
  loop {
    let final = tries >= retries
    let answered = attempt(method, origin, path, accept, limit, timeout_ms, headers, body)
    match answered {
      Ok(reply) => {
        if reply.status in [502, 503, 504] and !final {
          tries += 1
          pause(tries - 1)?
          continue
        }
        return Ok(reply)
      }
      Err(problem) => {
        let failure_value = match problem {
          CliError.Failure {code, ..} => code
          else => "network",
        }
        if failure_value == "network" and !final {
          tries += 1
          pause(tries - 1)?
          continue
        }
        return Err(failure(4, failure_value, problem.message))
      }
    }
  }
  Err(transport("network", "request failed before a response"))
}

pure server_message(body: Bytes) -> Str {
  guard let text = body.utf8() else { return "" }
  guard let parsed = json.decode(text) else { return "" }
  guard let root = parsed.require(Map[Any]) else { return "" }
  guard let error_value = root.get("error") else { return "" }
  guard let error_map = error_value.require(Map[Any]) else { return "" }
  guard let message = error_map.get("message")?.require(Str) ?? null else { return "" }
  if !rx"^[\x20-\x7e]{1,200}$".matches(message) { return "" }
  ": " + message
}

## Parse a problem body as the marker route does, naming its code and message.
export pure marker_server_error(body: Bytes) -> Str {
  guard let text = body.utf8() else { return "" }
  guard let parsed = json.decode(text) else { return "" }
  guard let root = parsed.require(Map[Any]) else { return "" }
  var raw_problem = parsed
  if let Ok(found) = root.get("error") { raw_problem = found }
  guard let problem = raw_problem.require(Map[Any]) else { return "" }
  var result = ""
  if let Ok(code_value) = problem.get("code") {
    if let Ok(code) = code_value.require(Str) {
      if rx"^[a-z0-9_.]{1,64}$".matches(code) { result += ": " + code }
    }
  }
  if let Ok(message_value) = problem.get("message") {
    if let Ok(message) = message_value.require(Str) {
      if rx"^[\x20-\x7e]{1,200}$".matches(message) { result += ": " + message }
    }
  }
  result
}

proc classify_get(reply: HttpReply, path: Str, origin: Str, conditional: Bool) -> Result[Unit, Error] {
  let status = reply.status
  if status >= 300 and status < 400 {
    if status == 304 and conditional { return Ok(()) }
    return Err(auth("redirect", f"{path} answered {status}, a redirect that is not followed; the session is not signed in to {origin}"))
  }
  if status == 401 or status == 403 { return Err(auth("unauthorized", f"{path} answered {status}")) }
  if status == 404 { return Err(transport("not_found", f"{path} answered 404")) }
  if status < 200 or status >= 300 { return Err(transport(f"http_{status}", f"{path} answered {status}")) }
  if is_html(reply) { return Err(auth("login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}")) }
  Ok(())
}

proc write_problem(reply: HttpReply, path: Str, origin: Str) -> Result[Unit, Error] {
  let status = reply.status
  if status >= 300 and status < 400 {
    return Err(auth("redirect", f"{path} answered {status}, a redirect that is not followed; the session is not signed in to {origin}"))
  }
  if status == 401 or status == 403 {
    if is_html(reply) { return Err(auth("login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}")) }
    return Err(auth("unauthorized", f"{path} answered {status}" + server_message(reply.body)))
  }
  if status == 404 { return Err(transport("not_found", f"{path} answered 404" + server_message(reply.body))) }
  if status == 400 or status == 409 or status == 413 or status == 415 {
    let code = if status == 409 { "conflict" } else { "invalid_request" }
    return Err(failure(2, code, f"{path} answered {status}" + server_message(reply.body)))
  }
  if status < 200 or status >= 300 { return Err(transport(f"http_{status}", f"{path} answered {status}" + server_message(reply.body))) }
  if is_html(reply) { return Err(auth("login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}")) }
  Ok(())
}

## GET a JSON response with the standard body cap and retry policy.
export proc get_json(origin: Str, path: Str, body_limit = JSON_BODY_LIMIT, timeout_ms = REQUEST_TIMEOUT_MS) -> Result[Any, Error] {
  let headers: List[Header] = [{name: "Accept", value: "application/json"}]
  let reply = send("GET", origin, path, "application/json", body_limit, timeout_ms, headers, null, MAX_RETRIES)?
  classify_get(reply, path, origin, false)?
  guard let text = reply.body.utf8() else { return Err(transport("malformed_json", f"{path} did not return valid JSON")) }
  guard let value = json.decode(text) else { return Err(transport("malformed_json", f"{path} did not return valid JSON")) }
  Ok(value)
}

## POST or PATCH a JSON body without retrying.
export proc send_json(method: Str, origin: Str, path: Str, payload: Any, timeout_ms = REQUEST_TIMEOUT_MS) -> Result[Any, Error] {
  let headers: List[Header] = [{name: "Accept", value: "application/json"}, {name: "Content-Type", value: "application/json"}]
  let encoded = bytes.from_text(json.encode(payload)?)
  let reply = send(method, origin, path, "application/json", JSON_BODY_LIMIT, timeout_ms, headers, encoded, 0)?
  write_problem(reply, path, origin)?
  guard let text = reply.body.utf8() else { return Err(transport("malformed_json", f"{path} did not return valid JSON")) }
  guard let value = json.decode(text) else { return Err(transport("malformed_json", f"{path} did not return valid JSON")) }
  Ok(value)
}

## POST JSON and return the parsed response.
export proc post_json(origin: Str, path: Str, payload: Any, timeout_ms = REQUEST_TIMEOUT_MS) -> Result[Any, Error] {
  send_json("POST", origin, path, payload, timeout_ms)
}

## PATCH JSON and return the parsed response.
export proc patch_json(origin: Str, path: Str, payload: Any, timeout_ms = REQUEST_TIMEOUT_MS) -> Result[Any, Error] {
  send_json("PATCH", origin, path, payload, timeout_ms)
}

## DELETE a resource without decoding a success body.
export proc delete_request(origin: Str, path: Str, timeout_ms = REQUEST_TIMEOUT_MS) -> Result[Unit, Error] {
  let headers: List[Header] = [{name: "Accept", value: "application/json"}]
  let reply = send("DELETE", origin, path, "application/json", JSON_BODY_LIMIT, timeout_ms, headers, null, 0)?
  write_problem(reply, path, origin)
}

## Wrap a decoder error as the telemetry contract failure for one path.
export pure contract_failure(path: Str, message: Str) -> Error {
  transport("contract", f"{path} did not match the telemetry contract: {message}")
}

## POST one deployment marker with its deploy bearer token and marker-specific failures.
export proc post_marker(origin: Str, service: Str, token: Str, body: Str) -> Result[HttpReply, Error] {
  let path = f"/ingest/services/{service}/deployments"
  let headers: List[Header] = [
    {name: "Authorization", value: f"Bearer {token}"},
    {name: "Content-Type", value: "application/json"},
    {name: "Accept", value: "application/json"},
  ]
  let reply = send("POST", origin, path, "application/json", 16 * 1024 * 1024, REQUEST_TIMEOUT_MS, headers, bytes.from_text(body), 0)?
  let status = reply.status
  let challenged = (status >= 300 and status < 400) or ((status == 200 or status == 401 or status == 403) and is_html(reply))
  if challenged { return Err(auth("access_challenge", f"{path} answered {status}, a redirect or login page, so the request never reached Stats at {origin}")) }
  if status == 401 or status == 403 {
    return Err(auth("marker_unauthorized", f"{path} answered {status}{marker_server_error(reply.body)}; the deploy token was refused"))
  }
  if status == 409 {
    return Err(failure(2, "marker_conflict", f"{path} answered 409{marker_server_error(reply.body)}; this marker id was recorded with a different version, message, host set, or at-ms; use a new --marker-id"))
  }
  if status == 400 or status == 413 or status == 415 { return Err(usage(f"{path} answered {status}{marker_server_error(reply.body)}")) }
  if status == 404 { return Err(transport("not_found", f"{path} answered 404")) }
  if status != 200 and status != 201 {
    return Err(transport(f"http_{status}", f"{path} answered {status}{marker_server_error(reply.body)}"))
  }
  if reply.body.len() > MAX_MARKER_REPLY_BYTES { return Err(transport("body_too_large", f"{path} reply is larger than {MAX_MARKER_REPLY_BYTES} bytes")) }
  Ok(reply)
}
