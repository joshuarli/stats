##! Shared transport types and conditional request matching.

## A single HTTP request with its raw body.
export type Request = {method: Str, target: Str, authorization: Str?, content_type: Str?, encoding: Str?, gateway_secret: Str?, tailnet_identity: Str?, body: Bytes, origin: Str? = null, request_origin: Str = "", sec_fetch_site: Str? = null, if_none_match: Str? = null, accept_encoding: Str? = null, content_length: Int? = null}
## An HTTP response with its raw body.
export type Response = {status: Int, media: Str, body: Bytes, retry_after_seconds: Int?, cache_control: Str? = null, etag: Str? = null}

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
