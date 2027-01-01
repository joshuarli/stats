##! Validate and list registered services from the Stats API.
use display

## A services response did not satisfy the telemetry contract.
export error ServiceError = Invalid

type Service = {name: Str, hostIds: List[Str], healthUrl: Str?, unit: Str?, createdAtMs: Int}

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

pure health(value: Any) -> Result[Map[Any], Error] {
  let item = object(value)?
  let status = (item.get("status") ?? null).require(Str) ?? ""
  return Ok({status: status}) when status in ["unprobed", "missing"]
  fail "invalid service health" unless status in ["ok", "degraded", "down"]
  let ms = time_value(item.get("ms") ?? null)?
  fail "invalid service time" unless "httpStatus" in item
  let status_value = item.get("httpStatus")?
  let http_status = if status_value == null { null } else { time_value(status_value)? }
  fail "invalid service string" unless "reason" in item
  let reason = nullable_string(item.get("reason")?, 256)?
  let raw_checks = array(item.get("checks") ?? null, 512)?
  let checks: List[Map[Any]] = collect {
    for raw in raw_checks {
      let check = object(raw)?
      let check_status = (check.get("status") ?? null).require(Str) ?? ""
      fail "invalid check status" unless check_status in ["degraded", "down"]
      yield {name: string(check.get("name") ?? null, 4096)?, status: check_status}
    }
  }
  Ok({status: status, atMs: time_value(item.get("atMs") ?? null)?, ms: ms, httpStatus: http_status, reason: reason, checks: checks})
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

pure marker(value: Any) -> Result[Map[Any], Error] {
  let item = object(value)?
  let id = string(item.get("id") ?? null, 36)?
  fail "invalid marker deployment id" unless rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".matches(id)
  let raw_versions = array(item.get("versions") ?? null, 1)?
  let versions: List[Map[Any]] = collect {
    for raw_version in raw_versions {
      let entry = object(raw_version)?
      let version = string(entry.get("id") ?? null, 128)?
      let percentage = entry.get("percentage") ?? null
      let integer = percentage.require(Int) ?? -1
      let decimal = percentage.require(Float) ?? -1.0
      fail "invalid marker version" unless rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$".matches(version) and (integer == 100 or decimal == 100.0)
      yield {id: version, percentage: 100}
    }
  }
  fail "invalid marker deployment" if versions.len() != 1
  let source = (item.get("source") ?? null).require(Str) ?? ""
  let deferred = (item.get("deferred") ?? null).require(Bool)
  fail "invalid marker deployment" if source != "marker" or deferred is Err(_) or deferred? != false
  let at = time_value(item.get("atMs") ?? null)?
  fail "invalid service string" unless "message" in item
  let message = nullable_string(item.get("message")?, 1000)?
  Ok({id: id, atMs: at, source: "marker", message: annotation(message), versions: versions, deferred: false})
}

pure latest(value: Any) -> Result[Map[Any], Error] {
  let item = object(value)?
  let status = (item.get("status") ?? null).require(Str) ?? ""
  return Ok({status: status}) when status in ["none", "unavailable"]
  fail "invalid service deployment summary" if status != "available"
  let versions = array(item.get("versions") ?? null, 0)?
  fail "invalid service deployment summary" unless versions.is_empty()
  Ok({status: "available", deployment: marker(item.get("deployment") ?? null)?, versions: []})
}

pure decode(data: Any) -> Result[List[Map[Any]], Error] {
  let root = object(data)?
  let rows = array(root.get("services") ?? null, 1000)?
  let result: List[Map[Any]] = collect {
    for value in rows {
      let row = object(value)?
      let name = string(row.get("name") ?? null, 32)?
      let host_ids = hosts(row.get("hostIds") ?? null)?
      fail "invalid service string" unless "healthUrl" in row and "unit" in row
      let url = nullable_string(row.get("healthUrl")?, 2048)?
      let unit = nullable_string(row.get("unit")?, 128)?
      var entry: Map[Any] = {name: name, hostIds: host_ids, healthUrl: url, unit: unit}
      if "expectedProducers" in row {
        let expected = time_value(row.get("expectedProducers")?)
        fail "invalid service expected producers" if expected is Err(_)
        let count = expected?
        fail "invalid service expected producers" if count < 1 or count > 256
        entry = entry.set("expectedProducers", count)
      }
      let lifecycle = (row.get("lifecycle") ?? null).require(Str) ?? ""
      if lifecycle == "finite" { entry = entry.set("lifecycle", "finite") }
      entry = entry.set("createdAtMs", time_value(row.get("createdAtMs") ?? null)?)
      if "latestDeployment" in row {
        let deployment = latest(row.get("latestDeployment")?)
        let normalized = if let Ok(deployment_value) = deployment { deployment_value } else { {status: "unavailable"} }
        entry = entry.set("latestDeployment", normalized)
      }
      if "health" in row { entry = entry.set("health", health(row.get("health")?)?) }
      yield entry
    }
  }
  Ok(result)
}

pure trim_table_end(line: Str) -> Str {
  let spaces = ["09", "0a", "0b", "0c", "0d", "20", "c2a0", "e19a80", "e28080", "e28081", "e28082", "e28083", "e28084", "e28085", "e28086", "e28087", "e28088", "e28089", "e2808a", "e280a8", "e280a9", "e280af", "e2819f", "e38080", "efbbbf"]
  var end = line.count_chars()
  while end > 0 and bytes.from_text(line[end - 1..end]).hex() in spaces { end -= 1 }
  line[..end]
}

proc table(rows: List[List[Str]]) {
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

## Validate and render a service list.
export proc render(data: Any, machine: Bool) -> Result[Map[Any], Error] {
  let items = match decode(data) {
    Ok(value) => value
    Err(error) => { return Err(ServiceError.Invalid(error.message), cause: error) }
  }
  if !machine {
    if items.is_empty() { print "no services configured" } else {
      var rows = [["service", "hosts", "unit", "health", "health url"]]
      for item in items {
        let service = item.require(Service)?
        let lifecycle = (item.get("lifecycle") ?? null).require(Str?)?
        var status = if service.healthUrl == null { "missing" } else { "unprobed" }
        if let Ok(raw_health) = item.get("health") {
          let value = raw_health.require(Map[Any])?
          status = value.get("status")?.require(Str)?
          if status == "down" { status = "down: " + ((value.get("reason") ?? null).require(Str?)? ?? "health check failed") }
        }
        if service.healthUrl == null and lifecycle == "finite" { status = "finite, no probe" }
        rows += [[service.name, f"{service.hostIds.len()}", service.unit ?? "-", status, service.healthUrl ?? "-"]]
      }
      table(rows)
    }
  }
  Ok({services: items})
}
