##! Assemble and render a service check from validated loopback reads.
use display
use service_incident
use services

## Health status recorded in a transition.
export enum TransitionStatus: Str { TransitionHealthy = "ok", TransitionDegraded = "degraded", TransitionDown = "down" }
## A single recorded change of probe state.
export type Transition = {at_ms: Int, status: TransitionStatus, http_status: Int?, reason: Str?}
## Validated probe history.
export type Transitions = {service: Str, retention_ms: Int, limit: Int, rows: List[Transition]}
## The check payload, rendered text and process status.
export type ResultData = {payload: Map[Any], lines: List[Str], status: Int}
enum ProbeState: Str { Up = "up", Down = "down", Unavailable = "unavailable" }
type Probe = {state: ProbeState, status: Int?, ms: Int?, detail: Str}
type LatestMarker = {marker_id: Str, deployment_id: Str, version: Str, at_ms: Int, message: Str?, host_ids: List[Str]}

pure integer(value: Any) -> Result[Int, Error] {
  if let Ok(n) = value.require(Int) { fail "invalid integer" if n < 0 or n > 9007199254740991; return Ok(n) }
  let n = value.require(Float)?
  fail "invalid integer" if n < 0.0 or n > 9007199254740991.0
  let result = n.floor()?
  fail "invalid integer" if result.float() != n
  Ok(result)
}

## Decode the best-effort seven-day history.
export pure transitions(value: Any, name: Str) -> Result[Transitions, Error] {
  let root = value.require(Map[Any])?
  fail "service mismatch" if (root.get("service") ?? null) != name
  let raw = root.get("transitions")?.require(List[Any])?
  let rows: List[Transition] = collect {
    for entry in raw[..if raw.len() > 200 { 200 } else { raw.len() }] {
      let item = entry.require(Map[Any])?
      let state = item.get("status")?.require(TransitionStatus)?
      let code = item.get("httpStatus")?
      let reason = item.get("reason")?.require(Str?)?
      fail "invalid probe reason" if reason != null and display.width(reason) > 64
      yield {at_ms: integer(item.get("atMs")?)?, status: state, http_status: if code == null { null } else { integer(code)? }, reason: reason}
    }
  }
  Ok({service: name, retention_ms: integer(root.get("retentionMs")?)?, limit: integer(root.get("limit")?)?, rows: rows})
}

