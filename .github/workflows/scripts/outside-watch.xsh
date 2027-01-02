##! Probe production endpoints from a GitHub runner and maintain the outage issue.
use outside_watch

type Reply = {status: Int, body: Str}

let token = (env.get("GITHUB_TOKEN") ?? null) ?? ""
let repository = (env.get("GITHUB_REPOSITORY") ?? null) ?? ""
let parts = repository.split("/")
if parts.len() != 2 or parts[0] == "" or parts[1] == "" {
  eprint "outside-watch: expected GITHUB_REPOSITORY to be owner/repo"
  exit 1
}
let owner = parts[0]
let repository_name = parts[1]
let api_url = (env.get("GITHUB_API_URL") ?? null) ?? "https://api.github.com"
let api_base = if api_url.ends_with("/") { api_url.byte_slice(0, length: api_url.byte_len() - 1) } else { api_url }
let repo_path = f"/repos/{owner}/{repository_name}"
let run_url = (env.get("RUN_URL") ?? null) ?? ""

proc request_json(method: Str, path: Str, payload: Str?) -> Result[Reply, Error] {
  var headers: List[outside_watch.Header] = [
    outside_watch.Header(name: "Accept", value: "application/vnd.github+json"),
    outside_watch.Header(name: "Authorization", value: "Bearer " + token),
    outside_watch.Header(name: "X-GitHub-Api-Version", value: "2022-11-28"),
    outside_watch.Header(name: "User-Agent", value: "stats-outside-watch"),
  ]
  if payload != null {
    headers += [outside_watch.Header(name: "Content-Type", value: "application/json")]
  }
  let url = api_base + path
  let result = if let text = payload {
    net.request({method: method, url: url, headers: headers, body: bytes.from_text(text), timeout: 30s, redirects: 3, max_body_bytes: 1048576})
  } else {
    net.request({method: method, url: url, headers: headers, timeout: 30s, redirects: 3, max_body_bytes: 1048576})
  }
  let response = match result {
    Ok(found) => found
    Err(error) => { return Err(outside_watch.OutsideError.Fetch(message: error.message)) }
  }
  if response.status < 200 or response.status > 299 {
    return Err(outside_watch.OutsideError.Fetch(message: f"GitHub API {method} {path} returned HTTP {response.status}"))
  }
  Ok(Reply(status: response.status, body: response.body.decode_lossy()))
}

proc list_open() -> Result[Int?, Error] {
  let reply = request_json("GET", repo_path + "/issues?state=open&labels=outside-watch&per_page=1", null)?
  let decoded = json.decode(reply.body)?
  let rows = decoded.require(List[Any])?
  if rows.is_empty() { return Ok(null) }
  let first = rows[0].require(Map[Any])?
  Ok(first.get("number")?.require(Int)?)
}

proc create_issue(title: Str, body: Str, labels: List[Str]) -> Result[Int, Error] {
  let payload = json.encode({title: title, body: body, labels: labels})?
  let reply = request_json("POST", repo_path + "/issues", payload)?
  let decoded = json.decode(reply.body)?
  let fields = decoded.require(Map[Any])?
  Ok(fields.get("number")?.require(Int)?)
}

proc comment_issue(number: Int, body: Str) -> Result[Unit, Error] {
  let payload = json.encode({body: body})?
  let _ = request_json("POST", f"{repo_path}/issues/{number}/comments", payload)?
  Ok(())
}

proc close_issue(number: Int) -> Result[Unit, Error] {
  let payload = json.encode({state: "closed"})?
  let _ = request_json("PATCH", f"{repo_path}/issues/{number}", payload)?
  Ok(())
}

proc fetch_target(item: outside_watch.Target) -> Result[outside_watch.Fetched, Error] {
  let opened = net.open({method: "GET", url: item.url, timeout: 15s, redirects: 20})
  let response = match opened {
    Ok(found) => found
    Err(NetError.Timeout) => { return Err(outside_watch.OutsideError.Fetch(message: "TimeoutError")) }
    Err(_) => { return Err(outside_watch.OutsideError.Fetch(message: "TypeError")) }
  }
  defer { let _ = response.close() }
  var headers: List[outside_watch.Header] = []
  for header in response.headers {
    headers += [outside_watch.Header(name: header.name, value: header.value)]
  }
  if response.status < 200 or response.status > 299 {
    return Ok(outside_watch.Fetched(status: response.status, headers:, body: b""))
  }
  for header in headers {
    if header.name.lower() == "x-stuff-served-by" and header.value == "replica" {
      return Ok(outside_watch.Fetched(status: response.status, headers:, body: b""))
    }
  }
  if outside_watch.content_length_exceeds(headers) {
    return Ok(outside_watch.Fetched(status: response.status, headers:, body: b""))
  }
  var chunks: List[Bytes] = []
  var total = 0
  while true {
    match response.read(65536, timeout: 15s) {
      Ok(chunk) => {
        if chunk == null { break }
        let part = chunk ?? b""
        total += part.len()
        if total > outside_watch.MAX_BYTES {
          return Err(outside_watch.OutsideError.Fetch(message: "TypeError"))
        }
        chunks += [part]
      }
      Err(NetError.Timeout) => { return Err(outside_watch.OutsideError.Fetch(message: "TimeoutError")) }
      Err(_) => { return Err(outside_watch.OutsideError.Fetch(message: "TypeError")) }
    }
  }
  Ok(outside_watch.Fetched(status: response.status, headers:, body: bytes.concat(chunks)))
}

let outcome = outside_watch.watch(
  outside_watch.targets(),
  fetch_target,
  list_open,
  create_issue,
  comment_issue,
  close_issue,
  run_url,
)?
for line in outcome.info {
  print $line
}
if outcome.failure != null {
  let message = outcome.failure ?? ""
  print f"::error::{message}"
  exit 1
}
exit 0
