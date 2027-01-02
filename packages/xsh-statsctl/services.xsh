##! Validate and list registered services from the Stats API.
use display

## A services response did not satisfy the telemetry contract.
export error ServiceError = Invalid

## Status of an individual health check.
export enum CheckStatus { CheckDegraded, CheckDown }
## Named health check result.
export type Check = {name: Str, status: CheckStatus}
## Recorded health probe.
export type Reading = {at_ms: Int, ms: Int, http_status: Int?, reason: Str?, checks: List[Check]}
## Recorded or pending health state.
export enum Health { Unprobed, Missing, Healthy(Reading), Degraded(Reading), Down(Reading) }
## A service marker deployment.
export type Marker = {id: Str, at_ms: Int, message: Str?, version: Str}
## Optional list-view deployment summary.
export enum Latest { NoDeployment, UnavailableDeployment, AvailableDeployment(Marker) }
## Validated service configuration and observed health.
export type Service = {name: Str, host_ids: List[Str], health_url: Str?, unit: Str?, created_at_ms: Int, expected_producers: Int?, finite: Bool, latest: Latest?, health: Health?}

pure object(value: Any) -> Result[Map[Any], Error] {
  guard let result = value.require(Map[Any]) else { fail "invalid deployment response" }
  Ok(result)
}

pure array(value: Any, limit: Int) -> Result[List[Any], Error] {
  guard let result = value.require(List[Any]) else { fail "invalid service array" }
  fail "invalid service array" if result.len() > limit
  Ok(result)
}

pure string(value: Any, limit: Int) -> Result[Str, Error] {
  guard let result = value.require(Str) else { fail "invalid service string" }
  fail "invalid service string" if display.width(result) > limit
  Ok(result)
}

pure nullable_string(value: Any, limit: Int) -> Result[Str?, Error] {
  guard value != null else { return Ok(null) }
  Ok(string(value, limit)?)
}

pure time_value(value: Any) -> Result[Int, Error] {
  if let Ok(integer) = value.require(Int) {
    fail "invalid service time" if integer < 0 or integer > 8640000000000000
    return Ok(integer)
  }
  guard let decimal = value.require(Float) else { fail "invalid service time" }
  fail "invalid service time" if decimal < 0.0 or decimal > 8640000000000000.0
  let integer = decimal.floor()?
  fail "invalid service time" if integer.float() != decimal
  Ok(integer)
}

pure hosts(value: Any) -> Result[List[Str], Error] {
  let items = array(value, 200)?
  let result: List[Str] = collect {
    for item in items {
      let id = string(item, 34)?
      fail "invalid service host id" unless rx"^h_[0-9a-f]{32}$".matches(id)
      yield id
    }
  }
  Ok(result)
}

pure reading(item: Map[Any]) -> Result[Reading, Error] {
  let ms = time_value(item.get("ms") ?? null)?
  fail "invalid service time" unless "httpStatus" in item
  let status_value = item.get("httpStatus")?
  let http_status = if status_value == null { null } else { time_value(status_value)? }
  fail "invalid service string" unless "reason" in item
  let reason = nullable_string(item.get("reason")?, 256)?
  let raw_checks = array(item.get("checks") ?? null, 512)?
  let checks: List[Check] = collect {
    for raw in raw_checks {
      let check = object(raw)?
      let check_status: CheckStatus = match (check.get("status") ?? null).require(Str) ?? "" {
        "degraded" => .CheckDegraded
        "down" => .CheckDown
        else => { fail "invalid check status" }
      }
      yield Check(string(check.get("name") ?? null, 4096)?, check_status)
    }
  }
  Ok(Reading(at_ms: time_value(item.get("atMs") ?? null)?, ms:, http_status:, reason:, checks:))
}

pure health(value: Any) -> Result[Health, Error] {
  let item = object(value)?
  let status = (item.get("status") ?? null).require(Str) ?? ""
  match status {
    "unprobed" => Ok(.Unprobed)
    "missing" => Ok(.Missing)
    "ok" => Ok(.Healthy(reading(item)?))
    "degraded" => Ok(.Degraded(reading(item)?))
    "down" => Ok(.Down(reading(item)?))
    else => { fail "invalid service health" }
  }
}

pure annotation(value: Str?) -> Str? {
  guard value != null else { return null }
  var result = ""
  for char in value {
    let first = bytes.from_text(char).byte_at(0) ?? 0
    result += if first < 32 or first == 127 { " " } else { char }
  }
  result
}

