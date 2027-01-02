##! URL query parameters and time-window helpers for server-rendered pages.
use format
use metrics

const RESERVED_UNRESERVED = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
const HEX = "0123456789ABCDEF"

## One decoded query parameter.
export type QueryParam = {name: Str, value: Str}
## A parsed target path with ordered query parameters.
export type Target = {path: Str, params: List[QueryParam]}
## A selected window in epoch milliseconds.
export type Bounds = {fromMs: Int, toMs: Int}

pure hex_byte(byte: Int) -> Str {
  HEX[byte / 16..byte / 16 + 1] + HEX[byte % 16..byte % 16 + 1]
}

## Percent-encode one query component.
export pure url_encode(text: Str) -> Str {
  let data = bytes.from_text(text)
  var pieces: List[Str] = []
  var run_start = 0
  for i in range(data.len()) {
    let byte = data.byte_at(i) ?? 0
    let allowed = (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or byte == 45 or byte == 46 or byte == 95 or byte == 126
    if allowed { continue }
    if i > run_start { pieces += [data[run_start..i].utf8() ?? ""] }
    pieces += ["%" + hex_byte(byte)]
    run_start = i + 1
  }
  if run_start < data.len() { pieces += [data[run_start..].utf8() ?? ""] }
  pieces.join("")
}

## Parse a page target into path and ordered query parameters.
export pure parse_target(target: Str) -> Result[Target, Error] {
  let url = net.parse_url(target, "https://stats.invalid")?
  var params: List[QueryParam] = []
  for item in url.params {
    params += [QueryParam(name: item.name, value: item.value)]
  }
  Ok(Target(path: url.path, params:))
}

## First value of a query parameter.
export pure param(params: List[QueryParam], name: Str) -> Str? {
  for item in params {
    if item.name == name { return item.value }
  }
  null
}

## All values of a query parameter.
export pure param_all(params: List[QueryParam], name: Str) -> List[Str] {
  var out: List[Str] = []
  for item in params {
    if item.name == name { out += [item.value] }
  }
  out
}

## Replace or remove one query parameter, preserving the order of others.
export pure set_param(params: List[QueryParam], name: Str, value: Str?) -> List[QueryParam] {
  var out: List[QueryParam] = []
  var placed = value == null
  for item in params {
    if item.name == name {
      if !placed and value != null {
        out += [QueryParam(name:, value: value)]
        placed = true
      }
    } else { out += [item] }
  }
  if !placed and value != null { out += [QueryParam(name:, value: value)] }
  out
}

## Remove named query parameters.
export pure drop_params(params: List[QueryParam], names: List[Str]) -> List[QueryParam] {
  var out: List[QueryParam] = []
  for item in params {
    if item.name not in names { out += [item] }
  }
  out
}

## Build a path and query string.
export pure build_url(path: Str, params: List[QueryParam]) -> Str {
  if params.is_empty() { return path }
  var pairs: List[Str] = []
  for item in params {
    pairs += [url_encode(item.name) + "=" + url_encode(item.value)]
  }
  path + "?" + pairs.join("&")
}

## The time range selected by parameters, defaulting to one hour.
export pure range_of(params: List[QueryParam]) -> Str {
  if let value = param(params, "range") {
    if value in format.RANGES { return value }
  }
  "1h"
}

## The zoom window selected by parameters, or null when absent or invalid.
export pure zoom_of(params: List[QueryParam]) -> metrics.Zoom? {
  let from_text = param(params, "from")
  let to_text = param(params, "to")
  guard let from_raw = from_text else { return null }
  guard let to_raw = to_text else { return null }
  guard let from_ms = from_raw.parse_int() ?? null else { return null }
  guard let to_ms = to_raw.parse_int() ?? null else { return null }
  if from_ms < 0 or to_ms < 0 or from_ms >= to_ms { return null }
  if to_ms > 9007199254740991 { return null }
  metrics.Zoom(fromMs: from_ms, toMs: to_ms)
}

## Bounds of a range or zoom at the frozen clock.
export pure window_bounds(range: Str, zoom: metrics.Zoom?, now_ms: Int) -> Bounds {
  if let chosen = zoom { return Bounds(fromMs: chosen.fromMs, toMs: chosen.toMs) }
  let span = format.RANGE_MS.get(range) ?? 3600000
  Bounds(fromMs: now_ms - span, toMs: now_ms)
}

## Minimum zoom span for a window starting at from_ms.
export pure min_zoom_ms(from_ms: Int, now_ms: Int) -> Int {
  let age = now_ms - from_ms
  if age < 172800000 { return 30000 }
  if age < 604800000 { return 120000 }
  7200000
}

## Pan a zoom window by half its span inside the range bounds.
export pure pan_zoom(zoom: metrics.Zoom, direction: Int, range: Str, now_ms: Int) -> metrics.Zoom {
  let bounds = window_bounds(range, null, now_ms)
  let span = zoom.toMs - zoom.fromMs
  let shifted = zoom.fromMs + direction * span / 2
  var from_ms = shifted
  if from_ms < bounds.fromMs { from_ms = bounds.fromMs }
  if from_ms > bounds.toMs - span { from_ms = bounds.toMs - span }
  if from_ms < bounds.fromMs { from_ms = bounds.fromMs }
  metrics.Zoom(fromMs: from_ms, toMs: from_ms + span)
}

## Params without the zoom window.
export pure no_zoom(params: List[QueryParam]) -> List[QueryParam] {
  drop_params(params, ["from", "to"])
}

## Params with a new zoom window or zoom removed.
export pure with_zoom(params: List[QueryParam], zoom: metrics.Zoom?) -> List[QueryParam] {
  var out = drop_params(params, ["from", "to"])
  if let chosen = zoom {
    out = set_param(out, "from", f"{chosen.fromMs}")
    out = set_param(out, "to", f"{chosen.toMs}")
  }
  out
}

## Params with a range and no zoom.
export pure with_range(params: List[QueryParam], range: Str) -> List[QueryParam] {
  var out = no_zoom(params)
  out = set_param(out, "range", if range == "1h" { null } else { range })
  out = drop_params(out, ["page"])
  out
}

## Time-only params carried when moving between pages.
export pure time_params(params: List[QueryParam]) -> List[QueryParam] {
  var out: List[QueryParam] = []
  let range = range_of(params)
  if range != "1h" { out += [QueryParam(name: "range", value: range)] }
  if let zoom = zoom_of(params) {
    out += [QueryParam(name: "from", value: f"{zoom.fromMs}")]
    out += [QueryParam(name: "to", value: f"{zoom.toMs}")]
  }
  out
}

## History query string segment for a zoom window or a range.
export pure history_query(params: List[QueryParam]) -> Str {
  if let zoom = zoom_of(params) {
    return f"from={zoom.fromMs}&to={zoom.toMs}"
  }
  f"range={range_of(params)}"
}
