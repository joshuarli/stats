##! Host retirement, service administration, token rotation and deployment markers.
use cgroup
use credentials
use display
use hosts
use outcome
use remote
use services
use service_usage

const PROJECT_ID = "^[a-z][a-z0-9-]{0,31}$"
const HOST_ID = "^h_[0-9a-f]{32}$"
const UNIT_NAME = "^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$"
const MARKER_ID = "^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"
const MARKER_VERSION = "^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$"
const SERVICE_TOKEN = "^nft_[A-Za-z0-9_-]{43}$"
const AT_MS = "^[0-9]{1,15}$"
const TEXT_ROWS = 50
const MAX_MESSAGE_CHARS = 1000
const MAX_CREDENTIAL_BYTES = 4096

# Placeholder type names for records used in this module.
type CgroupRow = {hostId: Str?, state: Str, detail: Str}
type CreatedService = {service: services.Service, deployToken: Str, ingestToken: Str}
type DeployCredential = {token: Str, host_ids: List[Str]?}

proc time_text(ms: Int?) -> Result[Str, Error] {
  let text = display.timestamp(ms)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

pure cgroup_label(state: Str) -> Str {
  match state {
    "reported" => "reported",
    "no_host" => "no host assigned",
    "no_usage_read" => "usage could not be read",
    "not_in_window" => "no usage in this window",
    "not_applicable" => "not applicable, host has no cgroups",
    "unavailable" => "listed but unreadable",
    "invalid_unit" => "registered unit names no cgroup",
    "not_listed" => "not listed by the host agent",
    "no_sample" => "host sample unreadable",
    "stale" => "host sample is stale",
    else => state,
  }
}

pure require_service(context: outcome.Context) -> Result[Str, Error] {
  let service = outcome.option(context, "service") ?? ""
  if !rx"^[a-z][a-z0-9-]{0,31}$".matches(service) {
    return Err(remote.usage("--service must be a service name such as stats-node"))
  }
  Ok(service)
}

pure host_list(raw: Str) -> Result[List[Str], Error] {
  let hosts = raw.split(",")
  let unique = hosts |> unique-by . |> count()
  if !hosts.is_empty() {
    for host in hosts { fail "invalid host" unless rx"^h_[0-9a-f]{32}$".matches(host) }
  }
  if hosts.is_empty() or unique != hosts.len() or ("" in hosts) or !rx"^h_[0-9a-f]{32}$".matches(hosts[0]) {
    return Err(remote.usage("--host must be distinct host ids (h_ and 32 hex digits), comma-separated"))
  }
  Ok(hosts |> sort())
}

pure expected_producers_value(raw: Str) -> Result[Int, Error] {
  if raw == "none" { return Ok(-1) }
  if !rx"^[0-9]{1,3}$".matches(raw) {
    return Err(remote.usage("--expected-producers must be an integer from 1 to 256, or none"))
  }
  let value = raw.parse_int() ?? 0
  if value < 1 or value > 256 {
    return Err(remote.usage("--expected-producers must be an integer from 1 to 256, or none"))
  }
  Ok(value)
}

pure lifecycle_value(raw: Str?) -> Result[Str?, Error] {
  if raw == null { return Ok(null) }
  let value = raw ?? ""
  if value == "continuous" or value == "finite" { return Ok(value) }
  Err(remote.usage("--lifecycle must be continuous or finite"))
}

pure token_kind(raw: Str?) -> Result[Str, Error] {
  if raw == null { return Ok("deploy") }
  let value = raw ?? ""
  if value == "deploy" or value == "ingest" { return Ok(value) }
  Err(remote.usage("--kind must be deploy or ingest"))
}

pure service_name_valid(name: Str) -> Bool {
  rx"^[a-z][a-z0-9-]{0,31}$".matches(name)
}

proc service_from_value(value: Any, path: Str) -> Result[services.Service, Error] {
  match services.decode_one(value) {
    Ok(service) => Ok(service)
    Err(problem) => Err(remote.contract_failure(path, problem.message))
  }
}

proc read_service_config(origin: Str, name: Str) -> Result[services.Service, Error] {
  let path = f"/api/v1/services/{name}"
  let data = remote.get_json(origin, path)?
  let service = service_from_value(data, path)?
  if service.name != name { return Err(remote.transport("contract", f"{path} described service {service.name}")) }
  Ok(service)
}

proc read_history(origin: Str, name: Str) -> Result[services.ServiceHistory, Error] {
  let path = f"/api/v1/services/{name}/deployments"
  let data = remote.get_json(origin, path)?
  match services.decode_history(data, name) {
    Ok(value) => Ok(value)
    Err(problem) => Err(remote.contract_failure(path, problem.message))
  }
}

proc newest_deployments(deployments: List[services.Marker]) -> List[services.Marker] {
  deployments |> sort-by(desc: true) .id |> sort-by .id.lower() |> sort-by(desc: true) .at_ms
}

proc latest_marker(history: services.ServiceHistory, name: Str) -> Result[Map[Any], Error] {
  let ordered = newest_deployments(history.deployments)
  if ordered.is_empty() { return Ok({}) }
  let deployment = ordered[0]
  let found = [item for item in history.markers if item.deployment_id == deployment.id]
  if found.is_empty() { return Err(remote.transport("contract", f"service {name} has a deployment without a marker")) }
  Ok({markerId: found[0].marker_id, deploymentId: deployment.id, version: deployment.version, atMs: deployment.at_ms, message: deployment.message, hostIds: found[0].host_ids})
}

proc read_host_report(origin: Str, host_id: Str) -> cgroup.Report? {
  let path = f"/api/v1/hosts/{host_id}/latest"
  let data = match remote.get_json(origin, path) {
    Ok(value) => value
    Err(_) => { return null }
  }
  match cgroup.decode_report(data) {
    Ok(value) => value
    Err(_) => null
  }
}

proc read_host_reported(origin: Str, host_id: Str, name: Str, from_ms: Int, to_ms: Int) -> Bool? {
  let path = f"/api/v1/hosts/{host_id}/services?fromMs={from_ms}&toMs={to_ms}"
  let data = match remote.get_json(origin, path) {
    Ok(value) => value
    Err(_) => { return null }
  }
  match service_usage.resources(data) {
    Ok(found) => {
      var reported = false
      for series in found.services { if series.name == name { reported = true } }
      reported
    }
    Err(_) => null,
  }
}

proc read_service_cgroups(origin: Str, service: services.Service, now_ms: Int) -> Result[List[Map[Any]], Error] {
  let from_ms = now_ms - 604800000
  var result: List[Map[Any]] = []
  if service.host_ids.is_empty() {
    let status = cgroup.status(service.name, service.unit, false, false, null, now_ms)?
    result += [status.set("hostId", null)]
    return Ok(result)
  }
  for host_id in service.host_ids {
    let report = read_host_report(origin, host_id)
    let reported = read_host_reported(origin, host_id, service.name, from_ms, now_ms)
    let status = cgroup.status(service.name, service.unit, reported, true, report, now_ms)?
    result += [status.set("hostId", host_id)]
  }
  Ok(result)
}

pure producer_unknown(detail: Str) -> Map[Any] {
  {state: "unknown", name: null, version: null, lastSeenAtMs: null, versions: [], detail: detail}
}

proc decode_producers(value: Any) -> Result[List[Map[Any]], Error] {
  guard let root = value.require(Map[Any]) else { fail "invalid observability response: external producers" }
  guard let listed = root.get("producers")?.require(List[Any]) ?? null else { fail "invalid observability response: external producers" }
  fail "invalid observability response: external producers" if listed.len() > 16
  let result: List[Map[Any]] = collect {
    for raw in listed {
      guard let row = raw.require(Map[Any]) else { fail "invalid observability response: external producer" }
      guard let name = (row.get("name") ?? null).require(Str) ?? null else { fail "invalid observability response: external producer name" }
      guard let version = (row.get("version") ?? null).require(Str) ?? null else { fail "invalid observability response: external producer version" }
      fail "invalid observability response: external producer identity" unless rx"^[A-Za-z@][A-Za-z0-9@._/-]{0,63}$".matches(name) and rx"^[0-9][A-Za-z0-9._+-]{0,63}$".matches(version)
      guard let seen = (row.get("lastSeenAtMs") ?? null).require(Int) ?? null else { fail "invalid observability response: external producer last seen" }
      fail "invalid observability response: external producer last seen" if seen < 0 or seen > 9007199254740991
      yield {name: name, version: version, lastSeenAtMs: seen}
    }
  }
  Ok(result)
}

proc read_producer(origin: Str, name: Str) -> Result[Map[Any], Error] {
  let path = f"/api/observe/{name}/external/producers"
  let data = match remote.get_json(origin, path) {
    Ok(value) => value
    Err(_) => { return Ok(producer_unknown("the origin did not answer the producer read, so the version is unknown")) }
  }
  let decoded = match decode_producers(data) {
    Ok(value) => value
    Err(_) => { return Ok(producer_unknown("the origin did not answer the producer read, so the version is unknown")) }
  }
  if decoded.is_empty() { return Ok(producer_unknown("no batch in the last 7 days named its producer; the producer predates producer versions or sent nothing")) }
  let newest = decoded[0]
  Ok({state: "reported", name: newest.get("name")?, version: newest.get("version")?, lastSeenAtMs: newest.get("lastSeenAtMs")?, versions: decoded, detail: "the newest producer package seen in a batch"})
}

proc decode_service_token(value: Any, what: Str) -> Result[Str, Error] {
  guard let text = value.require(Str) ?? null else { fail what }
  fail what unless rx"^nft_[A-Za-z0-9_-]{43}$".matches(text)
  Ok(text)
}

proc decode_created(value: Any, path: Str) -> Result[CreatedService, Error] {
  guard let item = value.require(Map[Any]) else { fail "expected a JSON object" }
  let service = match services.decode_one(value) {
    Ok(found) => found
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  let deploy_token = match decode_service_token(item.get("deployToken") ?? null, "invalid service token") {
    Ok(found) => found
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  let ingest_token = match decode_service_token(item.get("ingestToken") ?? null, "invalid service token") {
    Ok(found) => found
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  Ok(CreatedService(service:, deployToken: deploy_token, ingestToken: ingest_token))
}

proc decode_rotated(value: Any, service: Str, kind: Str, path: Str) -> Result[Str, Error] {
  guard let item = value.require(Map[Any]) else { return Err(remote.contract_failure(path, "expected a JSON object")) }
  if (item.get("name") ?? null) != service { return Err(remote.contract_failure(path, "service name mismatch")) }
  let field = if kind == "deploy" { "deployToken" } else { "ingestToken" }
  match decode_service_token(item.get(field) ?? null, "invalid service token") {
    Ok(token) => Ok(token)
    Err(problem) => Err(remote.contract_failure(path, problem.message))
  }
}

proc credential_service_mismatch(file: credentials.Credential, name: Str) -> Result[Unit, Error] {
  if (file.fields.get("name") ?? null) != name {
    let got = json.encode(file.fields.get("name") ?? null)?
    return Err(remote.auth("credential_file_service", f"{file.path} is the credential for service {got}, not {name}"))
  }
  Ok(())
}

proc credential_token(file: credentials.Credential, field: Str) -> Result[Str, Error] {
  let raw = file.fields.get(field) ?? null
  if let Ok(text) = raw.require(Str) {
    if rx"^[!-~]+$".matches(text) { return Ok(text) }
  }
  Err(remote.auth("credential_file_invalid", f"{file.path} has no valid {field}"))
}

proc credential_deploy(file: Str, service: Str) -> Result[DeployCredential, Error] {
  let credential = credentials.read_json(file, "name and deployToken")?
  credential_service_mismatch(credential, service)?
  let token = credential_token(credential, "deployToken")?
  if !("hostIds" in credential.fields) { return Ok(DeployCredential(token:, host_ids: null)) }
  let raw = credential.fields.get("hostIds") ?? null
  let parsed = match services.host_ids_value(raw) {
    Ok(found) => found
    Err(_) => { return Err(remote.auth("credential_file_invalid", f"{credential.path} has invalid hostIds")) }
  }
  Ok(DeployCredential(token:, host_ids: parsed))
}

proc decode_marker_reply(value: Any, service: Str) -> Result[Map[Any], Error] {
  guard let item = value.require(Map[Any]) else { fail "invalid deployment response" }
  guard let marker_id = (item.get("markerId") ?? null).require(Str) ?? null else { fail "invalid service string" }
  fail "invalid service string" if display.width(marker_id) > 128
  if (item.get("service") ?? null) != service or !rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$".matches(marker_id) {
    fail "service marker mismatch"
  }
  let host_ids = services.host_ids_value(item.get("hostIds") ?? null)?
  let deployment = services.marker_value(item.get("deployment") ?? null)?
  Ok({service: service, markerId: marker_id, hostIds: host_ids, deployment: services.marker_json(deployment)})
}

## Retire one host through the admin route.
export proc host_retire(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let host_id = outcome.option(context, "host") ?? ""
  if !rx"^h_[0-9a-f]{32}$".matches(host_id) { return Err(remote.usage("--host must be a host id, h_ and 32 hex digits")) }
  let reason = (outcome.option(context, "reason") ?? "").trim()
  if reason == "" { return Err(remote.usage("--reason must not be empty")) }
  let path = f"/api/v1/admin/hosts/{host_id}/retire"
  let data = remote.post_json(context.origin, path, {reason: reason})?
  let host = match hosts.decode_json(data) {
    Ok(value) => value
    Err(problem) => { return Err(remote.contract_failure(path, problem.message)) }
  }
  if (host.get("hostId") ?? null) != host_id or (host.get("state") ?? null) != "retired" {
    return Err(remote.transport("contract", "the server did not confirm the retirement"))
  }
  let retired = (host.get("retired") ?? null).require(Map[Any])?
  let at = (retired.get("atMs") ?? null).require(Int) ?? null
  let why = (retired.get("reason") ?? null).require(Str) ?? ""
  let name = host.get("name")?.require(Str)?
  let at_text = time_text(at)?
  let line = f"retired {name} ({host_id}) at {at_text}: {why}"
  Ok(outcome.result(host, [line], {}))
}

## List a service's deployment markers newest first.
export proc service_deployments(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = require_service(context)?
  let history = read_history(context.origin, name)?
  let ordered = newest_deployments(history.deployments)
  let entries: List[Map[Any]] = collect {
    for deployment in ordered {
      var marker_id = ""
      var host_ids: List[Str] = []
      for marker in history.markers {
        if marker.deployment_id == deployment.id { marker_id = marker.marker_id; host_ids = marker.host_ids }
      }
      yield {deployment: services.marker_json(deployment), markerId: marker_id, hostIds: host_ids}
    }
  }
  let deployment_ids = [item.get("deployment")?.require(Map[Any])?.get("id")?.require(Str)? ?? "" for item in entries]
  let version_ids = [item.get("deployment")?.require(Map[Any])?.get("versions")?.require(List[Any])?[0].require(Map[Any])?.get("id")?.require(Str)? ?? "" for item in entries] |> unique-by . |> collect()
  var lines: List[Str] = []
  if entries.is_empty() {
    lines += [f"no deployment markers recorded for {name}"]
  } else {
    lines += [f"deployment markers for {name}"]
    let shown = entries[..if entries.len() > TEXT_ROWS { TEXT_ROWS } else { entries.len() }]
    var rows: List[List[Str]] = [["deployment", "time", "version", "marker", "hosts", "message"]]
    for item in shown {
      let deployment = item.get("deployment")?.require(Map[Any])?
      let versions = deployment.get("versions")?.require(List[Any])?
      let version = versions[0].require(Map[Any])?.get("id")?.require(Str)? ?? ""
      let message = deployment.get("message")?.require(Str?)? ?? ""
      let hosts_list = item.get("hostIds")?.require(List[Str])?
      let marker_id = item.get("markerId")?.require(Str)?
      rows += [[deployment.get("id")?.require(Str)?, time_text(deployment.get("atMs")?.require(Int) ?? null)?, version, marker_id, f"{hosts_list.len()}", message]]
    }
    lines += services.table_lines(rows)?
    if entries.len() > shown.len() { lines += [f"{entries.len() - shown.len()} older markers omitted; use --json for all"] }
  }
  let payload: Map[Any] = {service: name, deployments: entries}
  Ok(outcome.result(payload, lines, {identities: {deploymentIds: deployment_ids, versionIds: version_ids}}))
}

proc credential_fields(service: services.Service) -> Map[Any] {
  services.service_json(service)
}

## Create a service and write both credentials to a new mode-0600 file.
export proc service_create(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = outcome.option(context, "name") ?? ""
  if !service_name_valid(name) {
    return Err(remote.usage("--name must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  let host_ids = host_list(outcome.option(context, "host") ?? "")?
  let lifecycle = lifecycle_value(outcome.option(context, "lifecycle"))?
  let health_url = outcome.option(context, "health-url")
  if health_url == null {
    if lifecycle != "finite" { return Err(remote.usage("--health-url is required unless --lifecycle is finite, and must be at most 2048 characters")) }
  } else {
    let value = health_url ?? ""
    if value == "" or display.width(value) > 2048 { return Err(remote.usage("--health-url is required unless --lifecycle is finite, and must be at most 2048 characters")) }
  }
  let unit = outcome.option(context, "unit")
  if let value = unit { if !rx"^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$".matches(value) { return Err(remote.usage("--unit must be 1-128 letters, digits, or ._@- starting with a letter or digit")) } }
  let expected_raw = outcome.option(context, "expected-producers")
  var expected_present = false
  var expected_value: Int? = null
  if let raw = expected_raw {
    expected_present = true
    let parsed = expected_producers_value(raw)?
    if parsed >= 0 { expected_value = parsed }
  }
  let file = outcome.option(context, "credential-file") ?? ""
  let prepared = credentials.prepare_write(file, false)?
  var body: Map[Any] = {name: name, hostIds: host_ids}
  if let value = health_url { body = body.set("healthUrl", value) }
  if lifecycle == "finite" { body = body.set("lifecycle", lifecycle) }
  if let value = unit { body = body.set("unit", value) }
  if expected_present { body = body.set("expectedProducers", expected_value) }
  let path = "/api/v1/admin/services"
  let data = remote.post_json(context.origin, path, body)?
  let created = decode_created(data, path)?
  var fields = credential_fields(created.service)
  fields = fields.set("deployToken", created.deployToken).set("ingestToken", created.ingestToken)
  let written = match credentials.write_json(file, fields, false) {
    Ok(value) => value
    Err(problem) => {
      match problem {
        remote.CliError.Failure {exit, code, message} => {
          let suffix = f"; service {created.service.name} exists, so recover with statsctl service token rotate --service {created.service.name} --kind deploy --credential-file {prepared.display()} then --kind ingest"
          return Err(remote.failure(exit, code, message + suffix))
        }
        else => { return Err(problem) }
      }
    }
  }
  var payload = services.service_json(created.service)
  payload = payload.set("credentialFile", written)
  let count = created.service.host_ids.len()
  let noun = if count == 1 { "host" } else { "hosts" }
  let health_text = created.service.health_url ?? "none"
  let unit_text = created.service.unit ?? "none"
  let expected_text = if created.service.expected_producers != null { f"{created.service.expected_producers ?? 0}" } else { "unset" }
  var lines: List[Str] = [
    f"created {created.service.name} with {count} {noun}",
    f"credentials written to {written} (mode 0600); tokens are not printed",
    f"health url: {health_text}",
  ]
  if created.service.finite { lines += ["lifecycle: finite"] }
  lines += [
    f"unit: {unit_text}",
    f"expected producers: {expected_text}",
  ]
  Ok(outcome.result(payload, lines, {}))
}

## Update one service's hosts, health URL, lifecycle, unit or expected producers.
export proc service_update(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = require_service(context)?
  let health_url = outcome.option(context, "health-url")
  if let value = health_url { if display.width(value) > 2048 { return Err(remote.usage("--health-url must be at most 2048 characters")) } }
  let unit = outcome.option(context, "unit")
  if let value = unit { if !rx"^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$".matches(value) { return Err(remote.usage("--unit must be 1-128 letters, digits, or ._@- starting with a letter or digit")) } }
  let lifecycle = lifecycle_value(outcome.option(context, "lifecycle"))?
  let host = outcome.option(context, "host")
  let expected_raw = outcome.option(context, "expected-producers")
  var expected_present = false
  var expected_value: Int? = null
  if let raw = expected_raw {
    expected_present = true
    let parsed = expected_producers_value(raw)?
    if parsed >= 0 { expected_value = parsed }
  }
  var body: Map[Any] = {}
  if let raw = host { body = body.set("hostIds", host_list(raw)?) }
  if let raw = health_url { body = body.set("healthUrl", if raw == "none" { null } else { raw }) }
  if let value = lifecycle { body = body.set("lifecycle", value) }
  if let value = unit { body = body.set("unit", value) }
  if expected_present { body = body.set("expectedProducers", expected_value) }
  if body.is_empty() { return Err(remote.usage("give at least one of --host, --health-url, --lifecycle, --unit, or --expected-producers")) }
  let path = f"/api/v1/admin/services/{name}"
  let data = remote.patch_json(context.origin, path, body)?
  let updated = service_from_value(data, path)?
  if updated.name != name { return Err(remote.transport("contract", f"the update answered for service {updated.name}")) }
  let joined_hosts = updated.host_ids.join(", ")
  let health_text = updated.health_url ?? "none"
  let unit_text = updated.unit ?? "none"
  let expected_text = if updated.expected_producers != null { f"{updated.expected_producers ?? 0}" } else { "unset" }
  var lines: List[Str] = [
    f"updated {updated.name}",
    f"hosts: {joined_hosts}",
    f"health url: {health_text}",
  ]
  if updated.finite { lines += ["lifecycle: finite"] }
  lines += [
    f"unit: {unit_text}",
    f"expected producers: {expected_text}",
  ]
  Ok(outcome.result(services.service_json(updated), lines, {}))
}

## Show one service's configuration, latest marker, cgroup readings and producer.
export proc service_inspect(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = require_service(context)?
  let service = read_service_config(context.origin, name)?
  let history = read_history(context.origin, name)?
  let groups = read_service_cgroups(context.origin, service, context.now)?
  let producer = read_producer(context.origin, name)?
  let latest = latest_marker(history, name)?
  var down = false
  if let health = service.health {
    match health {
      services.Down(_) => { down = true }
      services.Missing => { down = true }
      else => {}
    }
  }
  let unhealthy = down or (service.health_url == null and !service.finite)
  let status_exit = if unhealthy { 7 } else { 0 }
  let latest_value: Any = if latest.is_empty() { null } else { latest }
  let payload: Map[Any] = {service: services.service_json(service), latest: latest_value, markers: history.markers.len(), cgroup: groups, producer: producer}
  var rows: List[List[Str]] = [
    ["hosts", service.host_ids.join(" ")],
    ["unit", service.unit ?? "-"],
    ["expected producers", if service.expected_producers != null { f"{service.expected_producers ?? 0}" } else { "unset" }],
  ]
  for row in groups {
    let host_id = row.get("hostId")?.require(Str?)?
    let host_text = host_id ?? ""
    let label = if host_id != null { f"cgroup {host_text}" } else { "cgroup (no host)" }
    let state = row.get("state")?.require(Str)?
    let detail = row.get("detail")?.require(Str)?
    rows += [[label, cgroup_label(state) + ": " + detail]]
  }
  rows += [["health url", service.health_url ?? "-"]]
  if service.finite { rows += [["lifecycle", "finite"]] }
  rows += [["health", services.health_text(service)]]
  let producer_state = producer.get("state")?.require(Str)?
  var producer_text = ""
  if producer_state == "reported" {
    let pname = producer.get("name")?.require(Str)? ?? ""
    let pversion = producer.get("version")?.require(Str)? ?? ""
    let seen = producer.get("lastSeenAtMs")?.require(Int?) ?? null
    let seen_text = time_text(seen)?
    let versions = producer.get("versions")?.require(List[Map[Any]])?
    var also = ""
    if versions.len() > 1 {
      let extras = [
        (item.get("name")?.require(Str)? ?? "") + " " + (item.get("version")?.require(Str)? ?? "")
        for item in versions[1..]
      ]
      also = "; also seen: " + extras.join(", ")
    }
    producer_text = f"{pname} {pversion}, last batch {seen_text}{also}"
  } else {
    producer_text = "unknown: " + (producer.get("detail")?.require(Str)? ?? "")
  }
  rows += [["producer", producer_text]]
  rows += [["created", time_text(service.created_at_ms)?], ["markers", f"{history.markers.len()}"]]
  var lines: List[Str] = [f"service {service.name}"]
  lines += services.table_lines(rows)?
  if !latest.is_empty() {
    let marker = latest
    let at = time_text(marker.get("atMs")?.require(Int)?)?
    let marker_version_text = marker.get("version")?.require(Str)? ?? ""
    let marker_id_text = marker.get("markerId")?.require(Str)? ?? ""
    let deployment_text = marker.get("deploymentId")?.require(Str)? ?? ""
    let marker_hosts_text = marker.get("hostIds")?.require(List[Str])?.join(" ")? ?? ""
    lines += [
      f"latest marker: {marker_version_text} ({marker_id_text}) at {at}",
      f"deployment: {deployment_text}",
      f"marker hosts: {marker_hosts_text}",
    ]
  } else {
    lines += ["latest marker: none recorded"]
  }
  Ok(outcome.result(payload, lines, {}, status_exit))
}

## Rotate one service credential and save it to the credential file.
export proc service_token_rotate(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = require_service(context)?
  let kind = token_kind(outcome.option(context, "kind"))?
  let file = outcome.option(context, "credential-file") ?? ""
  var fields: Map[Any] = {}
  if credentials.exists(file)? {
    let credential = credentials.read_json(file, "name and tokens")?
    credential_service_mismatch(credential, name)?
    fields = credential.fields
  } else {
    let service = read_service_config(context.origin, name)?
    fields = credential_fields(service)
  }
  let path = if kind == "deploy" {
    f"/api/v1/admin/services/{name}/rotate"
  } else {
    f"/api/v1/admin/services/{name}/token/rotate"
  }
  let data = remote.post_json(context.origin, path, {})?
  let token = decode_rotated(data, name, kind, path)?
  let field = if kind == "deploy" { "deployToken" } else { "ingestToken" }
  let written = match credentials.write_json(file, fields.set(field, token), true) {
    Ok(value) => value
    Err(problem) => {
      match problem {
        remote.CliError.Failure {exit, code, message} => {
          return Err(remote.failure(exit, code, message + f"; the {kind} token for {name} was rotated but not saved, so run the command again to rotate and save a new token"))
        }
        else => { return Err(problem) }
      }
    }
  }
  let payload: Map[Any] = {name: name, kind: kind, credentialFile: written}
  let lines = [f"rotated the {kind} token for {name}", f"credentials saved to {written} (mode 0600); the new token is not printed"]
  Ok(outcome.result(payload, lines, {}))
}

## Revoke both service credentials and delete the service.
export proc service_token_revoke(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let name = require_service(context)?
  let file = outcome.option(context, "credential-file")
  if let raw = file {
    let credential = credentials.read_json(raw, "name")?
    credential_service_mismatch(credential, name)?
  }
  let path = f"/api/v1/admin/services/{name}"
  let _ = remote.delete_request(context.origin, path)?
  let payload: Map[Any] = {name: name, credentialFile: file}
  var lines = [f"revoked {name}; both credentials and its deployment markers are deleted"]
  var meta: Map[Any] = {}
  if let raw = file {
    lines += [f"the local credential file {raw} is stale and can be deleted"]
    meta = meta.set("warnings", [{code: "credential_file_stale", message: f"{raw} still holds the revoked credentials; delete it"}])
  }
  Ok(outcome.result(payload, lines, meta))
}

## Record a deployment marker for a service.
export proc deploy_mark(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let service = require_service(context)?
  let version = outcome.option(context, "version")
  if version == null or !rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$".matches(version ?? "") {
    return Err(remote.usage("--version must be 1-128 letters, digits, or ._:+- starting with a letter or digit"))
  }
  let version_text = version ?? ""
  let message = outcome.option(context, "message")
  if let value = message { if display.width(value) > MAX_MESSAGE_CHARS { return Err(remote.usage(f"--message must be at most {MAX_MESSAGE_CHARS} characters")) } }
  let explicit_marker = outcome.option(context, "marker-id")
  if let value = explicit_marker { if !rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$".matches(value) { return Err(remote.usage("--marker-id must be 1-128 letters, digits, or ._:- starting with a letter or digit")) } }
  let at_ms = outcome.option(context, "at-ms")
  if let value = at_ms { if !rx"^[0-9]{1,15}$".matches(value) { return Err(remote.usage("--at-ms must be epoch milliseconds, digits only")) } }
  var marker_id = explicit_marker ?? ""
  if explicit_marker == null {
    marker_id = "v-" + version_text
    if !rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$".matches(marker_id) {
      return Err(remote.usage(f"--version {version_text} cannot be turned into a marker id (no \"+\", at most 126 characters); pass --marker-id"))
    }
  }
  let explicit_hosts = outcome.option(context, "host")
  let credential = credential_deploy(outcome.option(context, "token-file") ?? "", service)?
  var host_ids: List[Str]? = credential.host_ids
  if let raw = explicit_hosts { host_ids = host_list(raw)? }
  guard let chosen_hosts = host_ids else { return Err(remote.usage("the token file has no hostIds; pass --host")) }
  var body: Map[Any] = {markerId: marker_id, version: version_text, hostIds: chosen_hosts}
  if let value = message { body = body.set("message", value) }
  if let value = at_ms { body = body.set("atMs", value as Int) }
  let path = f"/ingest/services/{service}/deployments"
  let reply = remote.post_marker(context.origin, service, credential.token, json.encode(body)?)?
  guard let text = reply.body.utf8() else {
    return Err(remote.transport("contract", f"{path} did not return a marker: invalid response"))
  }
  guard let parsed = json.decode(text) else {
    return Err(remote.transport("contract", f"{path} did not return a marker: invalid response"))
  }
  let marker = match decode_marker_reply(parsed, service) {
    Ok(value) => value
    Err(problem) => { return Err(remote.transport("contract", f"{path} did not return a marker: {problem.message}")) }
  }
  let created = reply.status == 201
  let payload: Map[Any] = {created: created, marker: marker}
  let deployment = marker.get("deployment")?.require(Map[Any])?
  let versions = deployment.get("versions")?.require(List[Any])?
  let marker_version = versions[0].require(Map[Any])?.get("id")?.require(Str)? ?? ""
  let at = time_text(deployment.get("atMs")?.require(Int)?)?
  let prefix = if created { "recorded" } else { "already recorded" }
  let marker_hosts = marker.get("hostIds")?.require(List[Str])?.join(" ")?
  let deployment_id_text = deployment.get("id")?.require(Str)? ?? ""
  let lines = [
    f"{prefix} {service} {marker_version} (marker {marker_id}, deployment {deployment_id_text}) at {at}",
    f"hosts: {marker_hosts}",
  ]
  Ok(outcome.result(payload, lines, {identities: {deploymentIds: [deployment_id_text], versionIds: [version_text]}}))
}