pure marker(value: Any) -> Result[Marker, Error] {
  let item = object(value)?
  let id = string(item.get("id") ?? null, 36)?
  fail "invalid marker deployment id" unless rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".matches(id)
  let raw_versions = array(item.get("versions") ?? null, 1)?
  let versions: List[Str] = collect {
    for raw_version in raw_versions {
      let entry = object(raw_version)?
      let version = string(entry.get("id") ?? null, 128)?
      let percentage = entry.get("percentage") ?? null
      let integer = percentage.require(Int) ?? -1
      let decimal = percentage.require(Float) ?? -1.0
      fail "invalid marker version" unless rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$".matches(version) and (integer == 100 or decimal == 100.0)
      yield version
    }
  }
  fail "invalid marker deployment" if versions.len() != 1
  let source = (item.get("source") ?? null).require(Str) ?? ""
  let deferred = (item.get("deferred") ?? null).require(Bool)
  fail "invalid marker deployment" if source != "marker" or deferred is Err(_) or deferred? != false
  let at = time_value(item.get("atMs") ?? null)?
  fail "invalid service string" unless "message" in item
  let message = nullable_string(item.get("message")?, 1000)?
  Ok(Marker(id:, at_ms: at, message: annotation(message), version: versions[0]))
}

## Decode and validate a marker deployment object.
export pure marker_value(value: Any) -> Result[Marker, Error] {
  marker(value)
}

## Decode host ids with the service host-id rules.
export pure host_ids_value(value: Any) -> Result[List[Str], Error] {
  hosts(value)
}

## Render a marker deployment in the telemetry wire shape.
export pure marker_json(value: Marker) -> Map[Any] {
  {id: value.id, atMs: value.at_ms, source: "marker", message: value.message, versions: [{id: value.version, percentage: 100}], deferred: false}
}

pure latest(value: Any) -> Result[Latest, Error] {
  let item = object(value)?
  let status = (item.get("status") ?? null).require(Str) ?? ""
  match status {
    "none" => { return Ok(.NoDeployment) }
    "unavailable" => { return Ok(.UnavailableDeployment) }
    "available" => {}
    else => { fail "invalid service deployment summary" }
  }
  let versions = array(item.get("versions") ?? null, 0)?
  fail "invalid service deployment summary" unless versions.is_empty()
  Ok(.AvailableDeployment(marker(item.get("deployment") ?? null)?))
}

pure decode(data: Any) -> Result[List[Service], Error] {
  let root = object(data)?
  let rows = array(root.get("services") ?? null, 1000)?
  let result: List[Service] = collect {
    for value in rows {
      let row = object(value)?
      let name = string(row.get("name") ?? null, 32)?
      let host_ids = hosts(row.get("hostIds") ?? null)?
      fail "invalid service string" unless "healthUrl" in row and "unit" in row
      let url = nullable_string(row.get("healthUrl")?, 2048)?
      let unit = nullable_string(row.get("unit")?, 128)?
      var expected_producers = null
      if "expectedProducers" in row {
        let expected = time_value(row.get("expectedProducers")?)
        fail "invalid service expected producers" if expected is Err(_)
        let count = expected?
        fail "invalid service expected producers" if count < 1 or count > 256
        expected_producers = count
      }
      let lifecycle = (row.get("lifecycle") ?? null).require(Str) ?? ""
      let finite = lifecycle == "finite"
      let created_at_ms = time_value(row.get("createdAtMs") ?? null)?
      var latest_value: Latest? = null
      if "latestDeployment" in row {
        let deployment = latest(row.get("latestDeployment")?)
        latest_value = if let Ok(deployment_value) = deployment { deployment_value } else { .UnavailableDeployment }
      }
      let health_value = if "health" in row { health(row.get("health")?)? } else { null }
      yield Service(name:, host_ids:, health_url: url, unit:, created_at_ms:, expected_producers:, finite:, latest: latest_value, health: health_value)
    }
  }
  Ok(result)
}

## Decode one registered service with the same rules as the service list.
export pure decode_one(value: Any) -> Result[Service, Error] {
  let items = decode({services: [value]})?
  Ok(items[0])
}

## The marker associated with a recorded deployment.
export type HistoryMarker = {deployment_id: Str, marker_id: Str, host_ids: List[Str]}
## The decoded service deployment history.
export type ServiceHistory = {deployments: List[Marker], markers: List[HistoryMarker]}

## Decode service deployment history without inventing missing markers.
export pure decode_history(value: Any, name: Str) -> Result[ServiceHistory, Error] {
  let root = object(value)?
  fail "service history mismatch" if (root.get("projectId") ?? null) != name
  let rows = array(root.get("deployments") ?? null, 1000)?
  let deployments = [marker(row)? for row in rows]
  let ids = [item.id for item in deployments]
  fail "duplicate deployment" if (ids |> unique-by . |> count()) != ids.len()
  let raw_markers = array(root.get("markers") ?? null, 1000)?
  let markers: List[HistoryMarker] = collect {
    for raw in raw_markers {
      let item = object(raw)?
      let marker_id = string(item.get("markerId") ?? null, 128)?
      fail "invalid marker id" unless rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$".matches(marker_id)
      let deployment_id = string(item.get("deploymentId") ?? null, 36)?
      yield {deployment_id: deployment_id, marker_id: marker_id, host_ids: hosts(item.get("hostIds") ?? null)?}
    }
  }
  fail "service markers do not match deployments" if markers.len() != deployments.len() or ![item for item in markers if item.deployment_id not in ids].is_empty()
  let _ = string(root.get("worker") ?? null, 63)?
  Ok({deployments: deployments, markers: markers})
}

