##! Probe production endpoints and maintain the outside-watch outage issue.

# The issue label used for outages.
const LABEL = "outside-watch"
## Largest declaration body accepted from a healthy response.
export const MAX_BYTES = 67108864

## A response header.
export type Header = {name: Str, value: Str}
## The fields read from one endpoint response.
export type Fetched = {status: Int, headers: List[Header], body: Bytes}
## What kind of body a target expects.
export enum Kind { Stuff, Catalog, Oci, Mirror }
## One monitored production endpoint.
export type Target = {name: Str, url: Str, kind: Kind, registry: Str}
## The result of one watch run.
export type Outcome = {failed: Bool, info: List[Str], failure: Str?}

## A fetch that could not produce a response, carrying the error name Node would report.
export error OutsideError = Fetch(message: Str)

## The production endpoints and their body checks.
export pure targets() -> List[Target] {
  [
    Target(name: "stuff", url: "https://stuff.17166969.xyz/llms.txt", kind: .Stuff, registry: ""),
    Target(name: "crates", url: "https://crates.17166969.xyz/current/catalog.json", kind: .Catalog, registry: "cargo"),
    Target(name: "npm", url: "https://npm.17166969.xyz/current/catalog.json", kind: .Catalog, registry: "npm"),
    Target(name: "pypi", url: "https://pypi.17166969.xyz/current/catalog.json", kind: .Catalog, registry: "pypi"),
    Target(name: "oci", url: "https://oci.17166969.xyz/v2/", kind: .Oci, registry: ""),
    Target(name: "mirror", url: "https://mirror.17166969.xyz/current/SHA256SUMS", kind: .Mirror, registry: ""),
  ]
}

pure header_value(headers: List[Header], name: Str) -> Str? {
  let wanted = name.lower()
  for header in headers {
    if header.name.lower() == wanted { return header.value }
  }
  null
}

pure catalog_healthy(value: Any, registry: Str) -> Bool {
  if value is Map[Any] {
    let fields = value.require(Map[Any]) ?? {}
    if "schema_version" not in fields or "registry" not in fields { return false }
    let version = fields.get("schema_version") ?? null
    var integer = false
    if version is Int { integer = true } else if version is Float {
      let number = version.require(Float) ?? 0.0
      let whole = number.floor() ?? -1
      integer = whole.float() == number
    }
    if !integer { return false }
    let found = fields.get("registry") ?? null
    if found is Str { return (found.require(Str) ?? "") == registry }
    return false
  }
  false
}

pure text_healthy(kind: Kind, body: Str) -> Bool {
  match kind {
    Stuff => body.starts_with("# stuff registries\n"),
    Oci => rx"^\{\}\s*$".matches(body),
    Mirror => rx"^[0-9a-f]{64}  \S".matches(body),
    Catalog => false,
  }
}

## Whether the declared content length is over the response limit.
export pure content_length_exceeds(headers: List[Header]) -> Bool {
  let raw = header_value(headers, "content-length")
  if raw == null { return false }
  let trimmed = raw.trim()
  match trimmed.parse_float() {
    Ok(value) => value > MAX_BYTES.float()
    Err(_) => false
  }
}

## Evaluate one target, returning null when healthy or the failure reason.
export proc failure(target: Target, get: proc(item: Target) -> Result[Fetched, Error]) -> Result[Str?, Error] {
  let fetched = match get(target) {
    Ok(response) => response
    Err(error) => { return Ok(error.message) }
  }
  if fetched.status < 200 or fetched.status > 299 {
    return Ok(f"HTTP {fetched.status}")
  }
  if (header_value(fetched.headers, "x-stuff-served-by") ?? "") == "replica" {
    return Ok("Cloudflare answered from the replica because Threadripper did not")
  }
  if content_length_exceeds(fetched.headers) {
    return Ok("oversized body")
  }
  let body = fetched.body.decode_lossy()
  if target.kind == .Catalog {
    match json.decode(body) {
      Err(_) => { return Ok("SyntaxError") }
      Ok(value) => {
        if !catalog_healthy(value, target.registry) { return Ok("unexpected body") }
        Ok(null)
      }
    }
  } else if !text_healthy(target.kind, body) {
    Ok("unexpected body")
  } else {
    Ok(null)
  }
}

## Probe the endpoints, retrying failed ones, and keep one open issue per outage.
export proc watch(
  targets: List[Target],
  get: proc(item: Target) -> Result[Fetched, Error],
  list_open: proc() -> Result[Int?, Error],
  create_issue: proc(title: Str, body: Str, labels: List[Str]) -> Result[Int, Error],
  comment: proc(number: Int, body: Str) -> Result[Unit, Error],
  close_issue: proc(number: Int) -> Result[Unit, Error],
  run_url: Str,
  attempts: Int = 3,
  pause_ms: Int = 40000,
) -> Result[Outcome, Error] {
  var failed: List[Target] = targets
  var reasons: List[Str] = ["" for _ in targets]
  var attempt = 1
  while true {
    var next_targets: List[Target] = []
    var next_reasons: List[Str] = []
    for item in failed {
      let reason = failure(item, get)?
      if let found = reason {
        next_targets += [item]
        next_reasons += [found]
      }
    }
    failed = next_targets
    reasons = next_reasons
    if failed.is_empty() or attempt >= attempts { break }
    if pause_ms > 0 { time.sleep(time.millis(pause_ms))? }
    attempt += 1
  }

  let open = list_open()?
  var info: List[Str] = []
  if failed.is_empty() {
    info += ["Threadripper answered for every endpoint"]
    if open == null {
      return Ok(Outcome(failed: false, info:, failure: null))
    }
    let number = open ?? 0
    comment(number, "Every endpoint answers again.")?
    close_issue(number)?
    return Ok(Outcome(failed: false, info:, failure: null))
  }

  let names = [targets_item.name for targets_item in failed].join(", ")
  if open != null {
    info += [f"issue {open} already records an outage; not answering now: {names}"]
    return Ok(Outcome(failed: false, info:, failure: null))
  }
  var rows: List[Str] = []
  for index in range(failed.len()) {
    let item = failed[index]
    rows += [f"- {item.name}: {reasons[index]} ({item.url})"]
  }
  let body = f"@joshuarli these endpoints failed {attempts} checks in a row from a GitHub runner:\n\n{rows.join("\n")}\n\nIf all of them fail, look at Threadripper or the Cloudflare tunnel first; Stats runs there too. This issue closes itself when every endpoint answers.\n\nRun: {run_url}"
  let created = create_issue(f"Threadripper does not answer: {names}", body, [LABEL])?
  let message = f"Threadripper does not answer: {names}; opened issue {created}"
  Ok(Outcome(failed: true, info:, failure: message))
}
