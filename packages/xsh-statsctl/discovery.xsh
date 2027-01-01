##! Bounded, read-only project and host discovery through the local proxy.
use check_hosts
use compare
use deployments
use host_use
use hosts
use native_series
use projects
use rollout
use service_check
use service_incident
use service_usage
use services

## Supported trailing usage windows.
export enum WindowRange { Hour, SixHours, Day, Week, Month }
## Read-only commands supported by the authenticated proxy.
export enum Query { Projects, Hosts(Str?), Retired(Str?, Int?, Str?), Window(Str?, WindowRange), Deployments(Str), Compare(Str, Str, compare.Window), Services, ServicesUsage(WindowRange), CheckHosts(List[Str], Int?), NativeSeries(native_series.NativeFamily, WindowRange, Int), ServiceCheck(Str), Rollouts(Str?, rollout.Window) }
enum Fetch { Data(Any), Failure(Str, Str, Int) }
error ServiceReadError = Required(code: Str, message: Str, status: Int)
type ServiceRead = {path: Str, required: Bool}
type Recent = {hosts: List[Map[Any]], cut: Bool}

## Parse the supported host history windows.
export pure parse_window(value: Str) -> WindowRange? {
  match value { "1h" => .Hour, "6h" => .SixHours, "24h" => .Day, "7d" => .Week, "30d" => .Month, else => null }
}

## A validated loopback request.
export type Request = {origin: Str, query: Query, machine: Bool}

pure command_name(query: Query) -> Str {
  match query {
    Projects => "projects"
    Hosts(_) => "hosts"
    Retired(_, _, _) => "hosts"
    Window(_, _) => "hosts"
    Deployments(_) => "deployments"
    Compare(_, _, _) => "compare"
    Services => "services"
    ServicesUsage(_) => "services usage"
    CheckHosts(_, _) => "check hosts"
    NativeSeries(_, _, _) => "native series"
    ServiceCheck(_) => "service check"
    Rollouts(_, _) => "observe rollouts"
  }
}