pure trim_table_end(line: Str) -> Str {
  let spaces = ["09", "0a", "0b", "0c", "0d", "20", "c2a0", "e19a80", "e28080", "e28081", "e28082", "e28083", "e28084", "e28085", "e28086", "e28087", "e28088", "e28089", "e2808a", "e280a8", "e280a9", "e280af", "e2819f", "e38080", "efbbbf"]
  var end = line.count_chars()
  while end > 0 and bytes.from_text(line[end - 1..end]).hex() in spaces { end -= 1 }
  line[..end]
}

## Build table lines without printing, matching Node's table renderer.
export proc table_lines(rows: List[List[Str]]) -> Result[List[Str], Error] {
  var widths = [0 for _ in rows[0]]
  for row in rows {
    for i in range(row.len()) {
      let width = display.width(row[i])
      if width > widths[i] { widths[i] = width }
    }
  }
  let result: List[Str] = collect {
    for row in rows {
      var line = ""
      for i in range(row.len() - 1) { line += row[i] + " ".repeat(widths[i] + 2 - display.width(row[i]))? }
      yield trim_table_end(line + row[-1])
    }
  }
  Ok(result)
}

## Render a table with the incumbent CLI's trailing-space handling.
export proc table(rows: List[List[Str]]) {
  var widths = [0 for _ in rows[0]]
  for row in rows {
    for i in range(row.len()) {
      let width = display.width(row[i])
      if width > widths[i] { widths[i] = width }
    }
  }
  for row in rows {
    var line = ""
    for i in range(row.len() - 1) { line += row[i] + " ".repeat(widths[i] + 2 - display.width(row[i]))? }
    print (trim_table_end(line + row[-1]))
  }
}

pure reading_json(status: Str, sample: Reading) -> Map[Any] {
  let checks: List[Map[Any]] = [
    {name: check.name, status: match check.status { CheckDegraded => "degraded", CheckDown => "down" }} for check in sample.checks
  ]
  {status: status, atMs: sample.at_ms, ms: sample.ms, httpStatus: sample.http_status, reason: sample.reason, checks: checks}
}

## Serialize a validated health state.
export pure health_json(value: Health) -> Map[Any] {
  match value {
    Unprobed => {status: "unprobed"}
    Missing => {status: "missing"}
    Healthy(sample) => reading_json("ok", sample)
    Degraded(sample) => reading_json("degraded", sample)
    Down(sample) => reading_json("down", sample)
  }
}

pure latest_json(value: Latest) -> Map[Any] {
  match value {
    NoDeployment => {status: "none"}
    UnavailableDeployment => {status: "unavailable"}
    AvailableDeployment(deployment) => {status: "available", deployment: {id: deployment.id, atMs: deployment.at_ms, source: "marker", message: deployment.message, versions: [{id: deployment.version, percentage: 100}], deferred: false}, versions: []}
  }
}

## Normalize a service into the wire shape, omitting absent optional fields.
export pure service_json(item: Service) -> Map[Any] {
  var output: Map[Any] = {name: item.name, hostIds: item.host_ids, healthUrl: item.health_url, unit: item.unit, createdAtMs: item.created_at_ms}
  if let expected = item.expected_producers { output = output.set("expectedProducers", expected) }
  if item.finite { output = output.set("lifecycle", "finite") }
  if let deployment = item.latest { output = output.set("latestDeployment", latest_json(deployment)) }
  if let state = item.health { output = output.set("health", health_json(state)) }
  output
}

## Text describing a service's health.
export pure health_text(item: Service) -> Str {
  return "finite, no probe" when item.health_url == null and item.finite
  if let state = item.health {
    return match state {
      Unprobed => "unprobed"
      Missing => "missing"
      Healthy(_) => "ok"
      Degraded(_) => "degraded"
      Down(sample) => "down: " + (sample.reason ?? "health check failed")
    }
  }
  if item.health_url == null { "missing" } else { "unprobed" }
}

## Validate and render a service list.
export proc render(data: Any, machine: Bool) -> Result[Map[Any], Error] {
  let items = decode(data) ?? { return Err(ServiceError.Invalid(.message), cause: .) }
  if !machine {
    if items.is_empty() { print "no services configured" } else {
      var rows = [["service", "hosts", "unit", "health", "health url"]]
      for item in items {
        rows += [[item.name, f"{item.host_ids.len()}", item.unit ?? "-", health_text(item), item.health_url ?? "-"]]
      }
      table(rows)
    }
  }
  Ok({services: [service_json(item) for item in items]})
}
