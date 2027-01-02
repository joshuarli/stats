##! Static dashboard assets served from one directory with gzip negotiation and ETags.
use http

const COMPRESSIBLE = [".html", ".js", ".css", ".json", ".map", ".md", ".txt", ".svg"]

## Server-supported content type for a file extension without its leading dot.
export pure content_type(ext: Str) -> Str {
  match ext.lower() {
    "html" => "text/html; charset=utf-8",
    "js" => "text/javascript; charset=utf-8",
    "css" => "text/css; charset=utf-8",
    "json" => "application/json; charset=utf-8",
    "map" => "application/json; charset=utf-8",
    "md" => "text/markdown; charset=utf-8",
    "txt" => "text/plain; charset=utf-8",
    "svg" => "image/svg+xml",
    "webp" => "image/webp",
    "ico" => "image/x-icon",
    "woff2" => "font/woff2",
    else => "application/octet-stream",
  }
}

## Whether an extension takes part in content-coding negotiation.
export pure compressible(ext: Str) -> Bool {
  ("." + ext.lower()) in COMPRESSIBLE
}

## Parse Accept-Encoding weights and choose gzip, the only coding XSH offers.
export pure accepted_coding(header: Str?) -> Str? {
  guard let raw = header else { return null }
  var weights: Map[Float] = {}
  for part in raw.split(",") {
    let pieces = part.trim().lower().split(";")
    if pieces.is_empty() { continue }
    let coding = pieces[0].trim()
    var quality = 1.0
    for parameter in pieces[1..] {
      let trimmed = parameter.trim()
      if trimmed.starts_with("q=") {
        quality = trimmed[2..].parse_float() ?? -1.0
      }
    }
    weights[coding] = quality
  }
  let wildcard = if "*" in weights { weights.get("*") ?? 0.0 } else { 0.0 }
  let weight = if "gzip" in weights { weights.get("gzip") ?? 0.0 } else { wildcard }
  if weight > 0.0 { "gzip" } else { null }
}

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

## Serve one asset path from the dashboard assets directory.
export proc serve(assets_dir: Path, request: http.Request) -> Result[http.Response, Error] {
  let missing = http.response(404, "text/plain; charset=utf-8", bytes.from_text("Not Found"))
  let encoded = if request.path == "/llms.txt" {
    "llms.txt"
  } else if request.path.starts_with("/assets/") {
    request.path[8..]
  } else {
    return Ok(missing)
  }
  let suffix = match encoded.percent_decode(plus_as_space: false) {
    Ok(value) => value
    Err(_) => { return Ok(missing) }
  }
  if suffix == "" or suffix.starts_with("/") or "\0" in suffix { return Ok(missing) }
  for component in suffix.split("/") {
    if component == ".." { return Ok(missing) }
  }
  let root = match fs.open_root(assets_dir) {
    Ok(value) => value
    Err(_) => { return Ok(missing) }
  }
  let rel: RelPath = fp"{suffix}".require()?
  let data = match root.read_regular(rel, max_bytes: 16777216) {
    Ok(value) => value.data
    Err(_) => { return Ok(missing) }
  }
  let ext = fp"{suffix}".ext()
  let media = content_type(ext)
  let negotiated = compressible(ext)
  let etag = f"\"{hash.sha256(data).hex()}\""
  var headers = [http.Header(name: "ETag", value: etag)]
  if negotiated { headers += [http.Header(name: "Vary", value: "Accept-Encoding")] }
  if etag_matches(http.header(request, "if-none-match"), etag) {
    return Ok(http.Response(status: 304, media: media, body: b"", headers:))
  }
  var body = data
  if negotiated {
    if let coding = accepted_coding(http.header(request, "accept-encoding")) {
      body = compression.compress(data, .Gzip)?
      headers += [http.Header(name: "Content-Encoding", value: coding)]
    }
  }
  Ok(http.Response(status: 200, media: media, body: body, headers:))
}