pure encode_query(value: Str) -> Str {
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

## Construct the resource path and encode retired-host query parameters.
export pure resource(query: Query) -> Str {
  match query {
    Projects | Rollouts(_, _) => "/api/v1/projects"
    Hosts(_) => "/api/v1/hosts"
    Window(_, _) => "/api/v1/hosts"
    Deployments(project) => f"/api/v1/projects/{project}/deployments"
    Compare(project, id, span) => f"/api/v1/projects/{project}/deployments/{id}/comparison?window={compare.window_text(span)}"
    Services => "/api/v1/services"
    ServicesUsage(_) => "/api/v1/services"
    ServiceCheck(name) => f"/api/v1/services/{name}"
    CheckHosts(_, _) => "/api/v1/hosts"
    NativeSeries(family, span, now) => {
      let duration = match span { Hour => 3600000, SixHours => 21600000, Day => 86400000, Week => 604800000, Month => 2592000000 }
      f"/api/observe/stats-infra/metrics/native?family={family}&from={now - duration}&to={now}"
    }
    Retired(name, limit, before) => {
      let params: List[Str] = collect {
        if let value = name { yield "name=" + encode_query(value) }
        if let value = limit { yield f"limit={value}" }
        if let value = before { yield "before=" + encode_query(value) }
      }
      "/api/v1/hosts/retired?" + params.join("&")
    }
  }
}

proc envelope(origin: Str, command: Str) -> Map[Any] {
  {schema: "statsctl/1", command: command, generatedAtMs: time.now(), origin: origin, project: null,
   windows: [], pricingRevision: null, measurementRevision: null, coverage: null, units: null,
   priced: [], excluded: [], warnings: [], identities: {deploymentIds: [], versionIds: []}}
}

proc reject(cli: Request, code: Str, message: Str, status: Int) -> Result[Int, Error] {
  if cli.query is Services or cli.query is ServicesUsage(_) or cli.query is CheckHosts(_, _) or cli.query is Compare(_, _, _) or cli.query is NativeSeries(_, _, _) or cli.query is ServiceCheck(_) or cli.query is Rollouts(_, _) {
    if cli.machine { print (json.encode(envelope(cli.origin, command_name(cli.query)).set("error", {code: code, message: message}))?) }
    eprint f"statsctl: {message}"
    return Ok(status)
  }
  if cli.machine {
    print (json.encode(envelope(cli.origin, command_name(cli.query)).set("error", {code: code, message: message}))?)
  } else {
    eprint $message
  }
  Ok(status)
}

## Report an observe rollouts usage or target error.
export proc rollout_error(origin: Str, machine: Bool, code: Str, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "observe rollouts").set("error", {code: code, message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report an invalid check hosts option.
export proc check_usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "check hosts").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report a command option error in the statsctl output format.
export proc usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "hosts").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report an invalid service usage window.
export proc services_usage_error(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "services usage").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report a deployment option error in the statsctl output format.
export proc deployment_usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "deployments").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report an invalid comparison option.
export proc compare_usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "compare").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report an invalid service check option.
export proc service_check_usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "service check").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Report an invalid native-series option.
export proc native_usage(origin: Str, machine: Bool, message: Str) -> Result[Int, Error] {
  if machine { print (json.encode(envelope(origin, "native series").set("error", {code: "usage", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

## Reject a native-series request on an orange target before fetching.
export proc native_wrong_target(origin: Str, machine: Bool) -> Result[Int, Error] {
  let message = f"native series is not available on the orange target {origin}"
  if machine { print (json.encode(envelope(origin, "native series").set("error", {code: "unsupported_on_target", message: message}))?) }
  eprint f"statsctl: {message}"
  Ok(2)
}

pure invalid_field(path: Str, field: Str) -> Str {
  let suffix = if field in ["disk", "filesystem", "network"] { " usage" } else { "" }
  f"{path} did not match the telemetry contract: invalid {field}{suffix}"
}

proc fetch(origin: Str, path: Str, usage_host: Str? = null, native_series_body = false) -> Result[Fetch, Error] {
  let body_limit = if native_series_body { 8388608 } else { 1048576 }
  let url = origin + path
  let request = {url: url, method: "GET", headers: [{name: "Accept", value: "application/json"}],
    timeout: 15s, redirects: 0, redirect_limit: "return", max_body_bytes: body_limit, truncate_body: true}
  var result = net.request(request)
  for limit in [250, 500] {
    let retryable = match result {
      Ok(response) => !response.truncated and response.status in [502, 503, 504]
      Err(NetError.Timeout) => false
      Err(_) => true
    }
    break unless retryable
    let delay = bytes.unpack_le(random.bytes(2)?, 2)? * limit / 65536
    time.sleep(time.millis(delay))
    result = net.request(request)
  }
  if result is Err(NetError.Timeout) { return Ok(.Failure("timeout", "request exceeded 15000 ms", 4)) }
  guard let reply = result else {
    return Ok(.Failure("network", "request failed before a response", 4))
  }
  if reply.truncated { return Ok(.Failure("body_too_large", f"response is larger than {body_limit} bytes", 4)) }
  let status = reply.status
  if status >= 300 and status < 400 {
    return Ok(.Failure("redirect", f"{path} answered {status}, a redirect that is not followed; the session is not signed in to {origin}", 3))
  }
  if status == 401 or status == 403 { return Ok(.Failure("unauthorized", f"{path} answered {status}", 3)) }
  if status < 200 or status >= 300 {
    return Ok(.Failure(if status == 404 { "not_found" } else { f"http_{status}" }, f"{path} answered {status}", 4))
  }
  let body = reply.body.utf8() ?? ""
  let head = body.trim().lower()
  if head.starts_with("<html") or head.starts_with("<!doctype html") or
      ! [h for h in reply.headers if h.name.lower() == "content-type" and "text/html" in h.value.lower()].is_empty() {
    return Ok(.Failure("login_page", f"{path} answered an HTML page instead of data; the session is not signed in to {origin}", 3))
  }
  let parsed = json.decode(body)
  if usage_host != null {
    if let Err(CodecError.Overflow {offset, ..}) = parsed {
      if offset != null {
        let field = host_use.overflow_field(body, offset, usage_host)
        return Ok(.Failure("contract", invalid_field(path, field), 4)) when field != null
      }
    }
  }
  guard let data = parsed else { return Ok(.Failure("malformed_json", f"{path} did not return valid JSON", 4)) }
  return Ok(.Data(body)) when native_series_body
  Ok(.Data(data))
}

pure recent_hosts(page: Map[Any], start: Int) -> Result[Recent, Error] {
  let entries = page.get("hosts")?.require(List[Map[Any]])?
  let recent: List[Map[Any]] = collect {
    for entry in entries {
      let retired = entry.get("retired")?.require(Map[Any])?
      yield entry when retired.get("atMs")?.require(Int)? > start
    }
  }
  Ok({hosts: recent, cut: page.get("next")?.require(Str?)? != null and recent.len() == entries.len()})
}

## Read one discovery resource, preserving the statsctl exit and output conventions.
export proc read(cli: Request) -> Result[Int, Error] {
  if let Rollouts(project, span) = cli.query { return read_rollouts(cli, project, span) }
  if let Compare(project, requested, span) = cli.query { return read_compare(cli, project, requested, span) }
  if let ServiceCheck(name) = cli.query { return read_service_check(cli, name) }
  let origin = cli.origin
  let command = command_name(cli.query)
  let path = resource(cli.query)
  let now = if cli.query is ServicesUsage(_) { time.now() } else { 0 }
  let is_native = cli.query is NativeSeries(_, _, _)
  let response = fetch(origin, path, native_series_body: is_native)?
  let data = match response {
    Data(value) => value
    Failure(code, message, status) => { return reject(cli, code, message, status) }
  }
  if let CheckHosts(names, age) = cli.query { return check_roster(cli, data, names, age) }
  if is_native {
    let payload = match native_series.render(data.require()?, cli.machine) {
      Ok(value) => value
      Err(native_series.NativeSeriesError.InvalidSeries {message: message}) | Err(native_series.NativeSeriesError.InvalidSample {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
      Err(_) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: unsupported native series value", 4) }
    }
    if cli.machine { print (json.encode(envelope(origin, command).set("payload", payload))?) }
    return Ok(0)
  }
  if let Deployments(project) = cli.query {
    let rendered = match deployments.render(data, project, cli.machine, time.now()) {
      Ok(value) => value
      Err(deployments.DeploymentError.Invalid {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
      Err(error) => { return Err(error) }
    }
    if cli.machine {
      let base = envelope(origin, command).set("project", project).set("warnings", rendered.warnings).set("identities", rendered.identities)
      print (json.encode(base.set("payload", rendered.payload))?)
    }
    return Ok(0)
  }
  if cli.query is Services {
    let payload = match services.render(data, cli.machine) {
      Ok(value) => value
      Err(services.ServiceError.Invalid {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
      Err(error) => { return Err(error) }
    }
    if cli.machine { print (json.encode(envelope(origin, command).set("payload", payload))?) }
    return Ok(0)
  }
  if let ServicesUsage(span) = cli.query { return service_window(cli, data, span, now) }
  let result_data = match cli.query {
    Projects => projects.render(data, cli.machine)
    Hosts(name) => hosts.render(data, cli.machine, name, false)
    Retired(_, _, _) => hosts.render(data, cli.machine, null, true)
    Window(name, _) => hosts.render(data, true, name, false)
    Deployments(_) => { fail "unreachable deployment request" }
    Compare(_, _, _) => { fail "unreachable comparison request" }
    Services => { fail "unreachable services request" }
    ServicesUsage(_) => { fail "unreachable service usage request" }
    CheckHosts(_, _) => { fail "unreachable host check request" }
    NativeSeries(_, _, _) => { fail "unreachable native series request" }
    ServiceCheck(_) => { fail "unreachable service check request" }
    Rollouts(_, _) => { fail "unreachable rollouts request" }
  }
  guard let payload = result_data else {
    return reject(cli, "contract", f"{path} did not match the telemetry contract", 4)
  }
  return window(cli, payload) when cli.query is Window(_, _)
  if cli.machine { print (json.encode(envelope(origin, command).set("payload", payload))?) }
  Ok(0)
}

proc read_rollouts(cli: Request, requested: Str?, span: rollout.Window) -> Result[Int, Error] {
  let observed = rollout.observed_services()
  let project_path = "/api/v1/projects"
  let response = fetch(cli.origin, project_path)?
  let raw = match response { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
  let listed = projects.render(raw, true) ?? { return reject(cli, "contract", f"{project_path} did not match the telemetry contract: {.message}", 4) }
  let all = listed.get("projects")?.require(List[Map[Any]])?
  let selected: List[Map[Any]] = collect {
    for project in all {
      let worker = project.get("worker")?.require(Str)?
      yield project when worker in observed and (requested == null or requested == worker)
    }
  }
  if requested != null and selected.is_empty() { return reject(cli, "no_project", f"no project runs the worker {requested}", 2) }
  var checked: List[rollout.Checked] = []
  var findings: List[rollout.Finding] = []
  var ids: List[Str] = []
  var warnings: List[Map[Any]] = []
  for project in selected {
    let service = project.get("worker")?.require(Str)?
    let project_id = project.get("id")?.require(Str)?
    # Limit ordering and path semantics to the IDs used by this development client.
    if !rx"^[a-z][a-z0-9-]{0,31}$".matches(project_id) { return reject(cli, "contract", "unsupported project id in rollout history", 4) }
    let history_path = f"/api/v1/projects/{project_id}/deployments"
    let result = fetch(cli.origin, history_path)?
    let data = match result { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
    let history = match deployments.render(data, project_id, true, 0) {
      Ok(value) => value
      Err(deployments.DeploymentError.Invalid {message: message}) => { return reject(cli, "contract", f"{history_path} did not match the telemetry contract: {message}", 4) }
      Err(error) => { return Err(error) }
    }
    if !history.payload.get("enabled")?.require(Bool) {
      warnings += [{code: "deployments_not_enabled", message: f"{service} has no deployment history, so its rollouts are not checked"}]
      continue
    }
    let entries = history.payload.get("deployments")?.require(List[Map[Any]])?
    let ordered = rollout.due(entries, span)?
    if ids.len() + ordered.len() > 1000 { return reject(cli, "contract", "rollout results exceed the 1000-impact development limit", 4) }
    checked += [rollout.Checked(service, ordered.len())]
    for entry in ordered {
      let id = entry.get("id")?.require(Str)?
      let impact_path = f"/api/observe/{service}/rollouts/{id}/impact"
      let impact_result = fetch(cli.origin, impact_path)?
      let impact_data = match impact_result { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
      let impact = rollout.finding(impact_data, service, id) ?? { return reject(cli, "contract", f"{impact_path} did not match the telemetry contract: {.message}", 4) }
      ids += [id]
      if impact.expired { warnings += [{code: "rollout_expired", message: f"rollout {id} of {service} is older than retained data and was not checked"}]; continue }
      if let finding = impact.finding { findings += [finding] }
    }
  }
  let output = rollout.render(span, checked, findings, ids) ?? { return reject(cli, "contract", f"rollout results could not be represented: {.message}", 4) }
  if cli.machine {
    let result = envelope(cli.origin, "observe rollouts").set("project", requested).set("windows", output.windows).set("warnings", warnings).set("identities", output.identities).set("payload", output.payload)
    print (json.encode(result)?)
  } else {
    for line in output.text { print $line }
    for warning in warnings { eprint f"statsctl: warning {warning.get("code")?.require(Str)?}: {warning.get("message")?.require(Str)?}" }
  }
  Ok(output.exit)
}

proc fetch_service_read(origin: Str, item: ServiceRead) -> Result[Fetch, Error] {
  let response = fetch(origin, item.path)?
  if item.required {
    if let Failure(code, message, status) = response {
      return Err(ServiceReadError.Required(code:, message:, status:))
    }
  }
  Ok(response)
}

proc read_service_check(cli: Request, name: Str) -> Result[Int, Error] {
  let base = resource(.ServiceCheck(name))
  let reads: List[ServiceRead] = [
    {path: base, required: true}, {path: base + "/deployments", required: true},
    {path: base + "/health/transitions", required: false},
    {path: f"/api/observe/{name}/external/incident", required: false},
  ]
  let outcome = try { reads |> par-map(jobs: 4) { |item| fetch_service_read(cli.origin, item)? } |> collect() }
  let responses = match outcome {
    Ok(value) => value
    Err(ServiceReadError.Required {code, message, status}) => { return reject(cli, code, message, status) }
    Err(error) => { return Err(error) }
  }
  let config_response = responses[0]?
  let history_response = responses[1]?
  let config_data = match config_response { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
  let history_data = match history_response { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
  let config = services.decode_one(config_data) ?? { return reject(cli, "contract", f"{base} did not match the telemetry contract: {.message}", 4) }
  if config.name != name { return reject(cli, "contract", f"{base} described service {config.name}", 4) }
  let history_path = reads[1].path
  let history = services.decode_history(history_data, name) ?? { return reject(cli, "contract", f"{history_path} did not match the telemetry contract: {.message}", 4) }
  let history_result = responses[2]?
  let incident_result = responses[3]?
  let changes = match history_result { Data(value) => service_check.transitions(value, name) ?? null, Failure(_, _, _) => null }
  let incident = match incident_result { Data(value) => service_incident.decode(value) ?? null, Failure(_, _, _) => null }
  let rendered = service_check.build(config, history, changes, incident) ?? { return reject(cli, "contract", .message, 4) }
  if cli.machine { print (json.encode(envelope(cli.origin, "service check").set("payload", rendered.payload))?) } else { for line in rendered.lines { print $line } }
  Ok(rendered.status)
}

proc read_compare(cli: Request, project: Str, requested: Str, span: compare.Window) -> Result[Int, Error] {
  var id = requested
  var versions = []
  if requested == "latest" {
    let path = resource(.Deployments(project))
    let fetched = fetch(cli.origin, path)?
    let data = match fetched { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
    let history = match deployments.render(data, project, true, time.now()) {
      Ok(value) => value
      Err(deployments.DeploymentError.Invalid {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
      Err(error) => { return Err(error) }
    }
    let entries = history.payload.get("deployments")?.require(List[Map[Any]])?
    if entries.is_empty() { return reject(cli, "no_deployments", f"no deployments are recorded for {project}", 4) }
    id = entries[0].get("id")?.require(Str)?
    let selected = entries[0].get("versions")?.require(List[Map[Any]])?
    versions = [item.get("id")?.require(Str)? for item in selected]
  }
  let path = resource(.Compare(project, id, span))
  let fetched = fetch(cli.origin, path)?
  let data = match fetched { Data(value) => value, Failure(code, message, status) => { return reject(cli, code, message, status) } }
  let rendered = match compare.render(data, requested, id, compare.window_text(span), versions) {
    Ok(value) => value
    Err(compare.CompareError.Invalid {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
    Err(error) => { return Err(error) }
  }
  if cli.machine {
    let result = envelope(cli.origin, "compare").set("project", project).set("windows", rendered.windows).set("identities", rendered.identities).set("payload", rendered.payload)
    print (json.encode(result)?)
  } else { for line in rendered.text { print $line } }
  Ok(0)
}

proc check_roster(cli: Request, data: Any, names: List[Str], age: Int?) -> Result[Int, Error] {
  let roster = match check_hosts.decode(data) {
    Ok(value) => value
    Err(check_hosts.CheckError.Invalid {message: message}) => { return reject(cli, "contract", f"/api/v1/hosts did not match the telemetry contract: {message}", 4) }
    Err(problem) => { return Err(problem) }
  }
  let now = time.now()
  let reports: List[check_hosts.Report] = collect {
    for name in names {
      var report = check_hosts.judge(name, roster, age, now)
      if report.state is .Missing and roster.retired > 0 {
        let path = resource(.Retired(name, 1, null))
        let response = fetch(cli.origin, path)?
        let raw = match response {
          Data(value) => value,
          Failure(code, message, status) => { return reject(cli, code, message, status) },
        }
        let items = match check_hosts.retired_page(raw) {
          Ok(value) => value,
          Err(check_hosts.CheckError.Invalid {message: message}) => {
            return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4)
          },
          Err(problem) => { return Err(problem) },
        }
        if ! items.is_empty() {
          report = check_hosts.Report(name:, state: .Retired, last: items[0], max_age: null)
        }
      }

      yield report
    }
  }
  let warnings = check_hosts.warnings(names, roster)?
  let entries: List[Map[Any]] = collect {
    for report in reports {
      var row: Map[Any] = {name: report.name, state: check_hosts.state_text(report.state), lastReceivedAtMs: report.last}
      if let maximum = report.max_age { row = row.set("maxAgeMs", maximum) }
      yield row
    }
  }
  if cli.machine {
    print (json.encode(envelope(cli.origin, "check hosts").set("warnings", warnings).set("payload", {maxAgeMs: age ?? 120000, hosts: entries}))?)
  } else {
    check_hosts.render(reports)
    for warning in warnings { eprint f"statsctl: warning {warning.code}: {warning.message}" }
  }
  Ok(if [report for report in reports if report.state != .Reporting].is_empty() { 0 } else { 7 })
}

proc service_window(cli: Request, data: Any, range: WindowRange, now: Int) -> Result[Int, Error] {
  let path = "/api/v1/services"
  let listed = match services.render(data, true) {
    Ok(value) => value
    Err(services.ServiceError.Invalid {message: message}) => { return reject(cli, "contract", f"{path} did not match the telemetry contract: {message}", 4) }
    Err(error) => { return Err(error) }
  }
  let items = listed.get("services")?.require(List[service_usage.Service])?
  let hosts_path = "/api/v1/hosts"
  let response = fetch(cli.origin, hosts_path)?
  let raw_hosts = match response {
    Data(value) => value
    Failure(code, message, status) => { return reject(cli, code, message, status) }
  }
  let hosts = match service_usage.hosts(raw_hosts) {
    Ok(value) => value
    Err(service_usage.UsageError.HostList {message: message}) | Err(service_usage.UsageError.HostIdentity {message: message}) => { return reject(cli, "contract", f"{hosts_path} did not match the telemetry contract: {message}", 4) }
    Err(error) => { return Err(error) }
  }
  let duration = match range { Hour => 3600000, SixHours => 21600000, Day => 86400000, Week => 604800000, Month => 2592000000 }
  let span = match range { Hour => "1h", SixHours => "6h", Day => "24h", Week => "7d", Month => "30d" }
  let from = now - duration
  let ids = [id for service in items for id in service.hostIds] |> unique-by . |> sort()
  if ids.len() > 200 { return reject(cli, "contract", "service usage exceeds the 200-host development limit", 4) }
  var resources: List[service_usage.Resources] = []
  for id in ids {
    let resource_path = f"/api/v1/hosts/{id}/services?fromMs={from}&toMs={now}"
    let fetched = fetch(cli.origin, resource_path)?
    let raw = match fetched {
      Data(value) => value
      Failure(code, message, status) => { return reject(cli, code, message, status) }
    }
    let item = match service_usage.resources(raw) {
      Ok(value) => value
      Err(service_usage.UsageError.Resource {message: message}) | Err(service_usage.UsageError.Series {message: message}) | Err(service_usage.UsageError.Time {message: message}) | Err(service_usage.UsageError.Level {message: message}) => { return reject(cli, "contract", f"{resource_path} did not match the telemetry contract: {message}", 4) }
      Err(error) => { return Err(error) }
    }
    resources += [item]
  }
  let reports: List[service_usage.HostReport] = collect {
    for id in ids {
      let latest_path = f"/api/v1/hosts/{id}/latest"
      let fetched = fetch(cli.origin, latest_path)?
      let value = match fetched { Data(raw) => service_usage.report(raw) ?? null, Failure(_, _, _) => null }
      yield service_usage.HostReport(id, value)
    }
  }
  guard let payload = service_usage.build(items, hosts, resources, reports, span, from, now, cli.machine) else { return reject(cli, "contract", "service usage could not be represented", 4) }
  if cli.machine { print (json.encode(envelope(cli.origin, "services usage").set("payload", payload))?) }
  Ok(0)
}

proc window(cli: Request, initial: Map[Any]) -> Result[Int, Error] {
  let details = if let Window(name, span) = cli.query {
    {name: name, span: span}
  } else {
    fail "invalid window request"
  }
  let name = details.name
  let span = match details.span { Hour => "1h", SixHours => "6h", Day => "24h", Week => "7d", Month => "30d" }
  let duration = match details.span { Hour => 3600000, SixHours => 21600000, Day => 86400000, Week => 604800000, Month => 2592000000 }
  let end = time.now()
  let start = end - duration
  var all = initial.get("hosts")?.require(List[Map[Any]])?
  let retired_count = initial.get("retiredHosts")?.require(Int)?
  var recent_count = 0
  var cut = false
  if retired_count > 0 {
    let path = resource(.Retired(name, null, null))
    let response = fetch(cli.origin, path)?
    let data = match response {
      Data(value) => value
      Failure(code, message, status) => { return reject(cli, code, message, status) }
    }
    guard let retired = hosts.render(data, true, null, true) else { return reject(cli, "contract", f"{path} did not match the telemetry contract", 4) }
    guard let recent = recent_hosts(retired, start) else { return reject(cli, "contract", f"{path} did not match the telemetry contract", 4) }
    all += recent.hosts
    recent_count = recent.hosts.len()
    cut = recent.cut
  }
  var rows: List[Map[Any]] = []
  var actual_start = start
  var actual_end = end
  for host in all {
    if rows.len() >= 50 { rows += [host.set("use", null)]; continue }
    let id = host.get("hostId")?.require(Str)?
    let path = f"/api/v1/hosts/{id}/usage?fromMs={start}&toMs={end}"
    let response = fetch(cli.origin, path, usage_host: id)?
    let data = match response {
      Data(value) => value
      Failure(code, message, status) => { return reject(cli, code, message, status) }
    }
    let decoded = host_use.decode(data, id)
    if let Err(host_use.UsageError.Identity {described: described}) = decoded {
      return reject(cli, "contract", f"the usage of host {id} described {described}", 4)
    }
    if let Err(host_use.UsageError.InvalidField {field: field}) = decoded {
      return reject(cli, "contract", invalid_field(path, field), 4)
    }
    if decoded is Err(_) { return reject(cli, "contract", f"{path} did not match the telemetry contract: invalid host usage", 4) }
    let summary = decoded?
    if rows.is_empty() { actual_start = summary.get("fromMs")?.require(Int)?; actual_end = summary.get("toMs")?.require(Int)? }
    rows += [host.set("use", summary)]
  }
  let warnings: List[Map[Any]] = collect {
    if all.len() > 50 {
      yield {code: "use_truncated", message: f"use was read for 50 of {all.len()} hosts; narrow with --name"}
    }

    if cut {
      yield {
        code: "retired_truncated",
        message: f"more than {recent_count} hosts were retired in this window and only the newest are listed; page the rest with --retired",
      }
    }
  }
  var states: Map[Int] = {}
  for host in rows {
    let state = host.get("state")?.require(Str)?
    states = states.set(state, (states.get(state) ?? 0) + 1)
  }
  let cannot = initial.get("cannotKnow")?.require(List[Any])? + [
    {question: "how much of this a workload used", because: "these levels belong to the whole machine; beside a workload they are correlated with the machine, never the workload's own use"},
    {question: "whether the network was the bottleneck", because: "Stats does not know the speed of the link, so only the bytes and the dropped or faulty packets are shown"}]
  let values = {state: "inferred", lastReceivedAtMs: "measured", profile: "registered", release: "unavailable", use: if warnings.is_empty() { "measured" } else { "truncated" }, constraints: "inferred", perWorkloadUse: "unavailable"}
  let bounds = {fromMs: actual_start, toMs: actual_end}
  let payload = initial.set("population", "every registered host that is not retired, and those retired in the window").set("hosts", rows).set("states", states).set("retiredHosts", retired_count - recent_count).set("window", {span: span, fromMs: actual_start, toMs: actual_end}).set("constraintRule", host_use.rule()).set("values", values).set("cannotKnow", cannot)
  if cli.machine {
    let units = {"*Pct": "percent of the whole machine", bytesPerSec: "bytes per second, read plus written or received plus sent", faultsPerSec: "dropped or faulty packets per second", "*Ms": "milliseconds", coverage: "share of the time the host was registered"}
    print (json.encode(envelope(cli.origin, "hosts").set("windows", [bounds]).set("units", units).set("warnings", warnings).set("payload", payload))?)
  } else {
    host_use.render(payload)
    for warning in warnings {
      let code = warning.get("code")?.require(Str)?
      let message = warning.get("message")?.require(Str)?
      eprint f"statsctl: warning {code}: {message}"
    }
  }
  Ok(0)
}
