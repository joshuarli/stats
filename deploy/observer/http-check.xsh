##! HTTP status-only observer probe for a caller-owned loopback fixture.

## The probe retains only the incumbent's success verdict.
export type HttpResult = {ok: Bool}

## Check one explicitly addressed IPv4 loopback URL. Do not follow redirects or
## read the body. Transport errors and the bounded deadline yield a failed probe.
## The deadline must be positive and at most 15 seconds. A malformed or non-loopback URL fails closed before making a request.
export proc check(url: Str, timeout: Duration = 15s) [net, error] -> Result[HttpResult, Error] {
  return Ok(HttpResult(false)) when timeout <= 0s or timeout > 15s
  let parts = rx"\Ahttp://127\.0\.0\.1:([1-9][0-9]{0,4})(?:[/?#][^\r\n]*)?\z".captures(url)
  return Ok(HttpResult(false)) when parts.len() != 2
  let port = parts[1].parse_int() ?? 0
  return Ok(HttpResult(false)) when port > 65535
  let parsed = net.parse_url(url) ?? null
  return Ok(HttpResult(false)) when parsed == null
  return Ok(HttpResult(false)) when parsed.scheme != "http" or parsed.host != "127.0.0.1" or (parsed.port != port and !(parsed.port == null and port == 80)) or parsed.username != "" or parsed.password != ""
  let opened = net.open({url: url, method: "GET", redirects: 0, redirect_limit: "return", timeout: timeout})
  return Ok(HttpResult(false)) when opened is Err(_)
  let response = opened?
  defer response.close()
  Ok(HttpResult(response.status >= 200 and response.status < 300))
}