proc timestamp(ms: Int) -> Result[Str, Error] {
  let text = display.timestamp(ms)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

pure transition_json(history: Transitions) -> Map[Any] {
  {service: history.service, retentionMs: history.retention_ms, limit: history.limit, transitions: [{atMs: row.at_ms, status: f"{row.status}", httpStatus: row.http_status, reason: row.reason} for row in history.rows]}
}

## Build the same health, marker and exit decision as the reference CLI.
export proc build(service: services.Service, history: services.ServiceHistory, changes: Transitions?, incident: service_incident.Incident?) -> Result[ResultData, Error] {
  let health: services.Health = service.health ?? (if service.health_url == null { .Missing } else { .Unprobed })
  let detail: Probe = match health {
    services.Unprobed => {state: .Unavailable, status: null, ms: null, detail: if service.finite and service.health_url == null { "a finite service without a health URL is not probed" } else { "unprobed" }}
    services.Missing => {state: .Down, status: null, ms: null, detail: if service.finite and service.health_url == null { "a finite service without a health URL is not probed" } else { "missing" }}
    services.Healthy(row) => {state: .Up, status: row.http_status, ms: row.ms, detail: row.reason ?? "ok"}
    services.Degraded(row) => {state: .Up, status: row.http_status, ms: row.ms, detail: row.reason ?? "degraded"}
    services.Down(row) => {state: .Down, status: row.http_status, ms: row.ms, detail: row.reason ?? "down"}
  }
  let ordered = history.deployments |> sort-by(desc: true) .id |> sort-by .id.lower() |> sort-by(desc: true) .at_ms
  var latest: LatestMarker? = null
  if !ordered.is_empty() {
    let deployment = ordered[0]
    let found = [item for item in history.markers if item.deployment_id == deployment.id]
    fail f"service {service.name} has a deployment without a marker" if found.is_empty()
    latest = LatestMarker(marker_id: found[0].marker_id, deployment_id: deployment.id, version: deployment.version, at_ms: deployment.at_ms, message: deployment.message, host_ids: found[0].host_ids)
  }
  let marker_json = if latest == null { null } else { {markerId: latest.marker_id, deploymentId: latest.deployment_id, version: latest.version, atMs: latest.at_ms, message: latest.message, hostIds: latest.host_ids} }
  var payload: Map[Any] = {name: service.name, healthUrl: service.health_url, unit: service.unit, hostIds: service.host_ids, latest: marker_json, probe: {state: f"{detail.state}", status: detail.status, ms: detail.ms, detail: detail.detail}, health: services.health_json(health), transitions: if changes == null { null } else { transition_json(changes) }, incident: incident?.payload}
  if service.finite { payload = payload.set("lifecycle", "finite").set("completeness", "this service is finite: Stats sees only what was sent, so it cannot say whether every run finished; judge completeness from the run's own receipts") }
  let unwatched = service.finite and service.health_url == null
  let happening = incident != null and incident.state is .Happening
  let missing_coverage = incident != null and (incident.state is .Silent or incident.state is .InsufficientCoverage)
  let status = if detail.state is .Down or happening { 7 } else if (incident != null and incident.state is .Unknown and service_incident.unproven(incident)) or (detail.state is .Unavailable and !unwatched) or (!service.finite and (latest == null or missing_coverage)) { 5 } else { 0 }
  let status_text = if detail.status == null { "" } else { f", status {detail.status}" }
  let duration_text = if detail.ms == null { "" } else { f", {detail.ms} ms" }
  var lines = [f"service check {service.name}"]
  if service.finite { lines += ["completeness: this service is finite: Stats sees only what was sent, so it cannot say whether every run finished; judge completeness from the run's own receipts"] }
  lines += [f"health url: {service.health_url ?? "none"}", f"probe: {detail.state}{status_text}{duration_text} ({detail.detail})"]
  lines += service_incident.lines(incident)?
  if changes == null { lines += ["probe history: the origin could not provide it"] } else if changes.rows.is_empty() { lines += ["probe history: no state recorded yet"] } else {
    let shown = changes.rows[..if changes.rows.len() > 50 { 50 } else { changes.rows.len() }]
    var rows = []
    for index in range(shown.len()) {
      let row = shown[index]
      rows += [[timestamp(row.at_ms)?, f"{row.status}", if row.http_status == null { "-" } else { f"{row.http_status}" }, row.reason ?? "-", if index == changes.rows.len() - 1 { "oldest kept" } else { "" }]]
    }
    var widths = [0 for _ in rows[0]]
    for row in rows { for i in range(row.len()) { if display.width(row[i]) > widths[i] { widths[i] = display.width(row[i]) } } }
    lines += ["probe history, newest first (a row is written when the status, HTTP status or reason changes):"]
    for row in rows {
      var line = "  "
      for i in range(row.len() - 1) { line += row[i] + " ".repeat(widths[i] + 2 - display.width(row[i]))? }
      lines += [(line + row[-1]).trim_end()]
    }
    if changes.rows.len() > 50 { lines += [f"  {changes.rows.len() - 50} older rows omitted; use --json"] }
  }
  if latest == null { lines += ["latest marker: none recorded"] } else {
    let {marker_id, version, at_ms: at, deployment_id, ..} = latest
    lines += [f"latest marker: {version} ({marker_id}) at {timestamp(at)?}", f"deployment: {deployment_id}"]
  }
  lines += [f"unit: {service.unit ?? "none"}", f"hosts: {if service.host_ids.is_empty() { "none" } else { service.host_ids.join(" ") }}"]
  Ok({payload: payload, lines: lines, status: status})
}
