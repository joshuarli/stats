##! Bounded, read-only project and host discovery through the local proxy.
use projects
use hosts

## Read-only commands supported by the authenticated proxy.
export enum Query { Projects, Hosts(Str?) }

## A validated loopback request.
export type Request = {origin: Str, query: Query, machine: Bool}

pure command_name(query: Query) -> Str {
  match query {
    Projects => "projects"
    Hosts(_) => "hosts"
  }
}

proc envelope(origin: Str, command: Str) -> Map[Any] {
  {schema: "statsctl/1", command: command, generatedAtMs: time.now(), origin: origin, project: null,
   windows: [], pricingRevision: null, measurementRevision: null, coverage: null, units: null,
   priced: [], excluded: [], warnings: [], identities: {deploymentIds: [], versionIds: []}}
}

proc reject(cli: Request, code: Str, message: Str, status: Int) -> Result[Int, Error] {
  if cli.machine {
    print (json.encode(envelope(cli.origin, command_name(cli.query)).set("error", {code: code, message: message}))?)
  } else {
    eprint $message
  }
  Ok(status)
}

## Read one discovery resource, preserving the statsctl exit and output conventions.
export proc read(cli: Request) -> Result[Int, Error] {
  let origin = cli.origin
  let command = command_name(cli.query)
  let path = "/api/v1/" + command
  let url = origin + path
  let request = {url: url, method: "GET", headers: [{name: "Accept", value: "application/json"}],
    timeout: 15s, redirects: 0, redirect_limit: "return", max_body_bytes: 1048576, truncate_body: true}
  var result = net.request(request)
  for limit in [250, 500] {
    let retryable = match result {
      Ok(response) => !response.truncated and response.status in [502, 503, 504]
      Err(NetError.Timeout) => false
      Err(_) => true
    }
    if !retryable { break }
    let delay = bytes.unpack_le(random.bytes(2)?, 2)? * limit / 65536
    time.sleep(time.millis(delay))?
    result = net.request(request)
  }
  if result is Err(NetError.Timeout) { return reject(cli, "timeout", "request exceeded 15000 ms", 4) }
  guard let reply = result else {
    return reject(cli, "network", "request failed before a response", 4)
  }
  if reply.truncated { return reject(cli, "body_too_large", "response is larger than 1048576 bytes", 4) }
  let status = reply.status
  if status >= 300 and status < 400 {
    return reject(cli, "redirect", f"{path} answered {status}, a redirect that is not followed; the session is not signed in to {origin}", 3)
  }
  if status == 401 or status == 403 { return reject(cli, "unauthorized", f"{path} answered {status}", 3) }
  if status < 200 or status >= 300 {
    return reject(cli, if status == 404 { "not_found" } else { f"http_{status}" }, f"{path} answered {status}", 4)
  }
  let body = reply.body.utf8() ?? ""
  let head = body.trim().lower()
  if head.starts_with("<html") or head.starts_with("<!doctype html") or
      [h for h in reply.headers if h.name.lower() == "content-type" and "text/html" in h.value.lower()].len() > 0 {
    return reject(cli, "login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}", 3)
  }
  guard let data = json.decode(body) else { return reject(cli, "malformed_json", f"{path} did not return valid JSON", 4) }
  let result_data = match cli.query {
    Projects => projects.render(data, cli.machine)
    Hosts(name) => hosts.render(data, cli.machine, name)
  }
  guard let payload = result_data else {
    return reject(cli, "contract", f"{path} did not match the telemetry contract", 4)
  }
  if cli.machine { print (json.encode(envelope(origin, command).set("payload", payload))?) }
  Ok(0)
}
