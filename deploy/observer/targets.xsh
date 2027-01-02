##! Offline observer target configuration; no connections or credentials.

## Invalid or unsupported target configuration, without echoing its contents.
export error TargetError = InvalidTarget | InvalidContent
## A named HTTP check. The URL retains the spelling supplied by the operator.
export type HttpTarget = {name: Str, url: Str}
## A named TCP check.
export type TcpTarget = {name: Str, host: Str, port: Int}
## Supported content delivery path.
export enum ContentPath: Str { Direct = "direct" }
## A direct content check. Optional intervalS is a validated positive JSON number.
export type ContentTarget = {name: Str, url: Str, path: ContentPath, resolve: Str, sha256: Str?, intervalS: Float?}
type Entry = {name: Str, target: Str}

pure valid_name(name: Str) -> Bool {
  rx"\A[a-z][a-z0-9-]*\z".matches(name) and name not in ["hosts", "health", "smolrunners"]
}

pure named(value: Str?, kind: Str) -> Result[List[Entry], Error] {
  guard value != null else { return Ok([]) }
  var seen: Set[Str] = set.empty()
  let result: List[Entry] = collect {
    for entry in value.split(",") {
      guard let at = entry.find("=") else {
        return Err(TargetError.InvalidTarget(f"invalid --{kind} check name in {json.encode(entry)?}"))
      }
      let name = entry[..at]
      guard valid_name(name) and name not in seen else {
        return Err(TargetError.InvalidTarget(f"invalid --{kind} check name in {json.encode(entry)?}"))
      }
      seen = seen.add(name)
      yield Entry(name:, target: entry[at + 1..])
    }
  }
  Ok(result)
}

# net.parse_url and Node encode carets differently in paths.
pure http_url(text: Str) -> Result[Str, Error] {
  let url = net.parse_url(text) ?? null
  guard url != null and (url.scheme == "http" or url.scheme == "https") and "^" not in url.path else {
    return Err(TargetError.InvalidTarget("invalid or unsupported URL"))
  }
  Ok(url.href)
}

## Parse named HTTP targets. Null means the option was absent.
export pure parse_http(value: Str?) -> Result[List[HttpTarget], Error] {
  let entries = named(value, "http")?
  let result: List[HttpTarget] = collect {
    for entry in entries {
      let _ = http_url(entry.target) ?? { |_| return Err(TargetError.InvalidTarget(f"invalid --http URL for {entry.name}")) }
      yield HttpTarget(name: entry.name, url: entry.target)
    }
  }
  Ok(result)
}

## Parse named TCP targets. Null means the option was absent.
export pure parse_tcp(value: Str?) -> Result[List[TcpTarget], Error] {
  let entries = named(value, "tcp")?
  let result: List[TcpTarget] = collect {
    for entry in entries {
      let match_value = rx"\A([^\r\n\x{2028}\x{2029}]+):([0-9]{1,5})\z".captures(entry.target)
      guard match_value.len() == 3 else { return Err(TargetError.InvalidTarget(f"invalid --tcp address for {entry.name}")) }
      let port = match_value[2] as Int
      guard port >= 1 and port <= 65535 else { return Err(TargetError.InvalidTarget(f"invalid --tcp address for {entry.name}")) }
      yield TcpTarget(name: entry.name, host: match_value[1], port:)
    }
  }
  Ok(result)
}

pure positive_number(value: Any) -> Float? {
  if let Ok(n) = value.require(Int) { return if n > 0 { n.float() } else { null } }
  if let Ok(n) = value.require(Float) { return if n > 0.0 and n <= 1.7976931348623157e308 { n } else { null } }
  null
}

## Parse JSON content checks. Non-string values that JavaScript would coerce, and numbers outside XSH's JSON range, are refused.
export pure parse_content(text: Str) -> Result[List[ContentTarget], Error] {
  let decoded = json.decode(text) ?? null
  guard decoded != null else { return Err(TargetError.InvalidContent("content targets must be an array")) }
  let rows = decoded.require(List[Map[Any]]) ?? null
  guard rows != null else { return Err(TargetError.InvalidContent("content targets must be an array")) }
  var names: Set[Str] = set.empty()
  let result: List[ContentTarget] = collect {
    for row in rows {
      let name = (row.get("name") ?? null).require(Str) ?? ""
      guard rx"\A[a-z][a-z0-9.-]*\z".matches(name) and name not in names else { return Err(TargetError.InvalidContent("invalid content target name")) }
      names = names.add(name)
      let raw_url = (row.get("url") ?? null).require(Str) ?? ""
      let url = http_url(raw_url) ?? null
      guard url != null else { return Err(TargetError.InvalidContent(f"invalid content URL for {name}")) }
      let direct = (row.get("path") ?? null).require(Str) ?? ""
      let resolve_present = "resolve" in row
      let resolve = (row.get("resolve") ?? null).require(Str) ?? ""
      if resolve_present and !rx"\A[0-9]{1,3}(\.[0-9]{1,3}){3}\z".matches(resolve) {
        return Err(TargetError.InvalidContent(f"invalid resolve address for {name}"))
      }
      var sha256 = null
      if "sha256" in row {
        sha256 = row.get("sha256")?.require(Str) ?? null
        guard sha256 != null and rx"\A[0-9a-f]{64}\z".matches(sha256) else { return Err(TargetError.InvalidContent(f"invalid sha256 for {name}")) }
      }
      var intervalS = null
      if "intervalS" in row {
        let number = row.get("intervalS")?
        intervalS = positive_number(number)
        guard intervalS != null else { return Err(TargetError.InvalidContent(f"invalid interval for {name}")) }
      }
      guard direct == "direct" and resolve_present else { return Err(TargetError.InvalidContent(f"content target {name} needs path direct and a resolve address")) }
      yield ContentTarget(name:, url:, path: .Direct, resolve:, sha256:, intervalS:)
    }
  }
  Ok(result)
}
