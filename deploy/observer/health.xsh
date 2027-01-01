##! Interpret a captured health response without networking or side effects.

enum HealthStatus: Str { Healthy = "ok", Degraded = "degraded", Down = "down" }

## A complete UTF-8 response body; null represents an absent body. Callers
## must stop collecting past 4096 bytes, reject a truncated or failed read and
## reject invalid UTF-8 before constructing this captured response.
export type Response = {status: Int, content_type: Str?, body: Str?}
## The only information retained from a health probe.
export type HealthResult = {ok: Bool}

pure units(text: Str) -> Int {
  var count = 0
  for index in range(text.count_chars()) {
    let character = text[index..index + 1]
    count += if character.byte_len() == 4 { 2 } else { 1 }
  }
  count
}

pure status_from(value: Any) -> Result[HealthStatus, Error] {
  let spelling = value.require(Str)?
  spelling.require()
}

# Accepted ECMAScript TrimString whitespace; unsupported control characters
# fail closed rather than admitting whitespace JavaScript would not trim.
pure media_type(value: Str) -> Str {
  let whitespace = " \t\n\r                 　﻿"
  let first = value.split(";")[0]
  var start = 0
  var end = first.count_chars()
  while start < end and first[start..start + 1] in whitespace { start += 1 }
  while end > start and first[end - 1..end] in whitespace { end -= 1 }
  first[start..end].lower()
}

pure milliseconds_valid(value: Any) -> Bool {
  if let Ok(number) = value.require(Int) { return number >= 0 and number <= 9007199254740991 }
  if let Ok(number) = value.require(Float) {
    if number < 0.0 or number > 9007199254740991.0 { return false }
    let whole = number.floor() ?? -1
    return whole.float() == number
  }
  false
}

pure check_valid(value: Any) -> Result[Bool, Error] {
  let fields = value.require(Map[Any])?
  let status = fields.get("status")?
  let _ = status_from(status)?
  if "ms" in fields and !milliseconds_valid(fields.get("ms")?) { return Ok(false) }
  if "detail" in fields {
    let detail = fields.get("detail")?.require(Str) ?? null
    if detail == null or units(detail) > 256 { return Ok(false) }
  }
  Ok(true)
}

pure payload_valid(body: Str) -> Result[Bool, Error] {
  let value = json.decode(body) ?? null
  guard value != null else { return Ok(false) }
  let fields = value.require(Map[Any])?
  let service = (fields.get("service") ?? null).require(Str) ?? ""
  let status = status_from(fields.get("status")?)?
  if service != "stats" or status == .Down { return Ok(false) }
  if "release" in fields and fields.get("release")?.require(Str) is Err(_) { return Ok(false) }
  let raw_checks = fields.get("checks")?
  let checks = raw_checks.require(Map[Any])?
  for {key, value} in checks {
    if key == "" or !(check_valid(value) ?? false) { return Ok(false) }
  }
  Ok(true)
}

## The Node probe accepts only status 200, JSON media type and at most 4096
## body bytes; malformed or unsupported JSON fails closed. String detail limits
## count UTF-16 code units as JavaScript does, not UTF-8 bytes or code points.
export pure interpret(response: Response) -> HealthResult {
  guard let content_type = response.content_type else { return HealthResult(false) }
  guard let body = response.body else { return HealthResult(false) }
  if response.status != 200 or media_type(content_type) != "application/json" or body.byte_len() > 4096 {
    return HealthResult(false)
  }
  HealthResult(payload_valid(body) ?? false)
}
